#!/usr/bin/env bash
#
# End-to-end check on an app that daemonizes: the root forks a worker and exits, and
# the worker is what has to die.
#
# Measured before this, on ten apps in `pm3` and on PM2 7.1.3 — the same leak in both:
#
#   forked child pid=727717 ppid=1
#   pm3 stop dz  → stopped 1 process(es)
#   after stop:  child 727717 STILL ALIVE (state=S, ppid=1)
#   pm2 stop dz  → [PM2] [dz](0) ✓
#   after stop:  child 727831 STILL ALIVE (ppid=1)
#
# `snapshot_tree` starts from the app's root, and the root is gone: there is no tree to
# walk, so nothing was signalled and the record went to `stopped` while the real work
# kept running — a port still taken, a teardown log that says otherwise.
#
# The fix spawns through `setsid(1)` when the machine has one, so the app leads its own
# session and process group, and `stop` signals `kill(-pgid)`. Measured, the group id
# outlives its leader: the worker inherits it, is reparented to pid 1, and still dies to
# the group signal — `state=S` → `Z`. The app's own pid is kept, because `setsid` execs
# in place when the caller is not a group leader (measured: `pid=pgid=sid`).
#
# Both halves are measured, because each is the other's false pass:
#
#   the forked worker must exist first       — otherwise "no worker left" is true of an
#                                             app that never forked, which is how this
#                                             suite would pass against any build
#   a running root's background child        — the tree walk already covers this one;
#                                             a group signal that broke it would show
#   the group id survives the root's death   — the field is separate from `pid` because
#                                             `mark_exited` clears `pid`, and the first
#                                             version of this fix shared the field and
#                                             lost the group at the moment it mattered
#
# Usage: scripts/test-daemonizing-app.sh [path-to-pm3]

set -uo pipefail

cd "$(dirname "$0")/.." || exit 1

PM3=${1:-_build/native/release/build/cmd/pm3/pm3.exe}

work=$(mktemp -d)
export PM3_HOME="$work/home"
trap 'pkill -9 -f "God Daemon ($PM3_HOME)" 2>/dev/null || true; pkill -9 -f "$work" 2>/dev/null || true; rm -rf "$work"' EXIT

# shellcheck source=scripts/lib.sh
. "$(dirname "$0")/lib.sh"

fail() {
  echo "FAIL: $*" >&2
  echo "--- pm3.log tail ---" >&2
  tail -8 "$PM3_HOME/pm3.log" >&2 || true
  exit 1
}

# A zombie is not a live process: this container's pid 1 does not reap, so "gone" is
# `Z` or no entry at all, never `kill -0`.
state_of() { awk '/^State/{print $2}' "/proc/$1/status" 2>/dev/null || echo gone; }
dead() { local s; s=$(state_of "$1"); [ "$s" = "gone" ] || [ "$s" = "Z" ]; }

require_pm3
mkdir -p "$PM3_HOME"

# 1. A daemonizing app: fork a worker, record its pid, root exits.
export MARK="$work/child.pid"
cat >"$work/daemonize.sh" <<'EOS'
#!/bin/sh
sleep 300 &
echo $! >"$MARK"
exec sleep 1
EOS
chmod +x "$work/daemonize.sh"

rm -f "$MARK"
"$PM3" start "$work/daemonize.sh" --name dz --no-autorestart >/dev/null 2>&1 ||
  fail "could not start dz"

# The worker has to exist before its death means anything.
for _ in $(seq 1 40); do
  [ -s "$MARK" ] && break
  sleep 0.1
done
child=$(cat "$MARK" 2>/dev/null)
[ -n "$child" ] || fail "dz never forked a worker, so there is nothing to leak"
wait_for_status dz errored 5000 ||
  fail "dz is '$(status_of dz)': the root exiting was not seen as an exit"
sleep 0.5
dead "$child" &&
  fail "the forked worker $child did not outlive its root: this suite has no leak to catch"
echo "daemonizing app: root exited, worker $child alive (ppid=$(ps -o ppid= -p "$child" | tr -d ' '))"

# The daemon says which mode it is in, so the fallback is not silent.
grep -q "Process groups" "$PM3_HOME/pm3.log" ||
  fail "pm3.log does not say whether process groups are in use: a stop that cannot reach a forked child looks the same as one that can"
grep -q "Process groups     : .*setsid" "$PM3_HOME/pm3.log" ||
  fail "no setsid on this machine, so the suite cannot check the group path: $(grep 'Process groups' "$PM3_HOME/pm3.log" | tail -1)"

group_id=$(python3 - "$PM3_HOME/dump.json" <<'PY'
import json, sys
for a in json.load(open(sys.argv[1])):
    if a.get("name") == "dz":
        print(a.get("group_id"))
        break
PY
)
if [ -z "$group_id" ] || [ "$group_id" = "0" ]; then
  fail "dz has no group id recorded (group_id=$group_id): the group signal has nothing to name"
fi
echo "  recorded group_id=$group_id, worker pgid=$(ps -o pgid= -p "$child" | tr -d ' ')"
[ "$group_id" = "$(ps -o pgid= -p "$child" | tr -d ' ')" ] ||
  fail "the worker's group is $(ps -o pgid= -p "$child" | tr -d ' ') but the record says $group_id: the stop would signal a group the worker is not in"

# 2. The stop reaches it.
"$PM3" stop dz >/dev/null 2>&1 || fail "pm3 stop dz failed"
for _ in $(seq 1 100); do
  dead "$child" && break
  sleep 0.1
done
dead "$child" ||
  fail "the forked worker $child is still $(state_of "$child") after pm3 stop said it stopped the app: the root is gone, so only the group could have reached it"
echo "  after pm3 stop: worker $(state_of "$child")"

# 3. The same shape with the root still running, which the tree walk already covered:
#    a group signal must not have broken it.
rm -f "$MARK"
cat >"$work/forkrun.sh" <<'EOS'
#!/bin/sh
sleep 300 &
echo $! >"$MARK"
exec sleep 300
EOS
chmod +x "$work/forkrun.sh"
"$PM3" start "$work/forkrun.sh" --name fr --no-autorestart >/dev/null 2>&1 ||
  fail "could not start fr"
for _ in $(seq 1 40); do
  [ -s "$MARK" ] && break
  sleep 0.1
done
worker=$(cat "$MARK" 2>/dev/null)
[ -n "$worker" ] || fail "fr never forked a worker"
wait_for_status fr online 5000 || fail "fr is '$(status_of fr)'"
"$PM3" stop fr >/dev/null 2>&1 || fail "pm3 stop fr failed"
for _ in $(seq 1 100); do
  dead "$worker" && break
  sleep 0.1
done
dead "$worker" ||
  fail "a running app's background child $worker is still $(state_of "$worker") after pm3 stop"
echo "  running root: worker $(state_of "$worker")"

"$PM3" doctor >/dev/null 2>&1 || fail "doctor reports a problem after stopping both apps"
"$PM3" kill >/dev/null 2>&1 || true
wait_for_no_daemon || fail "pm3 kill left a daemon behind"
pkill -9 -f -- "$work" 2>/dev/null || true

echo "OK: a forked worker is named by its group and dies with the app; a running root still does"
