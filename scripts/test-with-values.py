#!/usr/bin/env python3
"""Tests the prompt of `task plan`, `task apply` and `task tf`.

Each case is a real Bash in a pseudo-terminal of its own, where `task` is typed
and invented values are pasted. A stand-in takes the place of Terragrunt: it
notes what it got, then asks a question as Terraform does. Every wait has a
time limit.

Whatever the way out, no value may be on the screen, in the shell, in its
history, in a file, in an argument or in the answer to the question, and the
terminal must be back in its usual mode, with bracketed paste off.
"""
import fcntl
import json
import os
import pty
import runpy
import secrets
import select
import shutil
import signal
import struct
import subprocess
import sys
import tempfile
import termios
import threading
import time
from collections.abc import Callable
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent
MARK = "inv" + secrets.token_hex(6)  # in every invented value, and nowhere else
PROMPT = runpy.run_path(str(REPO / "scripts" / "with-values.py"))
NAMES = PROMPT["VALUES"]["tunnel"]
GOOD = {name: f"{MARK}-{n}=/+" for n, name in enumerate(NAMES)}
GOOD |= {"TF_VAR_ssh_hostname": f"{MARK}-ssh.example.net", "TF_VAR_api_hostname": f"{MARK}-api.example.net"}
LIMIT = 20  # seconds, for each wait: more than the prompt waits for an end marker
SIGNALS = (signal.SIGINT, signal.SIGTERM, signal.SIGHUP, signal.SIGQUIT)
BEGIN, END = "\x1b[200~", "\x1b[201~"  # what a terminal puts around a paste
BRACKETS_ON, BRACKETS_OFF = "\x1b[?2004h", "\x1b[?2004l"  # what asks it to
ENTER = "\r"  # a terminal sends this for Enter, and for each line end of a paste

# What to send, how long to wait, what to kill the prompt with, or what to call.
Step = str | float | signal.Signals | Callable[[], object]
Result = tuple[str, list[str], str]  # the name of a case, what is wrong, and the screen

STAND_IN = """#!/usr/bin/env python3
import json, os, pathlib, select, sys
prefixes = ("AWS_", "CLOUDFLARE_", "CF_", "TF_", "TG_", "TERRAGRUNT_")
arguments = b""
for file in pathlib.Path("/proc").glob("[0-9]*/cmdline"):
    try:
        arguments += file.read_bytes()
    except OSError:
        pass
print("Enter a value: ", end="", flush=True)
answer = b""
while select.select([0], [], [], 1)[0] and (got := os.read(0, 4096)):
    answer += got
print()
json.dump({
    "args": sys.argv[1:],
    "env": {k: v for k, v in os.environ.items() if k.startswith(prefixes)},
    "in arguments": os.environ["MARK_OF_TEST"].encode() in arguments,
    "answer": answer.decode(),
}, open(os.environ["RECORD_OF_TEST"], "w"))
"""


def lines(values: dict[str, str]) -> str:
    """A paste whose last line has no line end."""
    return ENTER.join(f"{name}={value}" for name, value in values.items())


