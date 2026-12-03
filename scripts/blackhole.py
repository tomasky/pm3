#!/usr/bin/env python3
"""A socket that accepts and never answers.

`pm3` talks to whatever `daemon.port` names, so this is the smallest possible
"daemon that is up but will not answer": no SIGSTOP, no frozen process, nothing
that could be blamed on the kernel. If a client cannot bound this, it cannot bound
a wedged daemon either.

Usage: blackhole.py <port-file> <seconds>
Writes the port it bound into <port-file> and prints it, so the caller can point a
client at it the way a real daemon would.
"""
import os
import socket
import sys
import time


def main() -> int:
    path, seconds = sys.argv[1], float(sys.argv[2])
    server = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    server.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    server.bind(("127.0.0.1", 0))
    server.listen(64)
    port = server.getsockname()[1]
    # Written whole and then renamed, like every other file pm3 publishes: a client
    # that read this file in the window between `open` and `write` would see an
    # empty port file, which is the bug this repository already spent a commit on.
    temp = path + ".tmp"
    with open(temp, "w") as f:
        f.write(str(port))
    os.replace(temp, path)
    print(f"blackhole on {port}", flush=True)

    held = []
    deadline = time.time() + seconds
    server.settimeout(0.2)
    while time.time() < deadline:
        try:
            conn, _ = server.accept()
            # Accepted, read nothing, answer nothing, never close: the client can
            # finish its write and then wait for an answer that will not come.
            held.append(conn)
        except socket.timeout:
            pass
    for c in held:
        c.close()
    server.close()
    return 0


if __name__ == "__main__":
    sys.exit(main())
