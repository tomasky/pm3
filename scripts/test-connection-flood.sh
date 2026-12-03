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

work=$(mktemp -d)
export PM3_HOME="$work/home"
app="$work/app-$$.sh"
trap 'pkill -f "God Daemon ($PM3_HOME)" 2>/dev/null || true; rm -rf "$work"' EXIT

# shellcheck source=scripts/lib.sh
. "$(dirname "$0")/lib.sh"

require_pm3
write_sleep_app "$app"

fail() {
  echo "FAIL: $*" >&2
  "$PM3" list >&2 || true
  exit 1
}

echo "flooding $PM3_HOME with $FLOOD idle connections"

"$PM3" start "$app" --name s1 >/dev/null 2>&1 || fail "could not start s1"
wait_for_status s1 online || fail "s1 did not come online"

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
# `wait_for_no_daemon`, not `sleep 1`: shutdown after 128 held connections is not
# one sleep's worth of work, and a fixed sleep is a guess that fails under load —
# measured at 1.8s in a full run against 0.4s alone, so the old line reported a
# leftover whenever the machine was busy. The wait states its budget (10s) and its
# condition, so a real hang still fails and does not look like a slow machine.
wait_for_no_daemon || fail "pm3 kill left a daemon behind"
# `daemon_count` (lib.sh) escapes the parentheses, so this can actually fail.
# The unescaped form used to sit here: `pgrep -f "God Daemon (…)"` reads the
# parens as a regex group and matches nothing, so the assertion was true whether
# or not a daemon survived — a check that cannot fail is not a check.
[ "$(daemon_count)" -eq 0 ] || fail "pm3 kill left a daemon behind"

echo "OK: $FLOOD connections held $held and refused $refused, and the daemon kept supervising s1"
