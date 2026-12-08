#!/usr/bin/env bash
#
# End-to-end check on the daemon reaping the orphans it adopts.
#
# An app that forks a worker and lets its root exit leaves a pid nobody waits for. When
# the daemon is not pid 1 the kernel reparents it to pid 1, which is not pm3's problem;
# when the daemon *is* pid 1 — a container, which is how this is deployed — it reparents
# to the daemon, and an unreaped child is a process table entry that stays until the
# daemon dies.
#
# Measured before this, five daemonizing apps stopped:
#
#   zombies before: total=1059 pid1=1059
#   zombies after:  total=1063 pid1=1063
#   delta: total=4 pid1=4
#
# Four zombies per five apps, all of them pid 1's — and in a container those are pm3's,
# forever, with `pm3 doctor` reporting clean throughout.
#
# The mechanism was measured before any code was written, and it is two facts, not one:
#
#   prctl(PR_SET_CHILD_SUBREAPER, 1) = 0   and the worker's ppid became the subreaper's
#                                          pid: adoption works
#   waitpid(-1, WNOHANG) → pid=758576 status=42
#                                          and the child a supervisor wanted was gone:
#                                          its wait gets ECHILD, which in the daemon is a
#                                          crash report about a clean exit
#
# So the daemon is a subreaper, and reaps **by pid**, only for a pid `/proc` says is its
# own zombie and no supervisor owns. Both halves are measured here, because the second is
# the first's false pass: a reaper that took every zombie would close this leak and show
# up as wrong exit codes, which the second half of this suite watches.
#
# Usage: scripts/test-orphan-reaping.sh [path-to-pm3]

set -uo pipefail

cd "$(dirname "$0")/.." || exit 1

PM3=${1:-_build/native/release/build/cmd/pm3/pm3.exe}

work=$(mktemp -d)
export PM3_HOME="$work/home"
trap 'cleanup_work "$work"' EXIT

# shellcheck source=scripts/lib.sh
. "$(dirname "$0")/lib.sh"

apps=5
fail() {
  echo "FAIL: $*" >&2
  echo "--- pm3.log tail ---" >&2
  tail -8 "$PM3_HOME/pm3.log" >&2 || true
  exit 1
}

# Zombies are counted by `/proc`, which is the only place that distinguishes "exited and
# never reaped" from "running". `kill -0` answers yes for both, and that is the bug that
# made a dead daemon measure as alive earlier in this audit.
# shellcheck disable=SC2009  # `pgrep` is exactly what cannot answer this: it reports a
# zombie as a running process.
zombies() { ps -eo stat= 2>/dev/null | grep -c '^Z' || true; }
zombies_of() { zombie_count "$1"; }

require_pm3
mkdir -p "$PM3_HOME"

# 1. The daemon says which mode it is in, because the fallback is otherwise invisible.
"$PM3" list >/dev/null 2>&1 || fail "could not talk a daemon into starting"
grep -q "Orphan reaping" "$PM3_HOME/pm3.log" ||
  fail "pm3.log does not say whether orphans are reaped: a leak and a fixed daemon would look the same"
grep -q "Orphan reaping     : subreaper" "$PM3_HOME/pm3.log" ||
  fail "the daemon is not a subreaper: $(grep 'Orphan reaping' "$PM3_HOME/pm3.log" | tail -1)"
echo "daemon is a subreaper"

# 2. Five daemonizing apps, stopped: the zombie count must not move.
for i in $(seq 1 "$apps"); do
  cat >"$work/d$i.sh" <<'EOS'
#!/bin/sh
sleep 300 &
echo $! >"$MARK"
exec sleep 1
EOS
  chmod +x "$work/d$i.sh"
  # `--env` and not an exported variable: the app inherits the environment the *daemon*
  # was started with, and this suite started the daemon before `MARK` existed. Measured,
  # the app then wrote its worker's pid nowhere and `-s` said the fork never happened.
  "$PM3" start "$work/d$i.sh" --name "d$i" --no-autorestart \
    --env "MARK=$work/c$i.pid" >/dev/null 2>&1 || fail "could not start d$i"
done
sleep 3
for i in $(seq 1 "$apps"); do
  [ -s "$work/c$i.pid" ] || fail "d$i never forked a worker, so there is nothing to orphan"
done
# The baseline is taken *after* the apps are up, not before they were started: the
# first version measured before the launch, and the five app roots' own exits were then
# read as five leaked workers. A baseline that predates the work cannot say what the
# work cost.
dpid=$(cat "$PM3_HOME/daemon.pid" 2>/dev/null)
before=$(zombies)
echo "  $apps daemonizing apps forked and running; zombies before stop: $before"

"$PM3" stop all >/dev/null 2>&1 || fail "pm3 stop all failed"
# The reaper wakes once a second; two gives it the tick it needs.
sleep 3
after=$(zombies)
under_daemon=$(zombies_of "$dpid")
echo "  zombies after stop: $after (delta $((after - before))), under the daemon: $under_daemon"
[ "${under_daemon:-0}" = "0" ] ||
  fail "the daemon holds $under_daemon unreaped zombie children: it adopted them and never waited"
[ $((after - before)) -le 1 ] ||
  fail "$((after - before)) zombies appeared from stopping $apps daemonizing apps: the daemon adopted the workers and did not reap them"
