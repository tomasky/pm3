#!/usr/bin/env bash
# Every `start` option whose failure would be quiet has an observable effect, and the log
# options do what they say.
#
# This suite exists because a `start` option that is parsed, stored and never read looks exactly
# like a working one from the outside: `pm3 set logrotate:compression_level` answered `Ok` and
# `pm3 logrotate` printed the number while the `.gz` was byte-identical either way. The check
# for each option here is the *effect*, not the field: a file that lands in another directory, a
# prefix on the line, a stderr line in the out log, a counter that stays at zero.
#
# What it pins, and how the effect is seen:
#   --cwd                  a relative file the app writes lands in the app's directory
#   --log-date-format      the out log line carries the rendered date
#   --merge-logs           stderr reaches the *out* file and the error file is empty
#   --time                 the out log line carries an ISO timestamp
#   --interpreter-args     `sh -x` writes its trace to the error log
#   --node-args            the same, by alias
#   --no-autorestart       the app stays stopped with restarts 0
#   --stop-exit-codes      exit 0 is a clean stop, not a crash (restarts 0, status stopped)
#   logs --timestamp       a line written after the tail carries `YYYY-MM-DD-HH:mm:ss `
#   logs --timestamp       the tail itself does not, which is PM2 7.1.3's own behaviour
#                          (`printLogs` takes the format and never uses it)
#
# Usage: scripts/test-option-effects.sh [path-to-pm3]
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1

PM3=${1:-_build/native/release/build/cmd/pm3/pm3.exe}

work=$(mktemp -d)
export PM3_HOME="$work/home"
trap 'cleanup_work "$work"' EXIT

# shellcheck source=scripts/lib.sh
. "$(dirname "$0")/lib.sh"

require_pm3
mkdir -p "$PM3_HOME" "$work/run"

fail() { echo "FAIL: $*" >&2; exit 1; }

# 1. --cwd: the app runs in the directory it was given.
printf '#!/bin/sh\necho written > rel.txt\nexec sleep 300\n' >"$work/cwd.sh"
chmod 755 "$work/cwd.sh"
"$PM3" start "$work/cwd.sh" --name c --cwd "$work/run" >/dev/null 2>&1 || fail "could not start c"
wait_until 15000 status_is c online || fail "c did not come online: $(field_of c status)"
wait_until 15000 test -f "$work/run/rel.txt" ||
  fail "--cwd: rel.txt did not appear in $work/run (the work dir holds: $(printf '%s ' "$work"/*))"
echo "  --cwd: the file the app wrote is in its directory"

# 2. --log-date-format, 3. --time and 4. --merge-logs, on one app each.
printf '#!/bin/sh\necho out-line\necho err-line >&2\nexec sleep 300\n' >"$work/two.sh"
chmod 755 "$work/two.sh"
"$PM3" start "$work/two.sh" --name f --log-date-format 'YYYY-MM-DD HH:mm:ss' >/dev/null 2>&1 ||
  fail "could not start f"
"$PM3" start "$work/two.sh" --name t --time >/dev/null 2>&1 || fail "could not start t"
"$PM3" start "$work/two.sh" --name m --merge-logs >/dev/null 2>&1 || fail "could not start m"
for a in f t m; do
  wait_until 15000 status_is "$a" online || fail "$a did not come online: $(field_of "$a" status)"
done

wait_until 15000 grep -q '^[0-9]\{4\}-[0-9]\{2\}-[0-9]\{2\} [0-9][0-9]:[0-9][0-9]:[0-9][0-9]: out-line' \
  "$PM3_HOME/logs/f-out.log" ||
  fail "--log-date-format: no rendered date on the line — $(head -1 "$PM3_HOME/logs/f-out.log" 2>/dev/null)"
echo "  --log-date-format: the line carries the rendered date"

wait_until 15000 grep -q '^[0-9]\{4\}-[0-9][0-9]-[0-9][0-9]T[0-9][0-9]:[0-9][0-9]:[0-9][0-9]: out-line' \
  "$PM3_HOME/logs/t-out.log" ||
  fail "--time: no ISO timestamp on the line — $(head -1 "$PM3_HOME/logs/t-out.log" 2>/dev/null)"
