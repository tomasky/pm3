#!/usr/bin/env bash
#
# End-to-end check that a burst of connections cannot take the daemon down.
#
# The daemon accepts on `127.0.0.1`, so any local process can open sockets to
# it. Each one costs a descriptor and up to `max_request_bytes` of buffer, and
# the daemon supervises every app on the machine: letting a client that never
# sends anything cost it the OOM killer takes all of them down at once.
#
# The cap has to be enforced where the connection is accepted, not where its
# handler starts: a burst arrives faster than the runtime schedules tasks, so a
# counter that only moved inside the handler let 200 connections through a cap
# of 128. This test counts refusals and holds for exactly that reason — a
# timeout is a connection held open, not one that was turned away.
#
# Usage: scripts/test-connection-flood.sh [path-to-pm3]

set -euo pipefail

cd "$(dirname "$0")/.."

PM3=${1:-_build/native/release/build/cmd/pm3/pm3.exe}
FLOOD=${PM3_TEST_FLOOD:-200}

if [ ! -x "$PM3" ]; then
  echo "not executable: $PM3" >&2
  echo "build it first: moon build --target native --release" >&2
  exit 1
fi

work=$(mktemp -d)
export PM3_HOME="$work/home"
app="$work/app-$$.sh"
printf '#!/bin/sh\nwhile :; do sleep 1; done\n' >"$app"
chmod +x "$app"
trap 'pkill -f "God Daemon ($PM3_HOME)" 2>/dev/null || true; rm -rf "$work"' EXIT

fail() {
  echo "FAIL: $*" >&2
  "$PM3" list >&2 || true
  exit 1
}

echo "flooding $PM3_HOME with $FLOOD idle connections"

"$PM3" start "$app" --name s1 >/dev/null 2>&1 || fail "could not start s1"
sleep 2

port=$(cat "$PM3_HOME/daemon.port")
counts=$(python3 - "$port" "$FLOOD" <<'PY'
import select, socket, sys

port, total = int(sys.argv[1]), int(sys.argv[2])
conns, refused, held = [], 0, 0
for _ in range(total):
    try:
        conns.append(socket.create_connection(("127.0.0.1", port), timeout=2))
    except OSError:
        # Not a refusal: the connection never got made at all.
        continue

# One `select` for the whole burst, not a `recv` timeout per connection: the
# 128 connections the daemon holds open never become readable, and reading them
# one at a time made this test 260 s of pure waiting. What matters is which of
# them the daemon answered, and that is known as soon as the readable set is.
eligible = list(conns)
while eligible:
    ready, _, _ = select.select(eligible, [], [], 0.5)
    if not ready:
        break
    for s in ready:
        eligible.remove(s)
        try:
            data = s.recv(4096)
        except OSError:
            data = b""
        if b"refused" in data:
            refused += 1
        else:
            held += 1

held += len(eligible)  # never answered: the cap let them in and is waiting
for s in conns:
    s.close()
print(refused, held)
PY
)
refused=${counts% *}
held=${counts#* }

# A flood past the cap must show up as refusals, and the connections under the
# cap must be served rather than all bounced.
[ "$refused" -gt 0 ] ||
  fail "none of the $FLOOD connections were refused; the cap is not enforced at accept time"
[ "$held" -gt 0 ] ||
  fail "every connection was refused; the cap is refusing at zero"
max_held=$((128 + 8))
[ "$held" -le "$max_held" ] ||
  fail "$held connections were held at once, above the cap of 128"

# Closing the flood must give the slots back: the daemon has to answer again.
for _ in $(seq 50); do
  "$PM3" list >/dev/null 2>&1 && break
  sleep 0.1
done
"$PM3" list >/dev/null 2>&1 || fail "the daemon does not answer after the flood"

status=$("$PM3" list 2>/dev/null | grep ' s1 ' | grep -oE 'online|stopped|stopping|errored' | head -1)
[ "$status" = "online" ] || fail "s1 is '$status' after the flood, expected online"

"$PM3" doctor >/dev/null 2>&1 || fail "doctor reports a problem after the flood"
[ ! -e "$PM3_HOME/.pm3-doctor-probe" ] || fail "doctor left its probe file behind"

"$PM3" kill >/dev/null 2>&1 || true
sleep 1
[ "$(pgrep -f -c "God Daemon ($PM3_HOME)" || true)" -eq 0 ] || fail "pm3 kill left a daemon behind"

echo "OK: $FLOOD connections held $held and refused $refused, and the daemon kept supervising s1"
