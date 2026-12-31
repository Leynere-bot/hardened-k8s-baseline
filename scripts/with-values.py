#!/usr/bin/env python3
"""Runs Terraform on a stack, with values pasted in a prompt that shows nothing.

  with-values.py <stack> <terraform command...>

The values go to the environment of Terragrunt, and nowhere else. The hard part
is the terminal. In its usual mode it keeps a last line without a line end, and
gives it to whatever reads next: the shell, or Terraform's question. So the
prompt reads byte by byte, Ctrl+C included, and on every way out it throws away
what is still coming, until nothing has come for a second, before it gives the
terminal back.

While it waits, it turns on bracketed paste: the terminal then puts a marker on
each side of a paste. Without it, some terminals show the text in a warning
before they paste several lines. A paste without markers works too. When a paste
has begun, the prompt waits for its end marker, for ten seconds at most, and
runs nothing without it.

check-state.py uses the same prompt.
"""
import os
import re
import select
import signal
import sys
import termios
import time
from pathlib import Path

STATE = ["AWS_ENDPOINT_URL_S3", "AWS_ACCESS_KEY_ID", "AWS_SECRET_ACCESS_KEY"]
HOSTS = ["TF_VAR_ssh_hostname", "TF_VAR_api_hostname"]
VALUES = {
    "tunnel": ["CLOUDFLARE_API_TOKEN", *STATE, "TF_VAR_account_id", *HOSTS],
    "cloudflare": ["CLOUDFLARE_API_TOKEN", *STATE, "TF_VAR_zone_id", "TF_VAR_tunnel_id", "TF_VAR_access_email", *HOSTS],
}
# Left out of the environment: only what was pasted counts, and TF_LOG would
# print more than it should.
DROPPED = ("AWS_", "CLOUDFLARE_", "CF_", "TF_", "TG_", "TERRAGRUNT_")

STOP_KEYS = b"\x03\x04\x1a\x1c"  # Ctrl+C, Ctrl+D, Ctrl+Z, Ctrl+\
LIMIT = 16384  # bytes
QUIET = 1.0  # seconds without a byte before the paste counts as over
PAUSE = 10.0  # seconds to wait for the end marker of a paste that has begun

BRACKETS_ON, BRACKETS_OFF = b"\x1b[?2004h", b"\x1b[?2004l"
BEGIN, END = b"\x1b[200~", b"\x1b[201~"  # the markers of a paste

LABEL = r"[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?"
HOST = re.compile(rf"(?=.{{1,253}}\Z)({LABEL}\.)+(?=[a-z]){LABEL}")


SIGNALS = (signal.SIGINT, signal.SIGTERM, signal.SIGHUP, signal.SIGQUIT)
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


class Paste:
    """What the terminal sent, and whether it is in the middle of a paste."""

    def __init__(self, fd: int):
        self.fd = fd
        self.raw = bytearray()
        self.begun = False  # a begin marker came, and its end marker did not

    def read(self) -> bytes:
        chunk = os.read(self.fd, 4096)
        self.raw += chunk
        # With the end of what came before: a marker can be cut between two reads.
        recent = self.raw[-(len(chunk) + len(BEGIN) - 1) :]
        begin, end = recent.rfind(BEGIN), recent.rfind(END)
        if begin != end:
            self.begun = begin > end
        return chunk

    def split(self) -> tuple[bytes, bytes] | None:
        """The text up to an empty line, and what comes after it, once there is one."""
        text = bytes(self.raw).replace(BEGIN, b"").replace(END, b"")
        text = text.replace(b"\r\n", b"\n").replace(b"\r", b"\n")
        empty = re.search(rb"\S[^\n]*\n[ \t]*\n", text)
        return (text[: empty.end()], text[empty.end() :]) if empty else None

    def collect(self) -> None:
        """Reads up to an empty line."""
        while not self.split():
            while not select.select([self.fd], [], [], 0.2)[0]:
                if signals:
                    raise Stop("stopped", 128 + signals[0])
            chunk = self.read()
            if not chunk:
                raise Stop("the terminal was closed")
            if any(key in chunk for key in STOP_KEYS):
                raise Stop("stopped", 130)
            if len(self.raw) > LIMIT:
                raise Stop("refused: too much text")

    def drain(self) -> None:
        """Reads until the paste is over, then until nothing has come for a while."""
        limit = time.monotonic() + PAUSE
        try:
            while True:
                wait = max(QUIET, limit - time.monotonic()) if self.begun else QUIET
                if not select.select([self.fd], [], [], wait)[0] or not self.read():
                    return
        except OSError:
            pass  # the terminal is gone


def set_brackets(fd: int, sequence: bytes) -> None:
    try:
        os.write(fd, sequence)
    except OSError:
        pass  # the terminal is gone, or can only be read: a paste then has no markers


def ask(fd: int, who: str, names: list[str]) -> Paste:
    usual = termios.tcgetattr(fd)
    silent = termios.tcgetattr(fd)
    silent[0] &= ~(termios.ICRNL | termios.INLCR | termios.IGNCR | termios.IXON)
    silent[3] &= ~(termios.ECHO | termios.ECHONL | termios.ICANON | termios.ISIG | termios.IEXTEN)
    silent[6][termios.VMIN] = 1
    silent[6][termios.VTIME] = 0
    paste = Paste(fd)
    try:
        termios.tcsetattr(fd, termios.TCSAFLUSH, silent)
        set_brackets(fd, BRACKETS_ON)
        say(f"{who} needs these values, as NAME=value lines, in any order:")
        for name in names:
            say(f"  {name}")
        say("Paste them, then press Enter twice. Nothing is shown. Ctrl+C stops.")
        paste.collect()
    finally:
        paste.drain()
        set_brackets(fd, BRACKETS_OFF)
        try:
            termios.tcsetattr(fd, termios.TCSAFLUSH, usual)
        except termios.error:
            pass  # the terminal is gone
    return paste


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
    hosts = [name for name in HOSTS if name in names]
    for name in hosts:
        if not HOST.fullmatch(values[name]):
            raise Stop(f"refused: {name} is not a host name in small letters")
        if f".{values[name]}".endswith(".example.com"):
            raise Stop(f"refused: {name} is an example, not a real host name")
    if len({values[name] for name in hosts}) < len(hosts):
        raise Stop(f"refused: {' and '.join(hosts)} are the same")
    return values


def pasted(who: str, names: list[str]) -> dict[str, str]:
    """Asks for the values in the prompt, and gives the terminal back before it returns."""
    fd = sys.stdin.fileno()
    if not os.isatty(fd):
        raise Stop("the values are pasted in a terminal, and this is not one", 2)
    for one in SIGNALS:
        signal.signal(one, on_signal)
    paste = ask(fd, who, names)
    for one in SIGNALS:
        signal.signal(one, signal.SIG_DFL)  # the terminal is back: nothing left to clean up
    if signals:
        raise Stop("stopped", 128 + signals[0])
    if paste.begun:
        raise Stop("refused: the end of the paste never came")
    text, rest = paste.split() or (b"", b"")
    if rest.strip():
        raise Stop("refused: there is text after an empty line")

    values = parse(text, names)
    say(f"{len(values)} values read.")
    return values


def main(args: list[str]) -> None:
    if len(args) < 2:
        raise Stop("usage: with-values.py <stack> <terraform command...>", 2)
    stack, *command = args
    if stack not in VALUES:
        raise Stop(f"no such stack: choose one of {', '.join(VALUES)}", 2)
    values = pasted(f"The {stack} stack", VALUES[stack])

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
