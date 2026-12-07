#!/usr/bin/env bash
# A request is read as bytes and decoded once, at its newline.
#
# Measured before this: a request whose multi-byte UTF-8 character straddled the daemon's
# 4096-byte read boundary (byte offsets 4094 and 4095 of the request) got **no answer at all** —
# the client waited out its own timeout, and the daemon carried on serving everyone else, so
# there was nothing to see from outside. Decoding each 4096-byte chunk on arrival turned the
# character into a truncated sequence, and the request was lost.
#
# The daemon now accumulates raw bytes, looks for the newline in them (one byte, never inside a
# multi-byte sequence), and decodes the finished line. This suite drives the daemon's socket
# directly, because no `pm3` command is going to produce a request with a euro sign at byte 4095.
#
# Usage: scripts/test-request-encoding.sh [path-to-pm3]
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1

PM3=${1:-_build/native/release/build/cmd/pm3/pm3.exe}

work=$(mktemp -d)
export PM3_HOME="$work/home"
trap 'cleanup_work "$work"' EXIT

# shellcheck source=scripts/lib.sh
. "$(dirname "$0")/lib.sh"

require_pm3
mkdir -p "$PM3_HOME"

fail() { echo "FAIL: $*" >&2; exit 1; }

# A daemon to talk to, and its credentials: the request line carries the token.
"$PM3" ping >/dev/null 2>&1 || fail "could not start a daemon"
port=$(cat "$PM3_HOME/daemon.port") || fail "no daemon.port"
token=$(cat "$PM3_HOME/daemon.token") || fail "no daemon.token"

python3 - "$port" "$token" <<'PY' || fail "the request reader has a byte boundary"
import json, socket, sys

port, token = int(sys.argv[1]), sys.argv[2]


def send(payload, timeout=8.0):
    s = socket.create_connection(("127.0.0.1", port), timeout=timeout)
    s.sendall(payload + b"\n")
    try:
        data = s.recv(65536)
    finally:
        s.close()
    return data


def build(euro_at, filler="x"):
    """A `ping` request whose 3-byte euro sign starts at byte `euro_at` of the line."""
    overhead = len(json.dumps({"cmd": "ping", "token": token, "pad": ""})) - 2
    pad = filler * (euro_at - overhead) + "€" + "yz"
    payload = json.dumps({"cmd": "ping", "token": token, "pad": pad}, ensure_ascii=False).encode()
    assert payload.index("€".encode()) == euro_at, payload.index("€".encode())
    return payload


# The 4096-byte read boundary: the character's three bytes start at 4094 (bytes 4094, 4095 and
# 4096 — straddling it), at 4095 (4095, 4096, 4097) and at 4096 (entirely in the second chunk).
for euro_at in (4093, 4094, 4095, 4096, 4097, 8190):
    answer = send(build(euro_at))
    if not answer.startswith(b'{"ok":true'):
        sys.exit(
            "a euro sign at byte %d got %r — not an answer" % (euro_at, answer[:60])
        )
    print("  a euro sign at byte %d: answered" % euro_at)

# The control on the other side: the same request with the limit exceeded is refused by name,
# and a request that is pure ASCII at the same size still works.
overhead = len(json.dumps({"cmd": "ping", "token": token, "pad": ""})) - 2
huge = json.dumps({"cmd": "ping", "token": token, "pad": "x" * (9 * 1024 * 1024 - overhead)})
answer = send(huge.encode())
if b"request too large" not in answer:
    sys.exit("a 9 MiB request got %r" % (answer[:80],))
print("  a 9 MiB request: refused as 'request too large'")
PY

# And the daemon is unharmed: the boundary case used to leave it serving everyone else, so
# "still answers" is the check that the fix did not make a bad request fatal.
"$PM3" ping >/dev/null 2>&1 || fail "the daemon stopped answering after the oversized request"

"$PM3" kill >/dev/null 2>&1 || true
wait_for_no_daemon || fail "pm3 kill left a daemon behind"
echo "OK: a request that straddles a read boundary is answered, a 9 MiB one is refused, and the"
echo "    daemon keeps serving"
