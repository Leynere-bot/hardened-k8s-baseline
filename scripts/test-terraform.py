#!/usr/bin/env python3
"""Tests the Terraform stacks without any account.

Each stack is applied with Terraform's mocked provider (its *.tftest.hcl file),
then the state that comes out is checked as a whole: a resource that nobody
expected fails too. The backend is read from what Terragrunt renders.
Everything runs in a copy, in a temporary folder.
"""
import json
import re
import runpy
import shutil
import subprocess
import sys
import tempfile
from collections.abc import Iterable
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent
CI_STACKS = {"vps-config", "cloudflare"}
SSH, API = "ssh.example.net", "api.example.net"  # the names in the *.tftest.hcl files
TUNNEL = "cloudflare_zero_trust_tunnel_cloudflared"
APP = "cloudflare_zero_trust_access_application"
DNS = "cloudflare_dns_record"
# Of an Access application: what Cloudflare or the mock fills in.
FILLED_IN = {"id", "aud", "app_launcher_visible", "http_only_cookie_attribute", "skip_app_launcher_login_page"}

failures = 0


def check(name: str, got: object, want: object) -> None:
    global failures
    if got == want:
        print(f"ok   {name}")
        return
    failures += 1
    print(f"FAIL {name}\n  | got  {got}\n  | want {want}")


def run(folder: Path, *command: str) -> str:
    done = subprocess.run(command, cwd=folder, capture_output=True, text=True, stdin=subprocess.DEVNULL, timeout=300)
    if done.returncode:
        sys.exit(f"FAIL {folder.name}: {' '.join(command)}\n{done.stdout[-3000:]}\n{done.stderr[-3000:]}")
    return done.stdout


def set_only(value: object) -> object:
    """The value without what is null or an empty list, at any depth.

    An empty object stays: in a rule of Access, everyone = {} lets everyone in.
    """
    if isinstance(value, dict):
        return {k: v for k, v in ((k, set_only(v)) for k, v in value.items()) if v not in (None, [])}
    if isinstance(value, list):
        return [set_only(v) for v in value]
    return value


def all_resources(module: dict) -> list[dict]:
    """The resources of a module and of the modules that it calls."""
    found = list(module.get("resources", []))
    for child in module.get("child_modules", []):
        found += all_resources(child)
    return found


def apply(folder: Path) -> list[dict]:
    """The resources and data sources in the state, once the stack is applied with the mocked provider."""
    run(folder, "terraform", "init", "-backend=false", "-lockfile=readonly", "-no-color")
    run(folder, "terraform", "validate", "-no-color")
    for line in run(folder, "terraform", "test", "-json", "-verbose").splitlines():
        message = json.loads(line)
        if message["type"] == "test_state":
            return all_resources(message["test_state"]["root_module"])
    sys.exit(f"FAIL {folder.name}: terraform test applied nothing")


def of_type(resources: list[dict], kind: str) -> list[dict]:
    return [one["values"] for one in resources if one["type"] == kind]


def code(files: Iterable[Path]) -> str:
    """The text of Terraform files, without the comments that take a whole line."""
    text = "\n".join(file.read_text() for file in files)
    return re.sub(r"(?m)^\s*(#|//).*$", "", text)


def test_terragrunt(terraform: Path, stacks: list[Path]) -> None:
    unlisted = terraform / "unlisted"
    unlisted.mkdir()
    shutil.copy(terraform / "tunnel" / "terragrunt.hcl", unlisted)
    ci = terraform / "vps-config"
    if not ci.exists():  # its stack comes with #5
        ci.mkdir()
        shutil.copy(terraform / "tunnel" / "terragrunt.hcl", ci)
    folders = sorted({*stacks, unlisted, ci})
    with ThreadPoolExecutor() as pool:
        rendered = pool.map(lambda folder: run(folder, "terragrunt", "render", "--json"), folders)
    configs = {folder: json.loads(text) for folder, text in zip(folders, rendered)}
    for folder, config in configs.items():
        backend = config["generate"]["backend"]["contents"]
        settings = dict(re.findall(r"(?m)^\s*(\w+)\s*=\s*(.+?)\s*$", backend))
        bucket = "state" if folder.name in CI_STACKS else "state-local"
        check(f"{folder.name}: its state goes to {bucket}", settings.get("bucket"), f'"{bucket}"')
        check(f"{folder.name}: its state has its own key", settings.get("key"), f'"{folder.name}/terraform.tfstate"')
        check(f"{folder.name}: an apply takes a lock", settings.get("use_lockfile"), "true")
        check(f"{folder.name}: the bucket's address is in no file", "endpoint" in backend or "://" in backend, False)
        check(f"{folder.name}: no value comes from a file", config.get("inputs") or {}, {})


