#!/usr/bin/python3 -I
"""Stands for cloudflared in the tests. cloudflared.sh makes a copy for each version."""

import os
import signal
import socket
import sys
import time

print("stand-in VERSION", flush=True)
if "--version" in sys.argv:
    sys.exit()


def stop(*_):
    # Long enough for the test to cut a session before the restart ends.
    time.sleep(3)
    sys.exit()


signal.signal(signal.SIGTERM, stop)
with open(sys.argv[sys.argv.index("--token-file") + 1], encoding="ascii") as file:
    if not file.read().strip():
        sys.exit("the token is empty")
with socket.socket(socket.AF_UNIX, socket.SOCK_DGRAM) as ready:
    ready.sendto(b"READY=1", os.environ["NOTIFY_SOCKET"])
while True:
    signal.pause()
