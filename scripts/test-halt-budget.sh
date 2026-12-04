#!/usr/bin/env bash
#
# End-to-end check that `kill_timeout` is the number the user wrote.
#
# `stop` sends the graceful signal, waits out `kill_timeout`, then sends `SIGKILL`.
# It was spending that budget twice: the tree wait used all of it, and then the
# supervisor task was handed a *fresh* `kill_timeout` — and while the tree is still
# alive the task cannot have finished, so the second wait could only ever time out.
# Measured, an app that ignores `SIGINT`:
#
#     kill_timeout = 3000   →  pm3 stop took 6203ms
#     kill_timeout = 10000  →  pm3 stop took 20305ms
#
# The daemon's own log said `still alive after 10000ms, sending SIGKILL` twenty
# seconds in, so the doubling was in the daemon and not in the client — and a client
# that had budgeted `kill_timeout` plus slack for it reported a daemon that was
# still inside its grace period as wedged, exit 1, with the app still running.
#
# The measurement is the time to the answer, taken on a raw socket with the token,
# so nothing in the client can be the thing under test. The app is a `sh` loop that
# traps `INT` and `TERM` and does nothing with them: it cannot outlive `SIGKILL`,
# which is the point — the only thing between the request and the answer is the
# grace period.
#
# Usage: scripts/test-halt-budget.sh [path-to-pm3]

set -euo pipefail

cd "$(dirname "$0")/.." || exit 1

PM3=${1:-_build/native/release/build/cmd/pm3/pm3.exe}

work=$(mktemp -d)
export PM3_HOME="$work/home"
app="$work/stubborn-$$.sh"
trap 'pkill -9 -f "God Daemon ($PM3_HOME)" 2>/dev/null || true; pkill -9 -f "$app" 2>/dev/null || true; rm -rf "$work"' EXIT

# shellcheck source=scripts/lib.sh
. "$(dirname "$0")/lib.sh"

require_pm3
mkdir -p "$PM3_HOME"

fail() {
  echo "FAIL: $*" >&2
  echo "--- pm3.log tail ---" >&2
  tail -8 "$PM3_HOME/pm3.log" >&2 || true
  exit 1
}

echo "halt budget in $PM3_HOME"

cat >"$app" <<'EOS'
#!/bin/bash
# Ignores the graceful signals on purpose: SIGKILL is the only thing that ends it,
# so the time `pm3 stop` takes is the grace period and nothing else.
trap "" INT TERM
while :; do sleep 0.1; done
EOS
chmod +x "$app"

# `kill_timeout` is the grace period; the answer also carries the signal, the reap
# and the state save. Two seconds of slack is generous for all three and still far
# below the extra `kill_timeout` a doubling would add.
stop_seconds() {
  local name=$1 kt=$2
  "$PM3" start "$app" --name "$name" --kill-timeout "$kt" >/dev/null 2>&1 ||
    fail "could not start $name with kill_timeout $kt"
  wait_for_status "$name" online || fail "$name did not come online"
  local port token
  port=$(cat "$PM3_HOME/daemon.port")
  token=$(cat "$PM3_HOME/daemon.token")
  python3 scripts/ask.py "$port" "$token" stop "$name" |
    sed -n 's/^answer in \([0-9]*\)ms.*/\1/p'
}

for kt in 1000 3000; do
  ms=$(stop_seconds "s$kt" "$kt")
  [ -n "$ms" ] || fail "kill_timeout=$kt: no answer came back"
  echo "  kill_timeout=${kt}ms → stop answered in ${ms}ms"
  [ "$ms" -ge "$kt" ] ||
    fail "kill_timeout=$kt: stop answered in ${ms}ms, before the grace period it was given"
  # Twice the number is the bug; the bound is the number plus slack, not two of it.
  [ "$ms" -le $((kt + 2000)) ] ||
    fail "kill_timeout=$kt: stop took ${ms}ms, more than the grace period plus slack — the budget is being spent twice"
done

# A zero grace period means no grace: SIGKILL straight away. It must not wait out a
# budget that was never asked for, and it must still stop the app.
#
# Both halves matter because they are two different no-waits. "Sent SIGKILL at once"
# kills the app; "stopped waiting at once" leaves it running with nobody tracking it,
# holding its port, restarted by nobody — an orphan, created by the escalation it
# skipped rather than by a race. Measured: the daemon logs `sending SIGKILL to 2
# remaining pids` at once and both pids are gone, so zero is the first.
pid=$(grep -o '"pid":[0-9]*' "$PM3_HOME/dump.json" | head -1 | cut -d: -f2)
ms=$(stop_seconds s0 0)
[ -n "$ms" ] || fail "kill_timeout=0: no answer came back"
echo "  kill_timeout=0ms → stop answered in ${ms}ms"
[ "$ms" -le 2000 ] || fail "kill_timeout=0: stop took ${ms}ms, so zero still waited"
if ! grep -q "sending SIGKILL" "$PM3_HOME/pm3.log"; then
  fail "kill_timeout=0 sent no SIGKILL: zero skipped the escalation instead of shortening it"
fi
if [ -n "$pid" ] && [ "$pid" != "0" ] && kill -0 "$pid" 2>/dev/null; then
  fail "kill_timeout=0 left pid $pid alive: stop reported success about a running app"
fi

left=$(app_count "$app")
[ "${left:-0}" -eq 0 ] || fail "$left copy/copies of the stubborn app survived the stop"
# And nothing orphaned behind it: a root-only SIGKILL misses the shell's children,
# which are exactly what `pm3 doctor` exists to find.
"$PM3" doctor >/dev/null 2>&1 || fail "doctor reports a problem after kill_timeout=0"
status=$(status_of s0)
[ "$status" = "stopped" ] || fail "s0 is '$status' after a stop that reported success"

"$PM3" kill >/dev/null 2>&1 || true
wait_for_no_daemon || fail "pm3 kill left a daemon behind"

echo "OK: kill_timeout is the grace period paid once, and zero means none"