def test_inputs(stacks: list[Path]) -> None:
    prompt = runpy.run_path(str(REPO / "scripts" / "with-values.py"))["VALUES"]
    check("the prompt knows every stack", sorted(prompt), [stack.name for stack in stacks])
    for stack in stacks:
        asked = {name.removeprefix("TF_VAR_") for name in prompt.get(stack.name, []) if name.startswith("TF_VAR_")}
        declared = set(re.findall(r'(?m)^variable "(\w+)"', code(stack.glob("*.tf"))))
        check(f"{stack.name}: the prompt asks for each variable", asked, declared)


def test_tunnel(resources: list[dict]) -> None:
    kinds = sorted((one["mode"], one["type"]) for one in resources)
    check("tunnel: nothing but the tunnel and its routes", kinds, [("managed", TUNNEL), ("managed", f"{TUNNEL}_config")])
    check("tunnel: no secret in its state", [one["tunnel_secret"] for one in of_type(resources, TUNNEL)], [None])
    routes = [set_only(one["config"]) for one in of_type(resources, f"{TUNNEL}_config")]
    expected = [
        {"hostname": SSH, "service": "ssh://localhost:22"},
        {"hostname": API, "service": "tcp://localhost:6443"},
        {"service": "http_status:404"},
    ]
    check("tunnel: the SSH and API routes, and no other", routes, [{"ingress": expected}])


def test_comparison() -> None:
    for rule in ("everyone", "any_valid_service_token", "certificate"):
        policy = {"include": [{"email": {"email": "a"}, rule: {}, "geo": None}], "exclude": []}
        check(f"the comparison sees {rule} in a rule", set_only(policy), {"include": [{"email": {"email": "a"}, rule: {}}]})


def test_cloudflare(resources: list[dict], routed: set[str]) -> None:
    kinds = {(one["mode"], one["type"]) for one in resources}
    check("cloudflare: nothing but DNS records and Access applications", kinds, {("managed", APP), ("managed", DNS)})
    apps = [{k: v for k, v in set_only(one).items() if k not in FILLED_IN} for one in of_type(resources, APP)]
    behind_access = {one.get("domain") for one in apps}
    records = of_type(resources, DNS)
    check("cloudflare: every name in the DNS is behind Access", {one["name"] for one in records} - behind_access, set())
    check("cloudflare: every name that the tunnel routes is behind Access", routed - behind_access, set())
    check("cloudflare: every name that the tunnel routes is in the DNS", routed, {one["name"] for one in records})
    keys = [(one.get("index"), one["values"].get("domain", one["values"]["name"])) for one in resources]
    check("cloudflare: the key of each resource is its name", [key for key, _ in keys], [name for _, name in keys])
    # Terraform removes what depends on a resource before the resource.
    needs = [one.get("depends_on", []) for one in resources if one["type"] == DNS]
    check("cloudflare: a record goes before its application", needs, [[f"{APP}.server"]] * len(records))
    for one in records:
        target = (one["type"], one["content"], one["proxied"])
        check(f"cloudflare: {one['name']} goes to the tunnel", target, ("CNAME", "invented-tunnel.cfargotunnel.com", True))
    only_me = {
        "name": "maintainer",
        "decision": "allow",
        "precedence": 1,
        "include": [{"email": {"email": "maintainer@example.net"}}],
    }
    for app in apps:
        name = app.get("domain")
        want = {
            "zone_id": "invented-zone",
            "name": name,
            "type": "self_hosted",
            "domain": name,
            "session_duration": "24h",
            "policies": [only_me],
        }
        check(f"cloudflare: Access lets only the maintainer in to {name}", app, want)


def main() -> None:
    with tempfile.TemporaryDirectory() as temporary:
        terraform = Path(temporary) / "terraform"
        shutil.copytree(REPO / "terraform", terraform, ignore=shutil.ignore_patterns(".terraform", ".terragrunt-cache"))
        stacks = sorted({file.parent for file in terraform.glob("*/*.tf")})

        files = [*terraform.rglob("*.tf"), *terraform.rglob("*.tf.json")]
        found = re.findall(r"tunnel_secret|cloudflared_token", code(files))
        check("nothing sets the tunnel's secret or reads its token", found, [])
        test_inputs(stacks)
        test_comparison()
        with ThreadPoolExecutor() as pool:
            states = dict(zip((stack.name for stack in stacks), pool.map(apply, stacks)))
        test_tunnel(states["tunnel"])
        configs = of_type(states["tunnel"], f"{TUNNEL}_config")
        routed = {rule["hostname"] for one in configs for rule in one["config"]["ingress"] if rule["hostname"]}
        test_cloudflare(states["cloudflare"], routed)
        test_terragrunt(terraform, stacks)
    if failures:
        sys.exit(f"{failures} Terraform test(s) failed")
    print("all Terraform tests passed")


main()
