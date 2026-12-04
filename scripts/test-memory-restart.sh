#!/usr/bin/env bash
#
# End-to-end check on `max_memory_restart`: it acts on a measurement, and it says so.
#
# Two apps hold the same ~90MB. One gets a limit below it and must be restarted; the
# other gets a limit it cannot reach and must not be touched. Both halves matter: a
# check that only measures the restart passes against a supervisor that restarts
# everything with a limit, which is what "memory 0 over limit 20m" would be.
#
# The reason has to be in the log. Measured before this, with a 20M limit:
#
#     App [f1:0] online
#     Stopping app:f1 id:0
#     App [f1:0] exited with code [0] via signal [SIGINT]
#     pid=4903 msg=process tree killed (4 pids)
#     App [f1:0] online                                     (and again, six times)
#
# — a clean exit, twice over, as if the app had chosen to stop. An operator reading
# that goes looking in the app's own log, where there is nothing, because the limit
# is the supervisor's and not the app's. Now:
#
#     App [f1:0] memory 73.3mb over max_memory_restart 20.0mb, restarting
#
# The samples come from the daemon, not from `dump.json`: measured, the dump carries
# `"memory":"0"` for a live app holding 8.1mb, because a sample is not state and only
# a state change saves the dump. Reading the dump here — which is what the first
# version of this test did — reports the supervisor as blind when it is only quiet.
#
# Usage: scripts/test-memory-restart.sh [path-to-pm3]

set -uo pipefail

cd "$(dirname "$0")/.." || exit 1

PM3=${1:-_build/native/release/build/cmd/pm3/pm3.exe}

work=$(mktemp -d)
export PM3_HOME="$work/home"
app="$work/fat-$$.sh"
trap 'pkill -9 -f "God Daemon ($PM3_HOME)" 2>/dev/null || true; pkill -9 -f "$app" 2>/dev/null || true; rm -rf "$work"' EXIT

# shellcheck source=scripts/lib.sh
. "$(dirname "$0")/lib.sh"

require_pm3
mkdir -p "$PM3_HOME"

fail() {
  echo "FAIL: $*" >&2
  echo "--- pm3.log tail ---" >&2
  tail -8 "$PM3_HOME/pm3.log" >&2 || true
  pkill -9 -f "$app" 2>/dev/null || true
  exit 1
}

# The daemon's answer, not the dump's stale sample.
field() {
  "$PM3" list --json 2>/dev/null |
    python3 -c "
import json, sys
name, key = sys.argv[1], sys.argv[2]
for a in json.load(sys.stdin):
    if a.get('name') == name:
        print(a.get(key))
        break
" "$1" "$2"
}

cat >"$app" <<'EOS'
#!/bin/bash
blob=$(head -c 90000000 /dev/zero | tr '\0' 'x')
while :; do sleep 0.1; done
EOS
chmod +x "$app"

echo "max_memory_restart in $PM3_HOME"

# 1. A limit below the app: it restarts, repeatedly, and the log names memory.
"$PM3" start "$app" --name low --max-memory-restart 20M >/dev/null 2>&1 ||
  fail "could not start low"
wait_for_status low online || fail "low did not come online"
restarted=0
for _ in $(seq 1 40); do
  sleep 0.5
  n=$(field low restarts)
  if [ "${n:-0}" -ge 2 ]; then
    restarted=1
    break
  fi
done
[ "$restarted" = "1" ] ||
  fail "an app holding ~90MB was not restarted under a 20M limit (restarts=${n:-0})"
echo "  low: restarts=${n}"
grep -q "over max_memory_restart 20.0mb" "$PM3_HOME/pm3.log" ||
  fail "the restart does not name the limit that caused it"
echo "  daemon log: $(grep -o 'App \[low:0\] memory .*' "$PM3_HOME/pm3.log" | tail -1 | cut -c1-90)"

# 2. The dump's copy of the sample is stale, by design: a sample is not state, and
#    only a state change saves the dump. Anything that reads the dump to judge memory
#    — the first version of this test did — is reading a file nobody promised.
dumpmem=$(grep -o '"memory":"[0-9]*"' "$PM3_HOME/dump.json" | head -1 | cut -d'"' -f4)
[ "${dumpmem:-x}" = "0" ] ||
  fail "dump.json carries a fresh sample (${dumpmem:-?}b); if samples are now saved, drop this note and the README line about it"

"$PM3" kill >/dev/null 2>&1 || true
wait_for_no_daemon || fail "pm3 kill left a daemon behind"
for p in $(pgrep -f "$app" || true); do kill -9 "$p" 2>/dev/null; done
sleep 0.3

# 3. A limit the app cannot reach: no restarts at all. This is the half that fails
#    against a supervisor that restarts on "has a limit" rather than on the number.
rm -rf "$PM3_HOME"
mkdir -p "$PM3_HOME"
"$PM3" start "$app" --name high --max-memory-restart 900M >/dev/null 2>&1 ||
  fail "could not start high"
wait_for_status high online || fail "high did not come online"
sleep 6
n=$(field high restarts)
[ "${n:-x}" = "0" ] ||
  fail "an app under its 900M limit was restarted ${n:-?} time(s): the limit is not what decides"
echo "  high: restarts=0 under a 900M limit"
# And the sample it compares against is a real number, not a zero no limit can cross.
# This is checked here rather than on `low` because a process that was just restarted
# has no sample yet: measured, `memory` reads 0 for the new pid until the next tick,
# which is a true zero and not the bug. An app that is never restarted has no such
# window, so a zero here is the reader failing.
mem=$(field high memory)
[ "${mem:-0}" != "0" ] ||
  fail "the daemon reports memory 0 for an app holding ~90MB"
echo "  high: memory=${mem}b"
case "$(grep -c 'over max_memory_restart' "$PM3_HOME/pm3.log" || true)" in
  0) ;;
  *) fail "the daemon reported a limit crossed for an app that is under it" ;;
esac

"$PM3" kill >/dev/null 2>&1 || true
wait_for_no_daemon || fail "pm3 kill left a daemon behind"
for p in $(pgrep -f "$app" || true); do kill -9 "$p" 2>/dev/null; done

echo "OK: max_memory_restart restarts on the number, names it, and leaves a smaller app alone"
