#!/usr/bin/env python3
"""Hold connection slots with a drip and read what the daemon does about it.

A drip is one byte every few seconds and never a newline: the case that decides
whether the request-line deadline is a deadline or an idle timeout a byte can
reset.

The reading is the measurement. An earlier version of this probe only wrote and
counted a write error as "cut", which reported the wrong number twice over: a
daemon that closes a socket does not make the *next* write fail — TCP accepts it
until the reset gets back — so 100 sockets cut at 5.0s were reported as held until
12s, and the conclusion drawn from that was "the deadline fires late" when it fires
on time and says so:

    conn 0: daemon said at 5.0s: b'{"ok":false,"msg":"refused: no request within 5000ms; ...'

So each connection here reads as well as writes, and the summary line reports the
longest lifetime and how many were told why.

Usage: drip_timing.py <port> <connections> <seconds>
Exit: 0 when every connection ended within the deadline plus slack, 1 otherwise.
"""
import socket
import sys
import threading
import time

# The daemon's own request-line deadline is 5000ms. Slack covers the client's
# scheduling and the 4s drip interval; a socket still alive at 7s was not cut by
# the deadline.
DEADLINE_MS = 5000
SLACK_MS = 2000


def main() -> int:
    port, count, seconds = int(sys.argv[1]), int(sys.argv[2]), float(sys.argv[3])
    stop = threading.Event()
    lock = threading.Lock()
    lifetimes = []
    named = [0]

    def one(index: int) -> None:
        born = time.time()
        try:
            s = socket.create_connection(("127.0.0.1", port), timeout=2)
        except OSError as e:
            print(f"conn {index}: connect failed: {e}", flush=True)
            return
        s.settimeout(1.0)
        try:
            while not stop.is_set():
                try:
                    s.sendall(b"x")
                except OSError as e:
                    # The write failed: report it, but do not call it the cut time —
                    # see the docstring. The read below is what dates the close.
                    print(f"conn {index}: write failed: {e}", flush=True)
                    return
                try:
                    data = s.recv(4096)
                except socket.timeout:
                    stop.wait(4.0)
                    continue
                except OSError as e:
                    print(f"conn {index}: read failed: {e}", flush=True)
                    return
                lived = (time.time() - born) * 1000.0
                with lock:
                    lifetimes.append(lived)
                    if b"no request within" in data:
                        named[0] += 1
                what = "closed" if not data else repr(data[:80])
                print(f"conn {index}: ended at {lived:.0f}ms: {what}", flush=True)
                return
        finally:
            s.close()

    for i in range(count):
        threading.Thread(target=one, args=(i,), daemon=True).start()
        time.sleep(0.005)

    time.sleep(seconds)
    stop.set()
    time.sleep(0.3)

    with lock:
        worst = max(lifetimes) if lifetimes else 0.0
        ended = len(lifetimes)
        why = named[0]
    print(
        f"summary: opened={count} ended={ended} named={why} worst_lifetime={worst:.0f}ms",
        flush=True,
    )
    return 0 if worst <= DEADLINE_MS + SLACK_MS else 1


if __name__ == "__main__":
    sys.exit(main())
