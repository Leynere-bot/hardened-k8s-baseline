#!/usr/bin/env python3
"""Tests the prompt of `task plan`, `task apply` and `task tf`.

Each case is a real Bash in a pseudo-terminal of its own, where `task` is typed
and invented values are pasted. A stand-in takes the place of Terragrunt: it
notes what it got, then asks a question as Terraform does. Every wait has a
time limit.

Whatever the way out, no value may be on the screen, in the shell, in its
history, in a file, in an argument or in the answer to the question, and the
terminal must be back in its usual mode.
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
import time
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent
MARK = "inv" + secrets.token_hex(6)  # in every invented value, and nowhere else
NAMES = runpy.run_path(str(REPO / "scripts" / "with-values.py"))["VALUES"]["tunnel"]
GOOD = {name: f"{MARK}-{n}=/+" for n, name in enumerate(NAMES)}
LIMIT = 15  # seconds, for each wait
ENTER = "\r"  # a terminal sends this for Enter, and for each line end of a paste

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

    def __init__(self, folder: Path):
        self.repo, self.home, self.record = folder / "repo", folder / "home", folder / "record.json"
        (self.repo / "scripts").mkdir(parents=True)
        (self.repo / "terraform" / "tunnel").mkdir(parents=True)
        self.home.mkdir()
        shutil.copy(REPO / "Taskfile.yml", self.repo)
        shutil.copy(REPO / "scripts" / "with-values.py", self.repo / "scripts")
        stand_in = folder / "bin" / "terragrunt"
        stand_in.parent.mkdir()
        stand_in.write_text(STAND_IN)
        stand_in.chmod(0o755)
        env = {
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
        }
        self.master, slave = pty.openpty()
        fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 50, 200, 0, 0))
        # setsid --ctty makes the pseudo-terminal the terminal of this Bash.
        self.bash = subprocess.Popen(
            ["setsid", "--ctty", "bash", "--noprofile", "--norc", "-i"],
            cwd=self.repo, env=env, stdin=slave, stdout=slave, stderr=slave,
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
        elif writable:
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

    def terminate_prompt(self) -> None:
        for process in Path("/proc").glob("[0-9]*"):
            try:
                command = (process / "cmdline").read_bytes().split(b"\0")
                if b"scripts/with-values.py" in command and (process / "cwd").resolve() == self.repo.resolve():
                    os.kill(int(process.name), signal.SIGTERM)
                    return
            except OSError:
                continue
        raise RuntimeError("the prompt is not running")

    def close(self) -> None:
        self.bash.kill()
        self.bash.wait(LIMIT)
        os.close(self.master)


def attempt(session: Session, command: str, steps: list) -> list[str]:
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
        elif step == "SIGTERM":
            session.terminate_prompt()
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


def case(name: str, steps: list, says: str, runs: list[str] | None = None, command: str = "task apply STACK=tunnel") -> tuple[str, list[str], str]:
    with tempfile.TemporaryDirectory() as temporary:
        session = Session(Path(temporary))
        try:
            wrong = attempt(session, command, steps)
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


def refuses(name: str, args: list[str], says: str) -> tuple[str, list[str], str]:
    """A call that must stop before the prompt, here without a terminal."""
    done = subprocess.run(
        [sys.executable, "-I", str(REPO / "scripts" / "with-values.py"), *args],
        input=lines(GOOD) + "\n\n", capture_output=True, text=True, timeout=LIMIT,
    )
    ok = done.returncode == 2 and says in done.stderr and MARK not in done.stdout + done.stderr
    return name, [] if ok else [f"exit {done.returncode}"], done.stdout + done.stderr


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
    (case, "success: a last line without a line end", [PASTE, 0.2, ENTER + ENTER], "5 values read", APPLY),
    (case, "success: a last line with its line end", [PASTE + ENTER, 0.2, ENTER], "5 values read", APPLY),
    (case, "success: one Enter too many", [PASTE + ENTER, 0.2, ENTER, 0.2, ENTER], "5 values read", APPLY),
    (case, "success: Windows line ends", [PASTE.replace(ENTER, "\r\n"), 0.2, ENTER + ENTER], "5 values read", APPLY),
    (case, "success: a paste that comes in two pieces", [CUT, 0.3, PASTE[-12:], ENTER + ENTER], "5 values read", APPLY),
    # Refused, with a last line without a line end.
    (case, "refused line", [BAD_LINE, 0.2, ENTER + ENTER], "refused: line 3 does not"),
    (case, "too many lines", [TOO_MANY, 0.2, ENTER + ENTER], "refused: too many lines, 6 instead of 5"),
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
    (case, "a prompt that is killed", [CUT, 0.3, "SIGTERM", LEFT], "exit status 143"),
    (case, "a prompt that is killed while it cleans up", [PASTE + ENTER + ENTER, 0.4, "SIGTERM", LEFT], "exit status 143"),
    # The other tasks.
    (case, "task plan takes no lock", [PASTE + ENTER + ENTER], "5 values read", ["plan", "-lock=false"], "task plan STACK=tunnel"),
    (case, "task tf passes its command on", [PASTE + ENTER + ENTER], "5 values read",
     ["state", "show", 'a["b c"]'], "task tf STACK=tunnel -- state show 'a[\"b c\"]'"),
    # Without a prompt.
    (refuses, "a stack that does not exist", ["../tunnel", "plan"], "no such stack"),
    (refuses, "no Terraform command", ["tunnel"], "usage"),
    (refuses, "values that do not come from a terminal", ["tunnel", "plan"], "this is not one"),
]


def main() -> None:
    with ThreadPoolExecutor(8) as pool:
        results = list(pool.map(lambda one: one[0](*one[1:]), CASES))
    failed = 0
    for name, wrong, screen in results:
        print(f"{'FAIL' if wrong else 'ok  '} {name}")
        if wrong:
            failed += 1
            print("".join(f"  | {line}\n" for line in [*wrong, "the screen:", *screen.splitlines()]), end="")
    if failed:
        sys.exit(f"{failed} prompt test(s) failed")
    print("all prompt tests passed")


main()
