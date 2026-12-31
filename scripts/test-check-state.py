#!/usr/bin/env python3
"""Tests `task check-state`, without any account.

Each case types the task in a real Bash, in the pseudo-terminal of
test-with-values.py, and pastes invented values. The bucket is an HTTPS server
on 127.0.0.1, with a certificate made for the run. gitleaks is the real one,
but where a case says otherwise. The invented keys are made at run time, so that
this file holds none.

Whatever the way out, no piece of a state, of a key or of the paste may be on
the screen or in a file, the endpoint may not be on the screen, and the bucket
may only get signed GET requests, for what it has to give.
"""
import json
import runpy
import secrets
import signal
import ssl
import string
import subprocess
import sys
import tempfile
import threading
import time
import urllib.parse
from dataclasses import dataclass
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

SCRIPTS = Path(__file__).resolve().parent
TERMINAL = runpy.run_path(str(SCRIPTS / "test-with-values.py"))
CHECK = runpy.run_path(str(SCRIPTS / "check-state.py"))
Session, attempt, MARK, ENTER, LIMIT = (TERMINAL[name] for name in ("Session", "attempt", "MARK", "ENTER", "LIMIT"))
Step, Result = TERMINAL["Step"], TERMINAL["Result"]

ADDRESS = "127.0.0.1"
KEY_ID, SECRET = f"{MARK}-id", f"{MARK}-secret/+="
FOLDER = tempfile.TemporaryDirectory()  # removed at the end of the run
CERTIFICATES = Path(FOLDER.name)
MINE, OTHER = "cloudflare/terraform.tfstate", "removed stack/terraform.tfstate"  # a space, to be quoted
LIST = "/state?list-type=2"


@dataclass
class Answer:
    """What the bucket gives for a path."""

    body: bytes = b""
    status: int = 200
    location: str = ""
    cut: bool = False  # the connection ends before the body does
    halts: bool = False  # half of the body, then nothing until the case is over


def chars(alphabet: str, length: int) -> str:
    return "".join(secrets.choice(alphabet) for _ in range(length))


def state(content: str = "nothing", field: str = "input", index_key: str = "ssh.example.net") -> bytes:
    """A state like the one of `cloudflare`, with MARK at its start.

    A case chooses a content, its field, and the key of `for_each`.
    """
    zone, host = secrets.token_hex(16), "ssh.example.net"
    application = {
        "id": secrets.token_hex(16), "zone_id": zone, "aud": secrets.token_hex(32), "name": host, "domain": host,
        "type": "self_hosted", "session_duration": "24h",
        "policies": [{"name": "maintainer", "include": [{"email": {"email": "someone@example.net"}}]}],
    }
    record = {
        "id": secrets.token_hex(16), "zone_id": zone, "name": host, "type": "CNAME",
        "content": f"{secrets.token_hex(4)}-0000-4000-8000-{secrets.token_hex(6)}.cfargotunnel.com",
    }
    server = {"service_name": f"vps-{secrets.token_hex(4)}.vps.ovh.net", "ip": "203.0.113.10"}
    return json.dumps({
        "version": 4, "terraform_version": "1.17.3", "serial": 3, "lineage": MARK, "outputs": {},
        "resources": [
            {"mode": "managed", "type": kind, "name": "server", "instances": [{**index, "attributes": attributes}]}
            for kind, index, attributes in (
                ("cloudflare_zero_trust_access_application", {"index_key": index_key}, application),
                ("cloudflare_dns_record", {"index_key": index_key}, record),
                ("ovh_vps", {}, server), ("terraform_data", {}, {field: content}),
            )
        ],
    }, indent=2).encode()


def listing(names: list[str], truncated: str = "false") -> Answer:
    contents = "".join(f"<Contents><Key>{name}</Key><Size>1</Size></Contents>" for name in names)
    return Answer(
        '<?xml version="1.0" encoding="UTF-8"?><ListBucketResult xmlns="http://s3.amazonaws.com/doc/2006-03-01/">'
        f"<Name>state</Name><IsTruncated>{truncated}</IsTruncated>{contents}</ListBucketResult>".encode()
    )