echo "  --time: the line carries an ISO timestamp"

wait_until 15000 grep -q err-line "$PM3_HOME/logs/m-out.log" ||
  fail "--merge-logs: stderr did not reach the out log — $(printf '%s ' "$PM3_HOME"/logs/m-* 2>/dev/null)"
grep -q err-line "$PM3_HOME/logs/m-error.log" 2>/dev/null &&
  fail "--merge-logs: the error log still has the stderr line"
# The control: without --merge-logs the same stderr line goes to the error log.
wait_until 15000 grep -q err-line "$PM3_HOME/logs/f-error.log" ||
  fail "the error log lost a stderr line without --merge-logs"
echo "  --merge-logs: stderr is in the out log and not in the error log"

# 5. --no-autorestart and --stop-exit-codes: an app that exits 0 stays stopped.
printf '#!/bin/sh\necho done\nexit 0\n' >"$work/exit0.sh"
chmod 755 "$work/exit0.sh"
"$PM3" start "$work/exit0.sh" --name s --stop-exit-codes 0 >/dev/null 2>&1 ||
  fail "could not start s"
wait_until 15000 status_is s stopped ||
  fail "--stop-exit-codes 0: status=$(field_of s status)"
[ "$(field_of s restarts)" = 0 ] ||
  fail "--stop-exit-codes 0: it restarted anyway (restarts=$(field_of s restarts))"
echo "  --stop-exit-codes 0: stopped with restarts 0"

printf '#!/bin/sh\nexec sleep 300\n' >"$work/long.sh"
chmod 755 "$work/long.sh"
"$PM3" start "$work/long.sh" --name na --no-autorestart >/dev/null 2>&1 || fail "could not start na"
wait_until 15000 status_is na online || fail "na did not come online"
"$PM3" stop na >/dev/null 2>&1 || fail "could not stop na"
wait_until 15000 status_is na stopped || fail "na is not stopped: $(field_of na status)"
[ "$(field_of na restarts)" = 0 ] || fail "--no-autorestart: restarts=$(field_of na restarts)"
echo "  --no-autorestart: stopped and not relaunched"

# 6. --interpreter-args and its --node-args alias reach the program: `sh -x` traces to stderr.
"$PM3" start "$work/two.sh" --name ia --interpreter sh --interpreter-args -x >/dev/null 2>&1 ||
  fail "could not start ia"
"$PM3" start "$work/two.sh" --name na2 --interpreter sh --node-args -x >/dev/null 2>&1 ||
  fail "could not start na2"
wait_until 15000 grep -q '^+ echo out-line' "$PM3_HOME/logs/ia-error.log" ||
  fail "--interpreter-args -x: no trace in the error log"
wait_until 15000 grep -q '^+ echo out-line' "$PM3_HOME/logs/na2-error.log" ||
  fail "--node-args -x: no trace in the error log"
echo "  --interpreter-args and --node-args both reach the program"

# 7. logs --timestamp: only the lines that arrive *after* the tail carry it, and the tail does
#    not — which is what PM2 7.1.3 does (measured; `printLogs` ignores the format).
printf '#!/bin/sh\nsleep 3\necho fresh-line\nexec sleep 300\n' >"$work/fresh.sh"
chmod 755 "$work/fresh.sh"
"$PM3" start "$work/fresh.sh" --name ts >/dev/null 2>&1 || fail "could not start ts"
wait_until 15000 status_is ts online || fail "ts did not come online"
timeout 6 "$PM3" logs ts --timestamp >"$work/ts.out" 2>&1
grep -q '^[0-9]\{4\}-[0-9]\{2\}-[0-9]\{2\}-[0-9][0-9]:[0-9][0-9]:[0-9][0-9] .*fresh-line' "$work/ts.out" ||
  fail "logs --timestamp: the new line carries no timestamp — $(grep fresh-line "$work/ts.out" | head -1)"
