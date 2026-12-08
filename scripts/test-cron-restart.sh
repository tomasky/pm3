#!/usr/bin/env bash
#
# `--cron-restart`: the option used to be swallowed.
#
# Measured before this, `pm3 start ./a.sh --cron-restart '*/1 * * * *'` printed
# `started a (pm_id 0)` and did three things wrong at once: the flag and its value were
# handed to the program as argv, nothing scheduled anything, and nothing said so. A user
# asking for a nightly restart got none, and the app's own argument list changed.
#
# PM2 7.1.3 measured first: `pm2 start a.js --cron-restart '*/1 * * * *'` stores the
# pattern, shows it in `describe`, and at the minute boundary the pid changes with
# `restart_time` going 0 -> 1 -> 2 while the record stays `online` under the same pm_id.
# An invalid pattern makes `pm2 start` exit 1 and create no record:
# `Cron pattern error: CronPattern: invalid configuration format ('not a cron'), exacly
# five or six space separated parts required.`
#
# What this checks, in the order a user would meet it:
#
#   1. an unrunnable pattern is refused   exit 1, no record, PM2's wording
#   2. the flag is not the program's      argv is exactly `sleep 300`
#   3. describe shows the pattern         where `pm2 describe` shows `cron restart`
#   4. it actually fires                  pid changes, restarts grows, status stays online
#   5. the record keeps its pm_id         a cron restart is a restart, not a new app
#   6. it survives `pm3 restart`          the pattern is part of the specification
#   7. it survives kill + resurrect       a dump carries it like any other setting
#
# The wait is at most one minute boundary plus slack; a `* * * * *` pattern fires once a
# minute, so the suite costs about 80 s and says so when it times out.
#
# Usage: scripts/test-cron-restart.sh [path-to-pm3]

set -uo pipefail

cd "$(dirname "$0")/.." || exit 1

PM3=${1:-_build/native/release/build/cmd/pm3/pm3.exe}
export PM3

work=$(mktemp -d)
export PM3_HOME="$work/home"
cleanup() {
  local d
  "$PM3" kill >/dev/null 2>&1 || true
  sleep 0.2
  for d in $(daemon_pids); do
    kill -9 "$d" 2>/dev/null || true
  done
  pkill -9 -f "${work:?}/a.sh" 2>/dev/null || true
  rm -rf "${work:?}"
}
trap cleanup EXIT

# shellcheck source=scripts/lib.sh
. "$(dirname "$0")/lib.sh"

fail() {
  echo "FAIL: $*" >&2
  echo "--- pm3.log tail ---" >&2
  tail -8 "$PM3_HOME/pm3.log" 2>/dev/null >&2 || true
  exit 1
}

require_pm3
mkdir -p "$PM3_HOME"
# `exec sleep` so the pid pm3 records is the pid the pattern is measured on; an extra
# `sh` in between would make a restart visible in the pid but not in the process.
printf '#!/bin/sh\necho up $$; exec sleep 300\n' >"$work/a.sh"
chmod 0755 "$work/a.sh"

# 1. A pattern that cannot fire is refused, and leaves no record to fire it.
out=$("$PM3" start "$work/a.sh" --name b --cron-restart 'not a cron' 2>&1)
rc=$?
[ "$rc" -ne 0 ] || fail "an invalid cron pattern was accepted: $(echo "$out" | head -1)"
echo "$out" | grep -q 'Cron pattern error' ||
  fail "the refusal does not say what is wrong: $(echo "$out" | head -1)"
[ "$("$PM3" list --json 2>/dev/null | grep -c '"name"')" = "0" ] ||
  fail "an app was recorded despite the refused pattern"
echo "  invalid pattern: exit 1 with 'Cron pattern error', no record"

# 2-3. A valid one is stored, shown, and not passed to the program.
"$PM3" start "$work/a.sh" --name a --cron-restart '*/1 * * * *' >/dev/null 2>&1 ||
  fail "could not start a"
wait_until 10000 status_is a online || fail "a did not come online"
pid0=$(field_of a pid)
[ -n "$pid0" ] || fail "a has no pid"
argv=$(tr '\0' ' ' <"/proc/$pid0/cmdline" 2>/dev/null | sed 's/ *$//')
[ "$argv" = "sleep 300" ] ||
  fail "the flag leaked into the program's argv: '$argv'"