grep -q "reaped orphan pid" "$PM3_HOME/pm3.log" ||
  fail "no orphan was reaped at all: the leak is being avoided rather than fixed, and the count above proves nothing"
echo "  reaped: $(grep -c 'reaped orphan pid' "$PM3_HOME/pm3.log")"

# 3. The reaper must not take a child a supervisor is waiting for. Five apps exit with
#    their own codes; every one has to come back as itself, both in the log and in the
#    table. A reaper that reaped everything would show missing or zeroed codes here.
for code in 42 7 3 1 99; do
  printf '#!/bin/sh\nexit %s\n' "$code" >"$work/e$code.sh"
  chmod +x "$work/e$code.sh"
  "$PM3" start "$work/e$code.sh" --name "e$code" --no-autorestart >/dev/null 2>&1 ||
    fail "could not start e$code"
done
wait_for_status e99 errored 10000 || fail "an app that exits did not land in errored"
sleep 1
for code in 42 7 3 1 99; do
  got=$(field_of "e$code" exit_code)
  [ "$got" = "$code" ] ||
    fail "e$code reported exit_code=$got, not $code: the reaper took a child the supervisor was waiting for"
done
echo "  exit codes survived the reaper: $(for c in 42 7 3 1 99; do printf '%s ' "$(field_of "e$c" exit_code)"; done)"

# 4. Under a storm, which is the case a 1s tick could lose to: 12 restarts each of five
#    daemonizing apps is 60 workers coming and going while the reaper wakes once a second.
#    Measured, 1006 samples at 50ms: at most **1** zombie under the daemon at any sample
#    when the restarts went out one at a time, and at most **5** — one per app — with a round
#    in flight together, which is the shape it runs in now. The reap count is the assertion worth
#    keeping: a reaper that reaped nothing would have left sixty. Measured reap totals
#    were 55 and 60 of ~60 — not always sixty, because a worker that is still a child of
#    its live root when the group signal reaches it is never adopted, and only adopted
#    orphans are reaped. So the bound is 40, not 60, and it is a floor rather than a
#    count of the storm.
before_reaps=$(grep -c 'reaped orphan pid' "$PM3_HOME/pm3.log" || true)
# The five restarts of a round go out together rather than one after another: it is the same
# sixty restarts, it is a *stricter* storm (five workers coming and going at once instead of one),
# and the round trip stops dominating the suite — measured in CI, this loop was 90 of the 104
# seconds the suite took.
(
  for _ in $(seq 1 12); do
    for i in $(seq 1 "$apps"); do
      timeout 30 "$PM3" restart "d$i" >/dev/null 2>&1 &
    done
    wait
  done
) &
storm=$!
maxz=0
while kill -0 "$storm" 2>/dev/null; do
  z=$(zombies_of "$dpid")
  [ "${z:-0}" -gt "$maxz" ] && maxz=$z
  sleep 0.05
done
wait "$storm" 2>/dev/null || true
sleep 2
after_reaps=$(grep -c 'reaped orphan pid' "$PM3_HOME/pm3.log" || true)
reaps=$((after_reaps - before_reaps))
echo "  60 restarts of $apps daemonizing apps: max zombies under the daemon $maxz, reaped $reaps"
# The bound is one per app in flight, not a fixed 3: the storm now sends a round's five restarts
# together (it used to send them one at a time, and that loop was 90 of the suite's 104 seconds in
# CI), so up to five workers can be waiting for the reaper's one-second tick at any sample.
# Measured after the change: max 5, reaped 55 of ~60.
[ "$maxz" -le "$apps" ] ||
  fail "$maxz zombies piled up under the daemon during the storm: the reaper is losing to the restarts"
[ "$reaps" -ge 40 ] ||
  fail "only $reaps of ~60 workers were reaped: the rest are either leaked as zombies or were never adopted"

"$PM3" doctor >/dev/null 2>&1 || fail "doctor reports a problem after the storm"
"$PM3" kill >/dev/null 2>&1 || true
# Wait for the daemon to be gone before counting workers, and wait the work's own bound:
# the halt pays one grace per app in turn. Measured, five daemonizing apps that ignore the
# signal take 8.6s to shut down — and the first version of this check sampled at 2s, found
# four workers "survived", and was measuring a shutdown that was still in progress.
wait_for_no_daemon_within $((apps * 2500 + 10000)) ||
  fail "pm3 kill left a daemon behind"
live_workers=0
for i in $(seq 1 "$apps"); do
  c=$(cat "$work/c$i.pid" 2>/dev/null)
  if [ -n "$c" ]; then
    ws=$(awk '/^State/{print $2}' "/proc/$c/status" 2>/dev/null || echo gone)
    [ "$ws" = "gone" ] || [ "$ws" = "Z" ] || live_workers=$((live_workers + 1))
  fi
done
echo "  after kill: $live_workers worker(s) still running"
[ "$live_workers" = "0" ] ||
  fail "$live_workers worker(s) survived pm3 kill after the storm"

for i in $(seq 1 "$apps"); do kill -9 "$(cat "$work/c$i.pid" 2>/dev/null)" 2>/dev/null; done

echo "OK: the daemon adopts its orphans, reaps them, and leaves every supervised exit code alone"