class Session:
    """A Bash in a pseudo-terminal, in a copy of what the tasks need."""

    def __init__(self, folder: Path, script: str = "with-values.py", env: dict[str, str] | None = None):
        self.script = script  # the one that shows the prompt
        self.repo, self.home, self.record = folder / "repo", folder / "home", folder / "record.json"
        (self.repo / "scripts").mkdir(parents=True)
        (self.repo / "terraform" / "tunnel").mkdir(parents=True)
        self.home.mkdir()
        shutil.copy(REPO / "Taskfile.yml", self.repo)
        for name in {"with-values.py", script}:
            shutil.copy(REPO / "scripts" / name, self.repo / "scripts")
        stand_in = folder / "bin" / "terragrunt"
        stand_in.parent.mkdir()
        stand_in.write_text(STAND_IN)
        stand_in.chmod(0o755)
        environment = {
            "PATH": f"{stand_in.parent}:{os.environ['PATH']}",
            "HOME": str(self.home),
            "TMPDIR": str(self.home),
            "HISTFILE": str(self.home / "history"),
            "TERM": "dumb",
            "PS1": "READY> ",
            "RECORD_OF_TEST": str(self.record),
            # None of them may reach Terraform.
            "TF_LOG": "trace",
            **{f"{prefix}_OTHER": "other" for prefix in ("AWS", "CLOUDFLARE", "CF", "TF", "TG", "TERRAGRUNT")},
            "MARK_OF_TEST": MARK,
            **(env or {}),
        }
        self.master, slave = pty.openpty()
        fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 50, 200, 0, 0))
        # setsid --ctty makes the pseudo-terminal the terminal of this Bash.
        self.bash = subprocess.Popen(
            ["setsid", "--ctty", "bash", "--noprofile", "--norc", "-i"],
            cwd=self.repo, env=environment, stdin=slave, stdout=slave, stderr=slave,
        )
        os.close(slave)
        os.set_blocking(self.master, False)
        self.screen = ""
        self.seen = 0

    def pump(self, end: float, data: bytes = b"") -> bytes:
        """Reads what is on the screen, or writes some of the data, and returns the rest of it.

        Both at once: a shell that echoes a paste stops reading it when nobody reads the screen.
        """
        left = end - time.monotonic()
        readable, writable, _ = select.select([self.master], [self.master] if data else [], [], max(0, left))
        if left <= 0 or not (readable or writable):
            raise TimeoutError(f"still waiting after {LIMIT} s")
        if readable:
            self.screen += os.read(self.master, 65536).decode(errors="replace")
        else:
            data = data[os.write(self.master, data[:1024]) :]
        return data

    def wait(self, text: str) -> None:
        """Reads the screen until the text shows up, after what was waited for before."""
        end = time.monotonic() + LIMIT
        while text not in self.screen[self.seen :]:
            self.pump(end)
        self.seen = self.screen.index(text, self.seen) + len(text)

    def send(self, text: str) -> None:
        end, data = time.monotonic() + LIMIT, text.encode()
        while data:
            data = self.pump(end, data)

    def kill_prompt(self, number: signal.Signals) -> None:
        for process in Path("/proc").glob("[0-9]*"):
            try:
                command = (process / "cmdline").read_bytes().split(b"\0")
                if f"scripts/{self.script}".encode() in command and (process / "cwd").resolve() == self.repo.resolve():
                    os.kill(int(process.name), number)
                    return
            except OSError:
                continue
        raise RuntimeError("the prompt is not running")

    def close(self) -> None:
        self.bash.kill()
        self.bash.wait(LIMIT)
        os.close(self.master)


def attempt(session: Session, command: str, steps: list[Step]) -> list[str]:
    """Runs one case, and says what is wrong with what does not depend on it."""
    session.wait("READY> ")
    session.send("stty -g >$HOME/before" + ENTER)
    session.wait("READY> ")
    session.send(command + ENTER)
    session.wait("Nothing is shown.")
    session.wait("\n")
    for step in steps:
        if isinstance(step, float):
            time.sleep(step)
        elif isinstance(step, signal.Signals):
            session.kill_prompt(step)
        elif callable(step):
            step()
        else:
            session.send(step)
    session.wait("READY> ")
    time.sleep(0.2)  # what is left of a paste would reach the shell now
    session.send("stty -g >$HOME/after; echo end-$((40 + 2))" + ENTER)
    session.wait("end-42")
    session.wait("READY> ")
    session.send("exit" + ENTER)
    session.bash.wait(LIMIT)

    wrong = []
    if MARK in session.screen or "LEFT" in session.screen:
        wrong.append("a piece of the paste is on the screen")
    history = (session.home / "history").read_text()
    if "end-$((40 + 2))" not in history:
        wrong.append("the history was not kept, so it proves nothing")
    for file in [*session.repo.rglob("*"), *session.home.rglob("*")]:
        if file.is_file() and (MARK in (text := file.read_text(errors="replace")) or "LEFT" in text):
            wrong.append(f"a piece of the paste is in {file.name}")
    if (session.home / "before").read_text() != (session.home / "after").read_text():
        wrong.append("the terminal is not back in its usual mode")
    return wrong