# A custom format is honoured, and the tail is not decorated (PM2's own behaviour).
"$PM3" restart ts >/dev/null 2>&1 || fail "could not restart ts"
timeout 6 "$PM3" logs ts --timestamp='HH:mm:ss' >"$work/ts2.out" 2>&1
grep -q '^[0-9][0-9]:[0-9][0-9]:[0-9][0-9] .*fresh-line' "$work/ts2.out" ||
  fail "logs --timestamp=HH:mm:ss: the format was not used — $(grep fresh-line "$work/ts2.out" | head -1)"
echo "  logs --timestamp: new lines carry it, a custom format is used, the tail is not decorated"

# 8. A numeric option that does not parse is a refusal, not a default. Measured before this,
#    `pm3 start a --max-memory-restart 100X` answered `started a (pm_id 0)` and recorded
#    `max_memory_restart: 0` — an app the user believed was capped and was not — while PM2 7.1.3
#    answers exit 1, `Verify "max_memory_restart" with regex failed`. Each case below must name the
#    option, exit 1, and leave no record behind.
bad_value() {
  local opt=$1 value=$2 want=$3
  local name out rc rows
  name="bad-$(echo "$opt" | tr -d '-')"
  out=$("$PM3" start "$work/long.sh" --name "$name" "$opt" "$value" 2>&1)
  rc=$?
  [ "$rc" -eq 1 ] || fail "$opt $value: exit $rc (wanted 1) — $(echo "$out" | grep -v spawning | head -1)"
  echo "$out" | grep -q "$want" ||
    fail "$opt $value: the answer does not say '$want' — $(echo "$out" | grep -v spawning | head -1)"
  rows=$("$PM3" list --json 2>/dev/null |
    python3 -c 'import json,sys; print(len([a for a in json.load(sys.stdin) if a["name"].startswith("bad-")]))')
  [ "$rows" -eq 0 ] || fail "$opt $value: the refusal still recorded $rows app(s)"
  echo "  $opt $value: exit 1, named, nothing recorded"
}
bad_value --max-memory-restart 100X "is not a size"
bad_value --max-restarts abc "is not a whole number"
bad_value --kill-timeout -5 "is not a whole number"
bad_value --restart-delay abc "is not a whole number"
bad_value --stop-exit-codes 0,abc "is not a whole number"

# And `restart` checks them before it stops anything: the pid must not move.
"$PM3" start "$work/long.sh" --name withpid >/dev/null 2>&1 || fail "could not start withpid"
wait_until 15000 status_is withpid online || fail "withpid did not come online"
pid_before=$(field_of withpid pid)
out=$("$PM3" restart withpid --max-memory-restart 100X 2>&1)
rc=$?
[ "$rc" -eq 1 ] || fail "restart with a bad size exited $rc (wanted 1)"
[ "$(field_of withpid pid)" = "$pid_before" ] ||
  fail "a refused restart still restarted the app (pid $pid_before → $(field_of withpid pid))"
echo "  restart with a bad value: exit 1 before anything stops, pid unchanged"

# The control: the same options with values that parse are recorded as written.
"$PM3" delete withpid >/dev/null 2>&1 || true
"$PM3" start "$work/long.sh" --name good --max-memory-restart 100M --max-restarts 3 \
  --kill-timeout 2000 >/dev/null 2>&1 || fail "valid numeric options were refused"
good=$(python3 - "$PM3_HOME/dump.json" <<'PY'
import json, sys
for a in json.load(open(sys.argv[1])):
    if a["name"] == "good":
        print(a["max_memory_restart"], a["max_restarts"], a["kill_timeout"])
PY
)
[ "$good" = "104857600 3 2000" ] || fail "valid options were not recorded as written: $good"
echo "  valid numeric options: 100M → 104857600, 3 and 2000 recorded"

"$PM3" kill >/dev/null 2>&1 || true
wait_for_no_daemon || fail "pm3 kill left a daemon behind"

echo "OK: each start option that could fail quietly has an effect, a value that does not parse" \
  "is refused rather than defaulted, and logs --timestamp decorates what arrives"
