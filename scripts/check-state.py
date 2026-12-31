#!/usr/bin/env python3
"""Looks for a secret in the states that CI can read, those of the `state` bucket.

The endpoint and the key of the bucket are pasted in the prompt of
with-values.py. A state is downloaded into the memory of this script, and goes to
gitleaks through a pipe. It is never in a file, so there is nothing to clean up,
even when the script is killed.

gitleaks misses a key that is cut, so the script also searches for the start of
`age` keys and of private keys. It prints the name of each state and a count,
never a match. It fails when it finds something, and when it could not check a
state or found none: a check that looked at nothing must not pass.
"""
import hashlib
import hmac
import http.client
import json
import os
import re
import resource
import runpy
import subprocess
import sys
import urllib.error
import urllib.parse
import urllib.request
import xml.etree.ElementTree as ET
from datetime import datetime, timezone
from pathlib import Path

PROMPT = runpy.run_path(str(Path(__file__).with_name("with-values.py")))
pasted, say, Stop, STATE, DROPPED = (PROMPT[name] for name in ("pasted", "say", "Stop", "STATE", "DROPPED"))

BUCKET, REGION = "state", "auto"  # as in terraform/root.hcl
KEYS = re.compile(rb"AGE-SECRET-KEY|-----BEGIN [A-Z0-9 ]*PRIVATE KEY", re.I)
FOUND = 3  # what gitleaks exits with on a finding: its own errors give 1
# The default rules of gitleaks, with one exception. Terraform writes the key of
# for_each in index_key, and generic-api-key takes a host name with a digit for a
# key there. This is safe: Terraform refuses a sensitive value as a key of
# for_each. A line with anything else is not excepted, and every other rule still
# reads it.
CONFIG = r"""
[extend]
useDefault = true

[[rules]]
id = "generic-api-key"

[[rules.allowlists]]
regexTarget = "line"
regexes = ['''^\s*"index_key": "([a-z0-9]([a-z0-9-]*[a-z0-9])?\.)+[a-z]+",?\s*$''']
"""
NO_BODY = hashlib.sha256(b"").hexdigest()
ERRORS = (OSError, http.client.HTTPException, ValueError, ET.ParseError)


class NoRedirect(urllib.request.HTTPRedirectHandler):
    """A redirect is an error: a signed request goes to the endpoint only."""

    def redirect_request(self, *_: object) -> None:
        return None


def why(error: Exception) -> str:
    """The kind of error only: its text can hold the endpoint, and so the account ID."""
    if isinstance(error, urllib.error.HTTPError):
        return f"HTTP {error.code}"
    if isinstance(error, urllib.error.URLError) and isinstance(error.reason, Exception):
        error = error.reason
    return type(error).__name__


def host_of(endpoint: str) -> str:
    found = re.fullmatch(r"https://([A-Za-z0-9][A-Za-z0-9.-]*(?::([0-9]{1,5}))?)/?", endpoint)
    if not found or not 0 < int(found[2] or 443) < 65536:
        raise Stop("refused: AWS_ENDPOINT_URL_S3 is not https:// and a host name")
    return found[1]


def encoded(query: dict[str, str]) -> str:
    return urllib.parse.urlencode(sorted(query.items()), quote_via=urllib.parse.quote, safe="")


def signature(host: str, path: str, query: dict[str, str], secret: str, when: str, region: str = REGION) -> str:
    """AWS Signature Version 4, for a GET without a body."""
    headers = f"host:{host}\nx-amz-content-sha256:{NO_BODY}\nx-amz-date:{when}\n"
    request = "\n".join(["GET", path, encoded(query), headers, "host;x-amz-content-sha256;x-amz-date", NO_BODY])
    day = when[:8]
    text = f"AWS4-HMAC-SHA256\n{when}\n{day}/{region}/s3/aws4_request\n{hashlib.sha256(request.encode()).hexdigest()}"
    key = f"AWS4{secret}".encode()
    for part in (day, region, "s3", "aws4_request", text):
        key = hmac.digest(key, part.encode(), "sha256")
    return key.hex()