def case(name: str, steps: list[Step], says: str, runs: list[str] | None = None, command: str = "task apply STACK=tunnel") -> Result:
    with tempfile.TemporaryDirectory() as temporary:
        session = Session(Path(temporary))
        try:
            wrong = attempt(session, command, steps)
            # On before the paste is asked for, and off before anything else is said.
            _, on, after = session.screen.partition(BRACKETS_ON)
            asked, off, after = after.partition(BRACKETS_OFF)
            if not (on and off and "Paste them" in asked) or "Nothing was run" in asked or "values read" in asked:
                wrong.append("bracketed paste was not turned on, then off")
            if BRACKETS_ON in after:
                wrong.append("bracketed paste was left on")
            if says not in session.screen:
                wrong.append(f"the screen does not say {says!r}")
            if session.record.exists() != (runs is not None):
                wrong.append("Terraform ran" if session.record.exists() else "Terraform did not run")
            elif runs is not None:
                got = json.loads(session.record.read_text())
                want = {
                    "args": ["run", "--working-dir", str(session.repo.resolve() / "terraform" / "tunnel"), "--", *runs],
                    "env": GOOD,
                    "in arguments": False,
                    "answer": "",
                }
                wrong += [f"wrong {key}: {got[key]}" for key in want if got[key] != want[key]]
        except (TimeoutError, OSError, RuntimeError, subprocess.TimeoutExpired) as error:
            wrong = [f"{type(error).__name__}: {error}"]
        finally:
            session.close()
        return name, wrong, session.screen


def refuses(name: str, args: list[str], says: str) -> Result:
    """A call that must stop before the prompt, here without a terminal."""
    done = subprocess.run(
        [sys.executable, "-I", str(REPO / "scripts" / "with-values.py"), *args],
        input=lines(GOOD) + "\n\n", capture_output=True, text=True, timeout=LIMIT,
    )
    ok = done.returncode == 2 and says in done.stderr and MARK not in done.stdout + done.stderr
    return name, [] if ok else [f"exit {done.returncode}"], done.stdout + done.stderr


def host_names(name: str) -> Result:
    """What the prompt makes of host names, without a terminal."""
    wrong = []
    good = ["ssh.example.net", "a.b", "k8s-api.my-domain.dev", "xn--bcher-kva.example.net", "notexample.com", "example.com.net"]
    bad = ["localhost", "", "ssh..net", ".example.net", "ssh.example.net.", "-ssh.example.net", "ssh-.example.net", "SSH.example.net",
           "*.example.net", "ssh_1.example.net", "203.0.113.10", "https://ssh.example.net", "ssh.example.net:22", "ssh.example.net/x",
           "a" * 64 + ".example.net", "a." * 130 + "net", "example.com", "ssh.example.com", "a.ssh.example.com"]
    for value in good + bad:
        for host in ("TF_VAR_ssh_hostname", "TF_VAR_api_hostname"):
            paste = "\n".join(f"{n}={v}" for n, v in (GOOD | {host: value}).items())
            try:
                PROMPT["parse"](paste.encode(), NAMES)
                passes, said = True, ""
            except PROMPT["Stop"] as stop:
                passes, said = False, str(stop)
            if passes != (value in good):
                wrong.append(f"{host}={value} {'passes' if passes else 'is refused'}")
            if value and value in said:
                wrong.append(f"the refusal shows {value}")
    return name, wrong, ""


