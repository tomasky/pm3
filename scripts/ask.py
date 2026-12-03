#!/usr/bin/env python3
"""Ask the daemon one request on a raw socket and time the answer.

The client is one of the two things that can be wrong about a slow `stop`, and it
is the newer one. This removes it: the same request, the same token, the same
port, no `call`, no retry, no budget.

Usage: ask.py <port> <token> <cmd> [arg...]
"""
import json
import socket
import sys
import time


def main() -> int:
    port, token = int(sys.argv[1]), sys.argv[2]
    cmd, args = sys.argv[3], sys.argv[4:]
    s = socket.create_connection(("127.0.0.1", port), timeout=120)
    started = time.time()
    s.sendall(
        (
            json.dumps(
                {"cmd": cmd, "args": args, "opts": {}, "flags": {}, "token": token}
            )
            + "\n"
        ).encode()
    )
    buf = b""
    while b"\n" not in buf:
        chunk = s.recv(65536)
        if not chunk:
            break
        buf += chunk
    elapsed = (time.time() - started) * 1000.0
    print(f"answer in {elapsed:.0f}ms: {buf.decode(errors='replace')[:120]}")
    s.close()
    return 0


if __name__ == "__main__":
    sys.exit(main())
