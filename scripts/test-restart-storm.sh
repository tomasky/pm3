#!/usr/bin/env bash
#
# End-to-end check on a restart storm: 250 restarts across ten apps, and what is left
# afterwards.
#
# The question this suite answers was a guess that needed evidence: `supervise` records
# a pid (`mark_started`), then reads `/proc/<pid>/stat` to record the start time, and
# only then stores `managed.proc` — and `read_proc_stat` is an `async fn`, so that gap
# contains an await point. A `restart` arriving inside it would find `managed.proc` empty
# and `app.pid_start` still 0, signal nothing, write `app.pid = 0` anyway, and then spawn
# a second supervisor next to the first. Two processes, one record.
#
# Measured over four trials of 250 restarts each: it does not happen. Each app is one
# process throughout, and `pm3 kill` leaves nothing running. The stop path's recorded-pid
# fallback is what covers the gap — and this suite holds it, because the day it stops
# covering it the symptom is a duplicate that no single restart reproduces.
#
# Four instruments had to be repaired before this suite could measure anything, all of
# them reading a plausible number that was not the thing claimed:
#
#   `pgrep -f "God Daemon (…)"`     the parens are a regex group; matched nothing. Used
#                                   `daemon_count` from `lib.sh` instead.
#   `pgrep -c`                      prints `0` and exits 1 when nothing matches, so
#                                   `$(pgrep -c … || echo 0)` was two lines of "0".
#   `pgrep -f "$app"`               an app that `exec`s (`exec sleep 300`) drops its own
#                                   path from the cmdline, so the count was 0 while ten
#                                   apps were running. The scripts here keep their path.
#   `kill -0 "$pid"`                succeeds on a zombie. This container's pid 1 is
#                                   `express-agent serve`, which does not reap, so a
#                                   daemon that had exited cleanly measured as alive for
#                                   60s. Zombies are excluded and read from `/proc`.
#
# Usage: scripts/test-restart-storm.sh [path-to-pm3]

set -uo pipefail

cd "$(dirname "$0")/.." || exit 1

PM3=${1:-_build/native/release/build/cmd/pm3/pm3.exe}

work=$(mktemp -d)
export PM3_HOME="$work/home"
trap 'pkill -9 -f "God Daemon ($PM3_HOME)" 2>/dev/null || true; pkill -9 -f "$work/a" 2>/dev/null || true; rm -rf "$work"' EXIT

# shellcheck source=scripts/lib.sh
. "$(dirname "$0")/lib.sh"

apps=10
rounds=25
fail() {
  echo "FAIL: $*" >&2
  echo "--- pm3.log tail ---" >&2
  tail -8 "$PM3_HOME/pm3.log" >&2 || true
  exit 1
}

# Alive / exited are answered from `/proc`, not from signals: a zombie answers `kill -0`.
proc_state() { awk '/^State/{print $2}' "/proc/$1/status" 2>/dev/null; }

require_pm3
mkdir -p "$PM3_HOME"

# One script per app, and no `exec`: each copy's cmdline carries its own path, so
# `app_count` counts copies instead of counting every `sleep` on the machine.
for i in $(seq 1 "$apps"); do
  printf '#!/bin/sh\nsleep 300\n' >"$work/a$i.sh"
  chmod +x "$work/a$i.sh"
  "$PM3" start "$work/a$i.sh" --name "a$i" >/dev/null 2>&1 || fail "could not start a$i"
done
sleep 2
dpid=$(cat "$PM3_HOME/daemon.pid" 2>/dev/null)
port=$(cat "$PM3_HOME/daemon.port" 2>/dev/null)
if [ -z "$dpid" ] || [ -z "$port" ]; then
  fail "no daemon.pid/daemon.port after starting $apps apps"
fi

echo "restart storm: $apps apps in $PM3_HOME (daemon $dpid, port $port)"
echo "  started: $apps records, $(app_count "$work/a") copies"

# A restart that lands while the app is still launching is the case the window is in,
# so the first round is fired at the moment `start` returns, not after the table says
# `online`. No assertion here: a restart that arrives before the app exists is a
# legitimate miss, and the ones that land are what the rounds after this one measure.
for i in $(seq 1 "$apps"); do
  timeout 30 "$PM3" restart "a$i" >/dev/null 2>&1 &
done
wait

for _ in $(seq 1 "$rounds"); do
  for i in $(seq 1 "$apps"); do
    timeout 30 "$PM3" restart "a$i" >/dev/null 2>&1 &
  done
  wait
done
sleep 1

# The storm left one process per app — the whole point. A duplicate here is the bug
# this suite exists for.
for i in $(seq 1 "$apps"); do
  c=$(app_count "$work/a$i.sh")
  [ "${c:-0}" = "1" ] ||
    fail "a$i has ${c:-0} copies after $((rounds * apps)) restarts, expected 1: a restart spawned a second supervisor"
done
echo "  after $((rounds * apps)) restarts: $(app_count "$work/a") copies for $apps apps"

# The table is read from the JSON, never from the printed one: names are cut at 38
# characters there, and a count of rows is a fact about the record list.
"$PM3" list --json >"$work/table.json" 2>/dev/null || fail "pm3 list --json failed after the storm"
records=$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1]))))' "$work/table.json")
online=$(python3 -c '
import json, sys
print(sum(1 for a in json.load(open(sys.argv[1])) if a["status"] == "online"))
' "$work/table.json")
echo "  table: $records records, $online online"
[ "$records" = "$apps" ] || fail "the storm left $records records for $apps apps"
[ "$online" = "$apps" ] || fail "$online of $apps apps online after the storm"

# pm3 reaps its own children. Anything under the daemon that is a zombie is a child it
# never waited for — which in a container would be a process table leak, not an
# environmental zombie.
z=$(zombie_count "$dpid")
[ "${z:-0}" = "0" ] || fail "the daemon has $z unreaped zombie children: a child it never waited for"

# And the shutdown converges: everything the storm started is gone, the port is closed,
# and the daemon exited — read from `/proc`, because a zombie daemon is not a live one.
"$PM3" kill >/dev/null 2>&1 || true
deadline=$((SECONDS + 20))
while [ "$SECONDS" -lt "$deadline" ]; do
  [ "$(app_count "$work/a")" = "0" ] && break
  sleep 0.2
done
left=$(app_count "$work/a")
echo "  after kill: $left app copies, $(daemon_count) daemons, port listeners=$( (ss -ltn 2>/dev/null || netstat -ltn 2>/dev/null) | grep -c ":$port " || true)"
[ "${left:-0}" = "0" ] ||
  fail "$left app copies survived pm3 kill after $((rounds * apps)) restarts"
[ "$(daemon_count)" = "0" ] ||
  fail "$(daemon_count) daemons survived pm3 kill — the storm spawned a second one"

state=$(proc_state "$dpid")
[ -z "$state" ] || [ "$state" = "Z" ] ||
  fail "daemon $dpid is '$state' after pm3 kill: it finished its work and did not exit"
echo "  daemon $dpid: ${state:-gone}"

for p in $(pgrep -f -- "$work/a" || true); do kill -9 "$p" 2>/dev/null; done
echo "OK: $((rounds * apps)) restarts leave one copy per app, no second daemon, and a kill that converges"
