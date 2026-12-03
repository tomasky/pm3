#!/usr/bin/env python3
"""Ask the daemon a question with a stale token and with the current one.

The rotated-out token must be refused by the daemon itself, not merely replaced
on disk: a client that kept a copy of it is the case rotation exists for.

Usage: token_probe.py <port> <old-token> <new-token>
Exits 0 when the old one is refused and the new one works.
"""
import json
import socket
import sys


def ask(port: int, token: str, cmd: str):
    s = socket.create_connection(("127.0.0.1", port), timeout=5)
    try:
        s.sendall(
            (
                json.dumps(
                    {"cmd": cmd, "args": [], "opts": {}, "flags": {}, "token": token}
                )
                + "\n"
            ).encode()
        )
        return json.loads(s.recv(65536).decode().strip())
    finally:
        s.close()


def main() -> int:
    port, old, new = int(sys.argv[1]), sys.argv[2], sys.argv[3]
    stale = ask(port, old, "list")
    fresh = ask(port, new, "list")
    print(f"old token accepted={stale['ok']}  new token accepted={fresh['ok']}")
    return 0 if (not stale["ok"] and fresh["ok"]) else 1


if __name__ == "__main__":
    sys.exit(main())
