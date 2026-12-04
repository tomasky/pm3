#!/usr/bin/env bash
#
# End-to-end check on `stop` when there is nothing to stop, against the reference.
#
# Measured on PM2 7.1.3 (`/tmp/pm2probe`, `pm2 stop … --no-color`), because the answer
# is not obvious and I had written it down as a suspected bug:
#
#   stop a stopped app     exit 0   [PM2] Applying action stopProcessId on app [probe](ids: [ 0 ])
#                                   [PM2] [probe](0) ✓
#   stop an unknown name   exit 1   [PM2][ERROR] Process or Namespace nosuch not found
#   stop after delete      exit 1   [PM2][ERROR] Process or Namespace probe not found
#   stop all, none stopped exit 0   (the same per-app ✓ lines)
#   stop all, empty daemon exit 1   [PM2][WARN] No process found
#
# So PM2 also says `✓` and exits 0 for an app that was already stopped: the count is
# how many processes the action was applied to, not how many changed state. pm3's
# `stopped 1 process(es)` is the same sentence, and this suite holds it there — an
# "improvement" that started reporting `stopped 0` would break `pm3 stop app && next`
# in scripts that PM2 runs today.
#
# Measured on the way there: a stop of an already-stopped app does not spend the
# restart budget (`restarts=0 unstable_restarts=0`) and does not move the status off
# `stopped`, so the `✓`/`stopped 1` is the only thing that looks like a claim.
#
# Usage: scripts/test-stop-idempotent.sh [path-to-pm3]

set -uo pipefail

cd "$(dirname "$0")/.." || exit 1

PM3=${1:-_build/native/release/build/cmd/pm3/pm3.exe}

work=$(mktemp -d)
export PM3_HOME="$work/home"
app="$work/app-$$.sh"
trap 'pkill -9 -f "God Daemon ($PM3_HOME)" 2>/dev/null || true; pkill -9 -f "$app" 2>/dev/null || true; rm -rf "$work"' EXIT

# shellcheck source=scripts/lib.sh
. "$(dirname "$0")/lib.sh"

require_pm3
mkdir -p "$PM3_HOME"
printf '#!/bin/sh\nexec sleep 300\n' >"$app"
chmod +x "$app"

fail() {
  echo "FAIL: $*" >&2
  echo "--- pm3.log tail ---" >&2
  tail -6 "$PM3_HOME/pm3.log" >&2 || true
  exit 1
}

# Exit code and first line, without a pipe: `cmd | head; echo $?` reports head's
# status, and every exit code in this suite is a claim about pm3's.
run() {
  local out code
  out=$(timeout 30 "$PM3" "$@" 2>&1) && code=0 || code=$?
  printf '%s\n' "$out" | head -1
  return "$code"
}

expect() {
  local want=$1
  shift
  local msg code
  msg=$(run "$@") && code=0 || code=$?
  # The trace goes to stderr so `msg=$(expect …)` captures only the message: the first
  # version wrote both to stdout and every caller compared the trace line against
  # "stopped 1 process(es)" and failed.
  echo "  pm3 $* → exit=$code: $msg" >&2
  [ "$code" = "$want" ] || fail "pm3 $* exited $code, expected $want (PM2 7.1.3: $msg)"
  printf '%s' "$msg"
}

echo "stop with nothing to stop, in $PM3_HOME"

# Empty daemon, before anything has ever started: `all` and no argument both name
# nothing. PM2 exits 1 with `No process found`.
expect 1 stop all >/dev/null
expect 1 stop >/dev/null

# A name that was never entered.
expect 1 stop nosuch >/dev/null

"$PM3" start "$app" --name probe >/dev/null 2>&1 || fail "could not start probe"
wait_for_status probe online || fail "probe did not come online"

# Running, then stopped, then stopped again — all exit 0, PM2's `✓`.
msg=$(expect 0 stop probe) || exit 1
case "$msg" in
  "stopped 1 process(es)") ;;
  *) fail "stopping a running app said '$msg', expected 'stopped 1 process(es)'" ;;
esac
wait_for_status probe stopped || fail "probe is not stopped"

msg=$(expect 0 stop probe) || exit 1
case "$msg" in
  "stopped 1 process(es)") ;;
  *) fail "stopping a stopped app said '$msg'; PM2 says ✓ and exits 0, so the count is what the action was applied to" ;;
esac

# And the second stop changed nothing: no status move, no budget spent.
[ "$(status_of probe)" = "stopped" ] || fail "the second stop moved the status to $(status_of probe)"
restarts=$("$PM3" list --json 2>/dev/null |
  python3 -c 'import json,sys; print(sum(a["restarts"] for a in json.load(sys.stdin)))')
unstable=$("$PM3" list --json 2>/dev/null |
  python3 -c 'import json,sys; print(sum(a["unstable_restarts"] for a in json.load(sys.stdin)))')
echo "  after two stops: restarts=$restarts unstable=$unstable"
[ "$restarts" = "0" ] || fail "a stop spent restarts=$restarts"
[ "$unstable" = "0" ] || fail "a stop spent unstable_restarts=$unstable"

# Everything stopped: `all` still succeeds, which is the case a teardown script runs
# twice.
expect 0 stop all >/dev/null
expect 0 stop all >/dev/null

# A deleted app is gone, not stopped: exit 1, the same way PM2 answers
# `Process or Namespace probe not found`.
"$PM3" delete probe >/dev/null 2>&1 || fail "could not delete probe"
expect 1 stop probe >/dev/null

"$PM3" kill >/dev/null 2>&1 || true
wait_for_no_daemon || fail "pm3 kill left a daemon behind"
for p in $(pgrep -f "$app" || true); do kill -9 "$p" 2>/dev/null; done

echo "OK: stop with nothing to stop matches PM2 7.1.3 — 0 when the app exists, 1 when it does not"