def brackets_first(name: str) -> Result:
    """Looks at the terminal at the moment when bracketed paste is turned off."""
    master, slave = pty.openpty()
    ask, silent = PROMPT["ask"], {}

    def note(fd: int, sequence: bytes) -> None:
        silent[sequence.decode()] = not termios.tcgetattr(fd)[3] & termios.ECHO

    def paste(text: str) -> None:
        if text.startswith("Paste them"):
            os.write(master, (PASTE + ENTER + ENTER).encode())

    ask.__globals__.update(set_brackets=note, say=paste)
    # As a signal would: it ends the prompt whatever the mode of the terminal.
    stop = threading.Timer(LIMIT, ask.__globals__["signals"].append, (signal.SIGTERM,))
    stop.start()
    try:
        ask(slave, "tunnel", NAMES)
    except PROMPT["Stop"] as error:
        return name, [f"the prompt stopped: {error}"], ""
    finally:
        stop.cancel()
        os.close(master)
        os.close(slave)
    return name, [] if silent == {BRACKETS_ON: True, BRACKETS_OFF: True} else [f"the terminal is silent: {silent}"], ""


# What is left of a paste, once the prompt is over: a line that would answer
# Terraform's question, one the shell would run, and a piece without a line end.
LEFT = f"yes{ENTER}echo LEFT{ENTER}{MARK}-LEFT"
PASTE = lines(GOOD)
BAD_LINE = PASTE.replace(NAMES[2], f"{MARK}-NOT-A-NAME")
TOO_MANY = f"{PASTE}{ENTER}EXTRA={MARK}"
CUT = PASTE[:-12]
APPLY = ["apply"]