def path_of(name: str) -> str:
    return f"/state/{urllib.parse.quote(name)}"


class Bucket(ThreadingHTTPServer):
    """The stand-in for the bucket. It notes each request, and what is wrong with it."""

    daemon_threads = True

    def __init__(self, answers: dict[str, Answer], certificate: str):
        super().__init__((ADDRESS, 0), Handler)
        self.answers, self.asked, self.wrong = answers, [], []
        self.halfway, self.over = threading.Event(), threading.Event()
        context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        context.load_cert_chain(CERTIFICATES / f"{certificate}.crt", CERTIFICATES / f"{certificate}.key")
        # The handshake is left to the thread of the request: it can fail.
        self.socket = context.wrap_socket(self.socket, server_side=True, do_handshake_on_connect=False)
        threading.Thread(target=self.serve_forever, args=(0.05,), daemon=True).start()

    def handle_error(self, *_: object) -> None:
        pass  # a client that refuses the certificate, or that was killed

    def close(self) -> None:
        self.over.set()
        self.shutdown()
        self.server_close()


class Handler(BaseHTTPRequestHandler):
    server: Bucket

    def log_message(self, *_: object) -> None:
        pass

    def answer(self) -> None:
        self.server.asked.append(self.path)
        if self.command != "GET":
            self.server.wrong.append(f"a {self.command} request")
        if SECRET in f"{self.requestline}\n{self.headers}":
            self.server.wrong.append("the secret is in a request")
        path, _, query = self.path.partition("?")
        want = CHECK["signature"](self.headers["Host"], path, dict(urllib.parse.parse_qsl(query)), SECRET, self.headers["X-Amz-Date"] or "")
        if f"Credential={KEY_ID}/" not in (sent := self.headers["Authorization"] or "") or not sent.endswith(f"Signature={want}"):
            self.server.wrong.append("a request is not signed as it should be")

        answer = self.server.answers.get(self.path, Answer(status=404))
        self.send_response(answer.status)
        if answer.location:
            self.send_header("Location", answer.location)
        self.send_header("Content-Length", str(len(answer.body)))
        self.end_headers()
        self.wfile.write(answer.body[: len(answer.body) // 2] if answer.cut or answer.halts else answer.body)
        self.wfile.flush()
        if answer.halts:
            self.server.halfway.set()
            self.server.over.wait(LIMIT * 2)

    do_GET = do_HEAD = do_POST = do_PUT = do_DELETE = answer


def printed(screen: str) -> list[str]:
    """What the script says once the prompt is over."""
    _, _, after = screen.partition(TERMINAL["BRACKETS_OFF"])
    said = []
    for line in after.splitlines():
        if line.startswith(("task: ", "READY> ")):
            break
        said.append(line)
    return said


def case(
    name: str, objects: dict[str, Answer], says: list[str], code: int, *, answers: dict[str, Answer] | None = None,
    asks: list[str] | None = None, key: str = "", steps: list[Step] | None = None, extra: str = "",
    gitleaks: str = "", ignores: str = "", certificate: str = "good", trusted: bool = True,
) -> Result:
    """Runs the task on a bucket that holds these objects.

    says: all that the script prints after the prompt. asks: the requests that
    the bucket gets, the list and each state unless told otherwise. answers:
    what the bucket gives in place of the usual answer. key: what may not be on
    the screen. gitleaks: a script that takes its place. ignores: what the
    .gitleaksignore of the repository holds.
    """
    given = {LIST: listing(list(objects)), **{path_of(one): answer for one, answer in objects.items()}, **(answers or {})}
    if asks is None:
        asks = [LIST, *(path_of(one) for one in objects if not one.endswith(".tflock"))]
    bucket = Bucket(given, certificate)
    with tempfile.TemporaryDirectory() as temporary:
        env = {"GITLEAKS_CONFIG": "/nowhere"}  # gitleaks would fail if it got this
        if trusted:
            env["SSL_CERT_FILE"] = str(CERTIFICATES / f"{certificate}.crt")
        session = Session(Path(temporary), "check-state.py", env)
        try:
            if ignores:
                (session.repo / ".gitleaksignore").write_text(ignores)
            if gitleaks:
                stand_in = Path(temporary) / "bin" / "gitleaks"
                stand_in.write_text(gitleaks)
                stand_in.chmod(0o755)
            values = {"AWS_ENDPOINT_URL_S3": f"https://{ADDRESS}:{bucket.server_port}", "AWS_ACCESS_KEY_ID": KEY_ID, "AWS_SECRET_ACCESS_KEY": SECRET}
            paste = TERMINAL["lines"](values) + extra + ENTER + ENTER
            # A step that is a function gets what it may have to look at.
            calls = [(lambda step=step: step(bucket, session)) if callable(step) else step for step in steps or []]
            wrong = attempt(session, "task check-state", [paste, *calls])
            screen = session.screen
            if (said := printed(screen)) != says:
                wrong.append(f"it says {said} instead of {says}")
            if code and f"exit status {code}" not in screen or not code and "exit status" in screen:
                wrong.append(f"the exit code is not {code}")
            if ADDRESS in screen:
                wrong.append("the endpoint is on the screen")
            if any(line in screen for line in key.splitlines()):
                wrong.append("a piece of the key is on the screen")
            if bucket.asked != asks:
                wrong.append(f"it asks for {bucket.asked} instead of {asks}")
            wrong += bucket.wrong
        except (TimeoutError, OSError, RuntimeError, subprocess.TimeoutExpired) as error:
            wrong = [f"{type(error).__name__}: {error}"]
        finally:
            session.close()
            bucket.close()
        return name, wrong, session.screen


def aws_examples(name: str) -> Result:
    """The two signatures that AWS publishes for requests like ours.

    https://docs.aws.amazon.com/AmazonS3/latest/API/sig-v4-header-based-auth.html
    """
    published = "wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY"  # an example of the same page
    wrong = []
    for query, want in (
        ({"lifecycle": ""}, "fea454ca298b7da1c68078a5d1bdbfbbe0d65c699e0f91ac7a200a0136783543"),
        ({"max-keys": "2", "prefix": "J"}, "34b48302e7b5fa45bde8084f4b7868a86f0a534bc59db6670ed5711ef69dc6f7"),
    ):
        got = CHECK["signature"]("examplebucket.s3.amazonaws.com", "/", query, published, "20130524T000000Z", "us-east-1")
        if got != want:
            wrong.append(f"{query}: {got} instead of {want}")
    return name, wrong, ""


def endpoints(name: str) -> Result:
    """Which endpoints pass, without a terminal."""
    good = {"https://a1.example.net": "a1.example.net", "https://a1.example.net/": "a1.example.net", "https://a1.example.net:8443": "a1.example.net:8443"}
    bad = ["http://a1.example.net", "a1.example.net", "https://", "https:///state", "https://a1.example.net/state", "https://user@a1.example.net",
           "https://user:pass@a1.example.net", "https://a1.example.net?x=1", "https://a1.example.net/?x=1", "https://a1.example.net#x",
           "https://a1.example.net:0", "https://a1.example.net:65536", "https://a1.example.net:x", "https://a1.example.net:", "https://a1.example.net\n"]
    wrong = []
    for value in [*good, *bad]:
        try:
            got = CHECK["host_of"](value)
        except CHECK["Stop"] as stop:
            got = None
            if "a1" in str(stop):
                wrong.append(f"the refusal shows {value!r}")
        if got != good.get(value):
            wrong.append(f"{value!r} gives {got}")
    return name, wrong, ""


def no_gitleaks(name: str) -> Result:
    """A state is not checked when gitleaks is not installed."""
    code = "import runpy, sys; runpy.run_path(sys.argv[1])['count'](b'{}')"
    done = subprocess.run(
        [sys.executable, "-I", "-c", code, str(SCRIPTS / "check-state.py")],
        env={"PATH": str(CERTIFICATES)}, capture_output=True, text=True, timeout=LIMIT,
    )
    return name, [] if done.returncode and "Stop: gitleaks did not run" in done.stderr else [f"exit {done.returncode}"], done.stderr


def make_certificate(name: str, subject: str) -> None:
    subprocess.run(
        ["openssl", "req", "-x509", "-newkey", "ec", "-pkeyopt", "ec_paramgen_curve:prime256v1", "-nodes", "-days", "2", "-subj", "/CN=test",
         "-addext", f"subjectAltName={subject}", "-keyout", str(CERTIFICATES / f"{name}.key"), "-out", str(CERTIFICATES / f"{name}.crt")],
        check=True, capture_output=True, timeout=LIMIT,
    )


def half_read(bucket: Bucket, _session: object) -> None:
    if not bucket.halfway.wait(LIMIT):
        raise TimeoutError("no download has begun")
    time.sleep(0.3)  # the task has read that half


def search_begun(_bucket: Bucket, session: object) -> None:
    end = time.monotonic() + LIMIT
    while not (session.home / "searching").exists():
        if time.monotonic() > end:
            raise TimeoutError("gitleaks was not started")
        time.sleep(0.05)


def finds(name: str, key: str, number: int, body: bytes = b"") -> Result:
    says = [READ, f"{MINE}: {number}", "1 state(s): 1 with findings, 0 not checked."]
    return case(name, {MINE: Answer(body or state(key))}, says, 1, key=key)


def ignored(name: str) -> Result:
    """Neither a comment in the state nor a file in the folder hides a finding."""
    body = state(f"{GITHUB} gitleaks:allow")
    line = body[: body.index(GITHUB.encode())].count(b"\n") + 1
    says = [READ, f"{MINE}: 1", "1 state(s): 1 with findings, 0 not checked."]
    return case(name, {MINE: Answer(body)}, says, 1, key=GITHUB, ignores=f":github-pat:{line}\n")


def unread(name: str, answer: Answer, reason: str) -> Result:
    """A state that cannot be read, beside a clean one that must still be checked."""
    says = [READ, f"{MINE}: not checked ({reason})", f"{OTHER}: 0", "2 state(s): 0 with findings, 1 not checked."]
    return case(name, {MINE: answer, OTHER: CLEAN}, says, 1)


def unlisted(name: str, answer: Answer, reason: str) -> Result:
    return case(name, {MINE: CLEAN}, [READ, f"{reason}. No state was checked."], 1, answers={LIST: answer}, asks=[LIST])


def bad_certificate(name: str, certificate: str, trusted: bool) -> Result:
    says = [READ, "cannot list the bucket (SSLCertVerificationError). No state was checked."]
    return case(name, {MINE: CLEAN}, says, 1, asks=[], certificate=certificate, trusted=trusted)


def killed(name: str, number: signal.Signals, step: Step, answer: Answer, gitleaks: str = "") -> Result:
    return case(name, {MINE: answer}, [READ], 128 + number, steps=[step, number], gitleaks=gitleaks)


def broken_gitleaks(name: str) -> Result:
    says = [READ, f"{MINE}: not checked (gitleaks failed)", "1 state(s): 0 with findings, 1 not checked."]
    return case(name, {MINE: CLEAN}, says, 1, gitleaks="#!/bin/sh\ncat >/dev/null\necho '[]'\nexit 1\n")


def fourth_line(name: str) -> Result:
    says = ["refused: too many lines, 4 instead of 3. No state was checked."]
    return case(name, {MINE: CLEAN}, says, 1, asks=[], extra=f"{ENTER}EXTRA={MARK}")


BECH32 = "QPZRY9X8GF2TVDW0S3JN54KHCE6MUA7L"
LETTERS = string.ascii_letters + string.digits
AGE = "AGE-SECRET-KEY-1" + chars(BECH32, 58)
CUT_AGE = "AGE-SECRET-KEY-" + chars(BECH32, 9)
FIRST, LAST = (f"-----{word} PRIVATE KEY-----" for word in ("BEGIN", "END"))
PRIVATE = "\n".join([FIRST, chars(LETTERS, 64), chars(LETTERS, 64), LAST])
CUT_PRIVATE = "-----BEGIN OPENSSH PRIVATE KEY-----"
GITHUB = "ghp_" + chars(LETTERS, 36)
# No vowel: gitleaks lets a random key pass when one of its stop words is in it by chance.
RANDOM = "".join(one + chars(string.digits, 1) for one in secrets.SystemRandom().sample("BCDFGHJKLMNPQRSTVWXZ", 20))
DIGIT_HOST = "ssh7.vornak-tilsup.test"

CLEAN = Answer(state())
READ = "3 values read."
# Runs until its case is over: the file goes away with the case's folder.
SLOW = '#!/bin/sh\ncat >/dev/null\n: >"$HOME/searching"\nwhile [ -e "$HOME/searching" ]; do sleep 0.1; done\n'
SIGNALS = (signal.SIGINT, signal.SIGTERM, signal.SIGQUIT, signal.SIGKILL)

CASES = [
    (case, "a clean state, and a lock that is left alone", {MINE: CLEAN, f"{MINE}.tflock": CLEAN},
     [READ, f"{MINE}: 0", "1 state(s) checked: no secret found."], 0),
    (case, "a host name with a digit as index_key", {MINE: Answer(state(index_key=DIGIT_HOST))},
     [READ, f"{MINE}: 0", "1 state(s) checked: no secret found."], 0),
    # What the exception for that host name must not hide. Two resources have the index_key.
    (finds, "a random key as index_key", RANDOM, 2, state(index_key=RANDOM)),
    (finds, "a GitHub token as index_key", GITHUB, 2, state(index_key=GITHUB)),
    (finds, "a host name with a digit as api_key", DIGIT_HOST, 1, state(DIGIT_HOST, "api_key")),
    # One key of each kind. Both searches find a whole key, and one of them the rest.
    (finds, "a whole age key", AGE, 2),
    (finds, "a cut age key", CUT_AGE, 1),
    (finds, "a whole private key", PRIVATE, 2),
    (finds, "a cut private key", CUT_PRIVATE, 1),
    (finds, "a GitHub token", GITHUB, 1),
    (ignored, "a GitHub token that gitleaks is told to ignore"),
    (case, "a key in the second state only", {MINE: CLEAN, OTHER: Answer(state(CUT_AGE))},
     [READ, f"{MINE}: 0", f"{OTHER}: 1", "2 state(s): 1 with findings, 0 not checked."], 1),
    # A state that cannot be read.
    (unread, "a state: HTTP 403", Answer(CLEAN.body, status=403), "HTTP 403"),
    (unread, "a state: cut", Answer(CLEAN.body, cut=True), "IncompleteRead"),
    (unread, "a state: empty", Answer(), "JSONDecodeError"),
    (unread, "a state: not JSON", Answer(f"<p>{MARK}</p>".encode()), "JSONDecodeError"),
    (unread, "a state: JSON, but not an object", Answer(f'["{MARK}"]'.encode()), "not a JSON object"),
    (unread, "a state: a redirect, not followed", Answer(status=307, location="/elsewhere"), "HTTP 307"),
    (broken_gitleaks, "gitleaks fails"),
    (no_gitleaks, "gitleaks is not installed"),
    # A bucket that cannot be listed.
    (unlisted, "the list: HTTP 403", Answer(status=403), "cannot list the bucket (HTTP 403)"),
    (unlisted, "the list: not XML", Answer(MARK.encode()), "cannot list the bucket (ParseError)"),
    (unlisted, "the list: no state, only a lock", listing([f"{MINE}.tflock"]), "there is no state in the bucket"),
    (unlisted, "the list: more than one page", listing([MINE], "true"), "the bucket holds more objects than one list gives"),
    (bad_certificate, "a certificate that is not trusted", "good", False),
    (bad_certificate, "a certificate for another host", "other", True),
    # Killed.
    *((killed, f"{one.name} during a download", one, half_read, Answer(CLEAN.body, halts=True)) for one in SIGNALS),
    *((killed, f"{one.name} while gitleaks runs", one, search_begun, CLEAN, SLOW) for one in SIGNALS),
    (fourth_line, "a paste with a fourth line"),
    # Without a terminal.
    (aws_examples, "the signatures that AWS publishes"),
    (endpoints, "endpoints: which ones pass"),
]


if __name__ == "__main__":
    make_certificate("good", f"IP:{ADDRESS}")
    make_certificate("other", "DNS:other.example.net")
    TERMINAL["main"](CASES, "check-state")
