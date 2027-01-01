#!/usr/bin/env python3
"""The two ends of a connection, for network.sh.

  probe.py listen <port>                     answers `hi` over TCP and UDP, IPv4 and IPv6
  probe.py tcp <address> <port>              exits 0 when it reads `hi`, 1 otherwise
  probe.py udp <address> <port> [<source>]   the same, with one datagram

`listen` prints the source and the text of each datagram.
"""
import contextlib
import selectors
import socket
import sys


def listen(port):
    selector = selectors.DefaultSelector()
    for family, address in ((socket.AF_INET, "0.0.0.0"), (socket.AF_INET6, "::")):
        for kind in (socket.SOCK_STREAM, socket.SOCK_DGRAM):
            server = socket.socket(family, kind)
            server.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
            if family == socket.AF_INET6:
                server.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 1)
            server.bind((address, port))
            if kind == socket.SOCK_STREAM:
                server.listen()
            selector.register(server, selectors.EVENT_READ)
    while True:
        for key, _ in selector.select():
            # The other end may be gone, or out of reach.
            with contextlib.suppress(OSError):
                if key.fileobj.type == socket.SOCK_STREAM:
                    with key.fileobj.accept()[0] as client:
                        client.sendall(b"hi")
                else:
                    text, source = key.fileobj.recvfrom(1024)
                    print(source[0], text.decode(errors="replace"), flush=True)
                    key.fileobj.sendto(b"hi", source)


def tcp(address, port):
    with socket.create_connection((address, port), timeout=2) as client:
        return client.recv(2) == b"hi"


def udp(address, port, source=None):
    family = socket.AF_INET6 if ":" in address else socket.AF_INET
    with socket.socket(family, socket.SOCK_DGRAM) as client:
        client.settimeout(1)
        if source:
            client.bind((source, 0))
        client.sendto(b"hello", (address, port))
        return client.recv(2) == b"hi"


def main():
    command, *arguments = sys.argv[1:]
    if command == "listen":
        listen(int(arguments[0]))
    address, port, *source = arguments
    try:
        answered = {"tcp": tcp, "udp": udp}[command](address, int(port), *source)
    except OSError as error:
        print(error)
        answered = False
    sys.exit(0 if answered else 1)


if __name__ == "__main__":
    main()
