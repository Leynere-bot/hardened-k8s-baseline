#!/usr/bin/env python3
"""Runs Terraform on a stack, with values pasted in a prompt that shows nothing.

  with-values.py <stack> <terraform command...>

The values go to the environment of Terragrunt, and nowhere else. The hard part
is the terminal. In its usual mode it keeps a last line without a line end, and
gives it to whatever reads next: the shell, or Terraform's question. So the
prompt reads byte by byte, Ctrl+C included, and on every way out it throws away
what is still coming, until nothing has come for a second, before it gives the
terminal back.
"""
import os
import re
import select
import signal
import sys
import termios
from pathlib import Path

STATE = ["AWS_ENDPOINT_URL_S3", "AWS_ACCESS_KEY_ID", "AWS_SECRET_ACCESS_KEY"]
VALUES = {
    "tunnel": ["CLOUDFLARE_API_TOKEN", *STATE, "TF_VAR_account_id"],
    "cloudflare": ["CLOUDFLARE_API_TOKEN", *STATE, "TF_VAR_zone_id", "TF_VAR_tunnel_id", "TF_VAR_access_email"],
}
# Left out of the environment: only what was pasted counts, and TF_LOG would
# print more than it should.
DROPPED = ("AWS_", "CLOUDFLARE_", "CF_", "TF_", "TG_", "TERRAGRUNT_")

STOP_KEYS = b"\x03\x04\x1a\x1c"  # Ctrl+C, Ctrl+D, Ctrl+Z, Ctrl+\
LIMIT = 16384  # bytes
QUIET = 1.0  # seconds without a byte before the paste counts as over


SIGNALS = (signal.SIGINT, signal.SIGTERM, signal.SIGHUP)
signals: list[int] = []  # those that came during the prompt


class Stop(Exception):
    """Why nothing was run. It never holds a piece of the paste."""

    def __init__(self, why: str, code: int = 1):
        super().__init__(why)
        self.code = code


def say(text: str) -> None:
    print(text, file=sys.stderr, flush=True)


def on_signal(number: int, _frame: object) -> None:
    signals.append(number)  # only noted: an exception here could cut the clean-up


def collect(fd: int) -> tuple[bytes, bytes]:
    """The paste up to an empty line, and what came after it."""
    paste = b""
    while True:
        while not select.select([fd], [], [], 0.2)[0]:
            if signals:
                raise Stop("stopped", 128 + signals[0])
        chunk = os.read(fd, 4096)
        if not chunk:
            raise Stop("the terminal was closed")
        if any(key in chunk for key in STOP_KEYS):
            raise Stop("stopped", 130)
        paste += chunk
        if len(paste) > LIMIT:
            raise Stop("refused: too much text")
        text = paste.replace(b"\r\n", b"\n").replace(b"\r", b"\n")
        end = re.search(rb"\S[^\n]*\n[ \t]*\n", text)
        if end:
            return text[: end.end()], text[end.end() :]


def drain(fd: int) -> bytes:
    """Reads until nothing has come for a while."""
    rest = b""
    try:
        while select.select([fd], [], [], QUIET)[0]:
            chunk = os.read(fd, 4096)
            if not chunk:
                break
            rest = (rest + chunk)[-LIMIT:]
    except OSError:
        pass  # the terminal is gone
    return rest


def ask(fd: int, stack: str, names: list[str]) -> tuple[bytes, bytes]:
    """The paste, and what came after its end."""
    usual = termios.tcgetattr(fd)
    silent = termios.tcgetattr(fd)
    silent[0] &= ~(termios.ICRNL | termios.INLCR | termios.IGNCR | termios.IXON)
    silent[3] &= ~(termios.ECHO | termios.ECHONL | termios.ICANON | termios.ISIG | termios.IEXTEN)
    silent[6][termios.VMIN] = 1
    silent[6][termios.VTIME] = 0
    try:
        termios.tcsetattr(fd, termios.TCSAFLUSH, silent)
        say(f"The {stack} stack needs these values, as NAME=value lines, in any order:")
        for name in names:
            say(f"  {name}")
        say("Paste them, then press Enter twice. Nothing is shown. Ctrl+C stops.")
        paste, rest = collect(fd)
    finally:
        late = drain(fd)
        try:
            termios.tcsetattr(fd, termios.TCSAFLUSH, usual)
        except termios.error:
            pass  # the terminal is gone
    return paste, rest + late


def parse(paste: bytes, names: list[str]) -> dict[str, str]:
    lines = [(n, line) for n, line in enumerate(paste.decode("latin-1").split("\n"), 1) if line.strip()]
    if len(lines) > len(names):
        raise Stop(f"refused: too many lines, {len(lines)} instead of {len(names)}")
    values: dict[str, str] = {}
    for n, line in lines:
        name, _, value = line.partition("=")
        if name not in names:
            raise Stop(f"refused: line {n} does not start with one of the names and =")
        if name in values:
            raise Stop(f"refused: line {n} gives {name} a second time")
        if not re.fullmatch(r"[!-~]+", value) or value[0] in "\"'":
            raise Stop(f"refused: the value on line {n} is empty, quoted, or holds a space or a special character")
        values[name] = value
    missing = [name for name in names if name not in values]
    if missing:
        raise Stop(f"refused: missing {', '.join(missing)}")
    return values


def main(args: list[str]) -> None:
    if len(args) < 2:
        raise Stop("usage: with-values.py <stack> <terraform command...>", 2)
    stack, *command = args
    if stack not in VALUES:
        raise Stop(f"no such stack: choose one of {', '.join(VALUES)}", 2)
    fd = sys.stdin.fileno()
    if not os.isatty(fd):
        raise Stop("the values are pasted in a terminal, and this is not one", 2)
    for one in SIGNALS:
        signal.signal(one, on_signal)
    paste, rest = ask(fd, stack, VALUES[stack])
    for one in SIGNALS:
        signal.signal(one, signal.SIG_DFL)  # the terminal is back: nothing left to clean up
    if signals:
        raise Stop("stopped", 128 + signals[0])
    if rest.strip():
        raise Stop("refused: there is text after an empty line")

    values = parse(paste, VALUES[stack])
    say(f"{len(values)} values read.")

    env = {name: value for name, value in os.environ.items() if not name.startswith(DROPPED)}
    folder = Path(__file__).resolve().parent.parent / "terraform" / stack
    signal.signal(signal.SIGPIPE, signal.SIG_DFL)  # Python ignores it, and the next program would too
    try:
        os.execvpe("terragrunt", ["terragrunt", "run", "--working-dir", str(folder), "--", *command], env | values)
    except OSError as error:
        raise Stop(f"cannot run terragrunt: {error.strerror}") from None


if __name__ == "__main__":
    try:
        main(sys.argv[1:])
    except Stop as stop:
        say(f"{stop}. Nothing was run.")
        sys.exit(stop.code)