"$PM3" describe a 2>/dev/null | grep -q '\*/1 \* \* \* \*' ||
  fail "pm3 describe does not show the pattern"
pm_id0=$(field_of a pm_id)
echo "  valid pattern: stored, shown by describe, argv is '$argv'"

# 4-5. It fires at the minute boundary: the pid changes, the counter grows, the record stays
# online under the same pm_id.
#
# Started a few seconds before the boundary rather than whenever the script happens to run: the
# schedule is a *minute*, so a five-field pattern can cost up to sixty seconds of waiting, and this
# suite used to sit there (55s in CI). Sleeping until :57 first makes the wait the few seconds that
# the check is actually about, and it still crosses a real boundary.
sec=$(date +%S)
sleep $(( (57 - 10#$sec + 60) % 60 ))
deadline=$(( $(date +%s) + 20 ))
fired=0
while [ "$(date +%s)" -lt "$deadline" ]; do
  pid1=$(field_of a pid)
  restarts=$(field_of a restarts)
  status=$(field_of a status)
  pm_id1=$(field_of a pm_id)
  if [ "$pid1" != "$pid0" ] && [ "${restarts:-0}" -ge 1 ]; then
    fired=1
    [ "$status" = "online" ] || fail "the record left online after a cron restart: $status"
    [ "$pm_id1" = "$pm_id0" ] ||
      fail "a cron restart created a new app: pm_id $pm_id0 -> $pm_id1"
    break
  fi
  sleep 1
done
[ "$fired" = "1" ] ||
  fail "the pattern never fired in 20 s (pid still $pid0, restarts $(field_of a restarts))"
grep -q "restarted by cron_restart" "$PM3_HOME/pm3.log" ||
  fail "the restart happened but the daemon log does not name it"
echo "  fired: pid $pid0 -> $pid1, restarts $restarts, status $status, pm_id $pm_id1"

# 6. A manual restart keeps the pattern: it is part of the specification, not a one-shot flag.
"$PM3" restart a >/dev/null 2>&1 || fail "pm3 restart a failed"
wait_until 10000 status_is a online || fail "a did not come back after restart"
[ "$(field_of a cron_restart)" = "*/1 * * * *" ] ||
  fail "pm3 restart dropped cron_restart: '$(field_of a cron_restart)'"
echo "  pm3 restart: the pattern is still there"

# 7. And a dump carries it: kill keeps the list here, resurrect brings it back with the pattern.
"$PM3" kill >/dev/null 2>&1 || fail "kill failed"
sleep 0.5
"$PM3" resurrect >/dev/null 2>&1 || fail "resurrect failed"
wait_until 10000 status_is a online || fail "a did not come back after resurrect"
[ "$(field_of a cron_restart)" = "*/1 * * * *" ] ||
  fail "resurrect lost cron_restart: '$(field_of a cron_restart)'"
echo "  kill + resurrect: the pattern came back with the app"

# 8. The schedule keeps firing. Measured with a six-field `*/5 * * * * *`: the app restarted
#    exactly **once** and then sat at `restarts=1` forever — after a fire the next fire time was
#    cached as "nothing scheduled", which is a cache hit for the same pattern, and the only thing
#    that cleared it was the app being offline on a later pass, which a restart that finishes
#    within the same second never is. PM2 7.1.3 measured over the same 30s: 3, 5, 7 restarts.
"$PM3" start "$work/a.sh" --name many --cron-restart '*/2 * * * * *' >/dev/null 2>&1 ||
  fail "could not start many"
wait_until 20000 status_is many online || fail "many did not come online"
restarts_at_least_three() {
  local n
  n=$(field_of many restarts)
  [ -n "$n" ] && [ "$n" -ge 3 ]
}
wait_until 20000 restarts_at_least_three ||
  fail "the cron schedule fired $(field_of many restarts) time(s) and stopped — a schedule is not a one-shot"
fired=$(grep -c 'restarted by cron_restart' "$PM3_HOME/pm3.log" || true)
[ "${fired:-0}" -ge 3 ] || fail "only $fired cron restart line(s) in the daemon log"
echo "  a seconds-level pattern fires repeatedly: $(field_of many restarts) restarts, $fired log lines"

"$PM3" kill >/dev/null 2>&1 || true
sleep 0.5
echo "OK: cron_restart is refused when it cannot fire, never becomes the program's argv, and keeps" \
  "restarting the app in place while the pattern matches"
