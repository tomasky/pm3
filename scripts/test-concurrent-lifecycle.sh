#!/usr/bin/env bash
#
# End-to-end check on two clients restarting the same app at the same time.
#
# Not an exotic case: two operators, or a deploy script and a person. Measured before this,
# three apps, two concurrent `restart all` — the table ended
#
#     a1 status= online pid= 930785 desired= online restarts= 2 exit= 0
#     a2 status= online pid= 930787 desired= online restarts= 2 exit= 0
#     a3 status= online pid= 930789 desired= online restarts= 2 exit= 0
#
# with **no process running at all**, and the log said why: `App [a1:0] online` twice. Both
# clients stopped, both started, the second `start_managed` replaced the first supervisor's
# task, and both children were gone while the record still said online. 3 of 3 trials.
#
# PM2 7.1.3 measured the same way keeps it: 5 records, 5 online, **5/5 with a live pid**.
#
# So each app has a lifecycle lock, and a second command on the same app waits rather than
# being refused — a consistent table is PM2's answer, and a refusal would break a script
# that works there. The lock is taken in `pm_id` order by both clients, which is what keeps
# two `all` batches from deadlocking on each other.
#
# Both halves are measured, because each is the other's false pass:
#
#   the table must say online    — that is the symptom
#   and name a live pid          — a table of stopped records would "pass" a status check
#                                  and still have lost every app; the pid is checked in
#                                  `/proc`, and the daemon's own child count is checked for
#                                  duplicates
#
# Do not count app copies with `pgrep -f <script>`: these apps `exec sleep 300`, so the
# script's path is not in the cmdline afterwards and the count is 0 while ten are running —
# measured, that is how the first run of this check read "live=0" about a working daemon.
#
# Usage: scripts/test-concurrent-lifecycle.sh [path-to-pm3]

set -uo pipefail

cd "$(dirname "$0")/.." || exit 1

PM3=${1:-_build/native/release/build/cmd/pm3/pm3.exe}

work=$(mktemp -d)
export PM3_HOME="$work/home"
trap 'pkill -9 -f "God Daemon ($PM3_HOME)" 2>/dev/null || true; pkill -9 -f "$work" 2>/dev/null || true; rm -rf "$work"' EXIT

# shellcheck source=scripts/lib.sh
. "$(dirname "$0")/lib.sh"

apps=10
trials=3
fail() {
  echo "FAIL: $*" >&2
  echo "--- pm3.log tail ---" >&2
  tail -8 "$PM3_HOME/pm3.log" >&2 || true
  exit 1
}

# The daemon's live children: one per app root here, and a duplicate would be two.
live_children() {
  ps -eo ppid=,stat= 2>/dev/null |
    awk -v d="$1" '$1 == d && $2 !~ /^Z/' | wc -l | tr -d ' '
}

require_pm3
mkdir -p "$PM3_HOME"

for i in $(seq 1 "$apps"); do
  printf '#!/bin/sh\nexec sleep 300\n' >"$work/a$i.sh"
  chmod +x "$work/a$i.sh"
  "$PM3" start "$work/a$i.sh" --name "a$i" >/dev/null 2>&1 || fail "could not start a$i"
done
sleep 2
wait_for_daemons 1 10000 || fail "no daemon after starting $apps apps"
dpid=$(cat "$PM3_HOME/daemon.pid" 2>/dev/null)
[ -n "$dpid" ] || fail "no daemon.pid"
before=$(live_children "$dpid")
[ "$before" = "$apps" ] || fail "$before live children for $apps apps before the storm"
echo "  $apps apps, $before live children"

for trial in $(seq 1 "$trials"); do
  # Two clients, the same command, at the same time.
  "$PM3" restart all >"$work/A.$trial" 2>&1 &
  a=$!
  "$PM3" restart all >"$work/B.$trial" 2>&1 &
  b=$!
  wait "$a" || fail "client A's restart all failed on trial $trial"
  wait "$b" || fail "client B's restart all failed on trial $trial"

  sleep 2
  # The table has to say online *and* name a live pid: a table of stopped records would
  # pass a status check and still have lost every app.
  "$PM3" list --json >"$work/table.$trial.json" 2>/dev/null ||
    fail "pm3 list --json failed on trial $trial"
  python3 - "$work/table.$trial.json" "$apps" "$trial" <<'PY' || fail "trial $3: the table does not match what is running"
import json, os, sys
table, count, trial = sys.argv[1], int(sys.argv[2]), sys.argv[3]
apps = json.load(open(table))
assert len(apps) == count, f"trial {trial}: {len(apps)} records for {count} apps"
online = [a for a in apps if a["status"] == "online"]
assert len(online) == count, f"trial {trial}: {len(online)} of {count} online: {[(a['name'], a['status']) for a in apps][:4]}"
dead = [a["name"] for a in online if not (a["pid"] and os.path.isdir(f"/proc/{a['pid']}"))]
assert not dead, f"trial {trial}: {len(dead)} records say online with no process: {dead[:4]}"
PY

  after=$(live_children "$dpid")
  echo "  trial $trial: two concurrent 'restart all' → $after live children (expect $apps)"
  [ "$after" = "$apps" ] ||
    fail "trial $trial: $after live children for $apps apps — a concurrent restart spawned or lost a supervisor"
done

# And a concurrent stop/restart pair, which is the same interleaving under a different name.
"$PM3" stop all >"$work/S" 2>&1 &
s=$!
"$PM3" restart all >"$work/R" 2>&1 &
r=$!
wait "$s" || fail "the concurrent stop all failed"
wait "$r" || fail "the concurrent restart all failed"
sleep 2
"$PM3" list --json >"$work/table.final.json" 2>/dev/null || fail "pm3 list --json failed at the end"
python3 - "$work/table.final.json" <<'PY' || fail "after a concurrent stop/restart the table does not match what is running"
import json, os, sys
apps = json.load(open(sys.argv[1]))
for a in apps:
    alive = bool(a["pid"]) and os.path.isdir(f"/proc/{a['pid']}")
    assert (a["status"] == "online") == alive, f"{a['name']}: status={a['status']} but alive={alive}"
PY
echo "  a concurrent stop/restart left a table that matches what is running"

"$PM3" doctor >/dev/null 2>&1 || fail "doctor reports a problem after the concurrent commands"
"$PM3" kill >/dev/null 2>&1 || true
wait_for_no_daemon || fail "pm3 kill left a daemon behind"

echo "OK: two clients on the same apps leave one copy each, and a table that names live processes"