def get(host: str, path: str, query: dict[str, str], values: dict[str, str]) -> bytes:
    when = datetime.now(timezone.utc).strftime("%Y%m%dT%H%M%SZ")
    request = urllib.request.Request(f"https://{host}{path}" + (f"?{encoded(query)}" if query else ""), headers={
        "X-Amz-Content-Sha256": NO_BODY,
        "X-Amz-Date": when,
        "Authorization": f"AWS4-HMAC-SHA256 Credential={values['AWS_ACCESS_KEY_ID']}/{when[:8]}/{REGION}/s3/aws4_request, "
        "SignedHeaders=host;x-amz-content-sha256;x-amz-date, "
        f"Signature={signature(host, path, query, values['AWS_SECRET_ACCESS_KEY'], when)}",
    })
    with urllib.request.build_opener(NoRedirect).open(request, timeout=30) as answer:
        return answer.read()


def listed(host: str, values: dict[str, str]) -> list[str]:
    """The key of each state. Every object counts as one, but Terraform's locks."""
    try:
        answer = ET.fromstring(get(host, f"/{BUCKET}", {"list-type": "2"}, values))
    except ERRORS as error:
        raise Stop(f"cannot list the bucket ({why(error)})") from None
    if answer.findtext("{*}IsTruncated") == "true":
        raise Stop("the bucket holds more objects than one list gives")
    keys = [key.text or "" for key in answer.iterfind("{*}Contents/{*}Key")]
    states = [key for key in keys if not key.endswith(".tflock")]
    if not states:
        raise Stop("there is no state in the bucket")
    return states


def count(state: bytes) -> int:
    """How many secrets the state seems to hold. A whole `age` key counts twice, once for each search."""
    if not isinstance(json.loads(state.decode()), dict):
        raise Stop("not a JSON object")
    # The rules of CONFIG, whatever the environment and the folder say:
    # it would obey a .gitleaksignore of the folder it runs in, so it runs in the
    # one of this script. mise still finds its version there.
    # The rule of .gitleaks.toml for OVH's service name is left out: the threat
    # model accepts that name in these states.
    env = {name: value for name, value in os.environ.items() if not name.startswith((*DROPPED, "GITLEAKS_"))}
    env["GITLEAKS_CONFIG_TOML"] = CONFIG
    try:
        done = subprocess.run(
            ["gitleaks", "stdin", "--no-banner", "--redact", "--ignore-gitleaks-allow", "--exit-code", str(FOUND),
             "--report-format", "json", "--report-path", "-"],
            input=state, capture_output=True, env=env, cwd=Path(__file__).resolve().parent,
        )
    except OSError:
        raise Stop("gitleaks did not run") from None
    if done.returncode not in (0, FOUND):
        raise Stop("gitleaks failed")
    findings = json.loads(done.stdout)
    if not isinstance(findings, list) or bool(findings) != (done.returncode == FOUND):
        raise Stop("gitleaks failed")
    return len(findings) + len(KEYS.findall(state))


def main() -> int:
    # Ctrl+\ would otherwise be able to leave a core dump, with a state in it.
    resource.setrlimit(resource.RLIMIT_CORE, (0, 0))
    values = pasted("The state bucket", STATE)
    host = host_of(values["AWS_ENDPOINT_URL_S3"])
    states = listed(host, values)
    with_findings = not_checked = 0
    for key in states:
        try:
            found = count(get(host, f"/{BUCKET}/{urllib.parse.quote(key)}", {}, values))
        except (Stop, *ERRORS) as error:
            not_checked += 1
            print(f"{key}: not checked ({error if isinstance(error, Stop) else why(error)})", flush=True)
            continue
        with_findings += found > 0
        print(f"{key}: {found}", flush=True)
    if with_findings or not_checked:
        print(f"{len(states)} state(s): {with_findings} with findings, {not_checked} not checked.")
        return 1
    print(f"{len(states)} state(s) checked: no secret found.")
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except Stop as stop:
        say(f"{stop}. No state was checked.")
        sys.exit(stop.code)