CASES = [
    # Success.
    (case, "success: a last line without a line end", [PASTE, 0.2, ENTER + ENTER], "7 values read", APPLY),
    (case, "success: a last line with its line end", [PASTE + ENTER, 0.2, ENTER], "7 values read", APPLY),
    (case, "success: one Enter too many", [PASTE + ENTER, 0.2, ENTER, 0.2, ENTER], "7 values read", APPLY),
    (case, "success: Windows line ends", [PASTE.replace(ENTER, "\r\n"), 0.2, ENTER + ENTER], "7 values read", APPLY),
    (case, "success: a paste that comes in two pieces", [CUT, 0.3, PASTE[-12:], ENTER + ENTER], "7 values read", APPLY),
    # Refused, with a last line without a line end.
    (case, "refused line", [BAD_LINE, 0.2, ENTER + ENTER], "refused: line 3 does not"),
    (case, "too many lines", [TOO_MANY, 0.2, ENTER + ENTER], "refused: too many lines, 8 instead of 7"),
    (case, "a missing value", [lines({n: GOOD[n] for n in NAMES[1:]}), ENTER + ENTER], f"refused: missing {NAMES[0]}"),
    (case, "a value given twice", [PASTE.replace(NAMES[1], NAMES[0]), ENTER + ENTER], "a second time"),
    (case, "an empty value", [PASTE.replace(GOOD[NAMES[0]], ""), ENTER + ENTER], "refused: the value on line 1"),
    (case, "a quoted value", [PASTE.replace(MARK, f'"{MARK}'), ENTER + ENTER], "refused: the value on line 1"),
    (case, "a value with a space", [PASTE.replace(MARK, f"{MARK} "), ENTER + ENTER], "refused: the value on line 1"),
    (case, "far too much text", [f"{MARK}LEFT" * 2000], "refused: too much text"),
    # The same ways out, with more of the paste behind an empty line.
    (case, "success, then what is left", [PASTE + ENTER + ENTER + LEFT], "refused: there is text after"),
    (case, "success, then what is left, late", [PASTE + ENTER + ENTER, 0.4, LEFT], "refused: there is text after"),
    (case, "refused line, then what is left", [BAD_LINE + ENTER + ENTER + LEFT], "refused: there is text after"),
    (case, "too many lines, then what is left", [TOO_MANY + ENTER + ENTER + LEFT], "refused: there is text after"),
    # Stopped.
    (case, "Ctrl+C on a last line without a line end", [PASTE, 0.2, "\x03"], "exit status 130"),
    (case, "Ctrl+C that cuts a paste", [CUT + "\x03" + LEFT], "exit status 130"),
    (case, "Ctrl+C, then what is left, late", [CUT + "\x03", 0.4, LEFT], "exit status 130"),
    (case, "Ctrl+D", [CUT, 0.2, "\x04"], "exit status 130"),
    (case, "Ctrl+Z", [CUT, 0.2, "\x1a"], "exit status 130"),
    (case, "Ctrl+\\", [CUT, 0.2, "\x1c"], "exit status 130"),
    *((case, one.name, [CUT, 0.3, one, LEFT], f"exit status {128 + one}") for one in SIGNALS),
    *((case, f"{one.name} during the clean-up", [PASTE + ENTER + ENTER, 0.4, one, LEFT], f"exit status {128 + one}") for one in SIGNALS),
    # Bracketed paste. Every case above is a paste without markers.
    (case, "markers: success", [BEGIN + PASTE + END, 0.2, ENTER + ENTER], "7 values read", APPLY),
    (case, "markers: success, with a last line end", [BEGIN + PASTE + ENTER + END, 0.2, ENTER], "7 values read", APPLY),
    (case, "markers: each one cut between two reads",
     [BEGIN[:4], 0.3, BEGIN[4:] + PASTE + END[:2], 0.3, END[2:], 0.3, ENTER + ENTER], "7 values read", APPLY),
    (case, "markers: refused line", [BEGIN + BAD_LINE + END, 0.2, ENTER + ENTER], "refused: line 3 does not"),
    # The paste stops for longer than the prompt waits after a paste without markers.
    (case, "markers: Ctrl+C, a pause, then the rest", [BEGIN + CUT + "\x03", 2.5, LEFT + END], "exit status 130"),
    (case, "markers: the same, with a begin marker cut in two", [BEGIN[:4], 0.3, BEGIN[4:] + CUT + "\x03", 2.5, LEFT + END], "exit status 130"),
    (case, "markers: too much text, a pause, then the rest", [BEGIN + f"{MARK}LEFT" * 2000, 2.5, LEFT + END], "refused: too much text"),
    (case, "markers: an empty line, a pause, then the rest", [BEGIN + PASTE + ENTER + ENTER, 2.5, LEFT + END], "refused: there is text after"),
    (case, "markers: SIGTERM, a pause, then the rest", [BEGIN + CUT, 0.3, signal.SIGTERM, 2.5, LEFT + END], "exit status 143"),
    (case, "markers: an end marker that never comes", [BEGIN + CUT + "\x03"], "exit status 130"),
    (case, "markers: success, but the end marker never comes", [BEGIN + PASTE + ENTER + ENTER], "refused: the end of the paste"),
    (brackets_first, "markers: off before the terminal is given back"),
    # Host names.
    (case, "a host name in example.com", [PASTE.replace("example.net", "example.com"), ENTER + ENTER], "TF_VAR_ssh_hostname is an example"),
    (case, "the same host name twice", [PASTE.replace("-api.", "-ssh."), ENTER + ENTER], "are the same"),
    (host_names, "host names: which ones pass"),
    # The other tasks.
    (case, "task plan takes no lock", [PASTE + ENTER + ENTER], "7 values read", ["plan", "-lock=false"], "task plan STACK=tunnel"),
    (case, "task tf passes its command on", [PASTE + ENTER + ENTER], "7 values read",
     ["state", "show", 'a["b c"]'], "task tf STACK=tunnel -- state show 'a[\"b c\"]'"),
    # Without a prompt.
    (refuses, "a stack that does not exist", ["../tunnel", "plan"], "no such stack"),
    (refuses, "no Terraform command", ["tunnel"], "usage"),
    (refuses, "values that do not come from a terminal", ["tunnel", "plan"], "this is not one"),
]


def main(cases: list[tuple], what: str) -> None:
    with ThreadPoolExecutor(8) as pool:
        results = list(pool.map(lambda one: one[0](*one[1:]), cases))
    failed = 0
    for name, wrong, screen in results:
        print(f"{'FAIL' if wrong else 'ok  '} {name}")
        if wrong:
            failed += 1
            print("".join(f"  | {line}\n" for line in [*wrong, "the screen:", *screen.splitlines()]), end="")
    if failed:
        sys.exit(f"{failed} {what} test(s) failed")
    print(f"all {what} tests passed")


if __name__ == "__main__":
    main(CASES, "prompt")
