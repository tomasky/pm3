#!/usr/bin/env bash
#
# The lifecycle commands used to drop everything after the first argument.
#
# Measured before this:
#
#     pm3 restart a --cron-restart '*/1 * * * *'   -> exit 0, "restarted 1 process(es)",
#                                                    and cron_restart stayed empty
#     pm3 restart a --bogus-option                 -> exit 0, "restarted 1 process(es)"
#     pm3 stop a extra-junk                        -> exit 0, "stopped 1 process(es)",
#                                                    extra-junk mentioned nowhere
#
# `cmd_lifecycle` read `args[0]` and discarded the rest, so a setting change looked
# applied, a typo looked like a setting, and a stray target looked like it had been
# acted on. PM2 7.1.3 measured first, because these are the behaviours to copy:
#
#     pm2 restart a --cron-restart '*/5 * * * *'  -> exit 0, pm2_env.cron_restart updated
#     pm2 restart a --max-memory-restart 100M     -> exit 0, pm2_env.max_memory_restart 104857600
#     pm2 restart a --bogus-option                -> exit 1, error: unknown option `--bogus-option'
#     pm2 stop a extra-junk                       -> a stopped, exit 1,
#                                                    "Process or Namespace extra-junk not found"
#     pm2 restart a b                             -> a restarted, exit 1, "… b not found"
#
# What this checks:
#
#   1. an option is applied          cron_restart and max_memory_restart change
#   2. an unknown option fails       exit 1, named, nothing restarted
#   3. an invalid value fails first  exit 1, the app keeps its pid and its old pattern
#   4. a missing target is named     the found ones are acted on, exit 1
#   5. a target named twice is once  `pm3 restart a 0` restarts one app
#   6. a plain restart still works   the control: options did not break the old path
#
# Usage: scripts/test-lifecycle-options.sh [path-to-pm3]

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
printf '#!/bin/sh\nexec sleep 300\n' >"$work/a.sh"
chmod 0755 "$work/a.sh"
"$PM3" start "$work/a.sh" --name a >/dev/null 2>&1 || fail "could not start a"
wait_until 10000 status_is a online || fail "a did not come online"

# 1. An option on restart is applied to the record, not dropped.
pid_before=$(field_of a pid)
"$PM3" restart a --cron-restart '*/1 * * * *' >/dev/null 2>&1 ||
  fail "restart with --cron-restart failed"
[ "$(field_of a cron_restart)" = "*/1 * * * *" ] ||
  fail "cron_restart was not applied: '$(field_of a cron_restart)'"
"$PM3" restart a --max-memory-restart 100M >/dev/null 2>&1 ||
  fail "restart with --max-memory-restart failed"
[ "$(field_of a max_memory_restart)" = "104857600" ] ||
  fail "max_memory_restart was not applied: '$(field_of a max_memory_restart)'"
echo "  restart --cron-restart / --max-memory-restart: applied to the record"

# 2. An unknown option is a failure, named, and nothing is restarted.
pid_before=$(field_of a pid)
out=$("$PM3" restart a --bogus-option 2>&1)
rc=$?
[ "$rc" -ne 0 ] || fail "an unknown option exited 0: $(echo "$out" | head -1)"
echo "$out" | grep -q "unknown option" ||
  fail "the refusal does not name the option: $(echo "$out" | head -1)"
[ "$(field_of a pid)" = "$pid_before" ] ||
  fail "the app was restarted despite the refused option"
echo "  unknown option: exit 1, named, nothing restarted"

# 2b. And `stop` has no options at all, so any option there is unknown: measured,
# `pm2 stop a --bogus-option` exits 1 the same way.
out=$("$PM3" stop a --bogus-option 2>&1)
rc=$?
[ "$rc" -ne 0 ] || fail "pm3 stop accepted an option: $(echo "$out" | head -1)"
[ "$(field_of a status)" = "online" ] ||
  fail "pm3 stop refused the option but stopped the app anyway"
echo "  stop --bogus-option: exit 1, app untouched"

# 3. A value that cannot work is refused before anything stops.
out=$("$PM3" restart a --cron-restart 'not a cron' 2>&1)
rc=$?
[ "$rc" -ne 0 ] || fail "an invalid cron pattern was accepted at restart"
[ "$(field_of a pid)" = "$pid_before" ] ||
  fail "an invalid pattern cost a restart: the pid changed"
[ "$(field_of a cron_restart)" = "*/1 * * * *" ] ||
  fail "an invalid pattern replaced the old one: '$(field_of a cron_restart)'"
echo "  invalid pattern: exit 1, pid kept, old pattern kept"

# 4. A target that does not exist is named, after the found ones were acted on.
out=$("$PM3" stop a extra-junk 2>&1)
rc=$?
[ "$rc" -ne 0 ] || fail "a missing target exited 0: $(echo "$out" | head -1)"
echo "$out" | grep -q "extra-junk" ||
  fail "the missing target is not named: $(echo "$out" | head -1)"
wait_until 10000 status_is a stopped || fail "a was not stopped"
echo "  missing target: a stopped, exit 1, 'extra-junk' named"

# 5. Naming the same app twice is one restart, not two.
"$PM3" start a >/dev/null 2>&1 || fail "could not start a again"
wait_until 10000 status_is a online || fail "a did not come back"
out=$("$PM3" restart a 0 2>&1)
rc=$?
[ "$rc" -eq 0 ] || fail "restart a 0 failed: $(echo "$out" | head -1)"
echo "$out" | grep -q "restarted 1 process(es)" ||
  fail "two names for one app restarted more than one: $(echo "$out" | head -1)"
echo "  'restart a 0': one process, exit 0"

# 6. The control: a plain restart still works and keeps the pattern.
"$PM3" restart a >/dev/null 2>&1 || fail "plain restart failed"
wait_until 10000 status_is a online || fail "a did not come back after a plain restart"
[ "$(field_of a cron_restart)" = "*/1 * * * *" ] ||
  fail "a plain restart dropped cron_restart"
echo "  plain restart: still works, pattern kept"

# 7. `--env` merges into what the app already has. Measured, `pm3 restart e --env A=9` answered
#    `restarted 1 process(es)` and left the app with `A` only: `B=2` from its `start` was gone,
#    silently. The flag says "set an environment variable", and a service that loses half its
#    configuration restarts into a state nobody asked for.
# The path is baked in: reading it from the app's environment would hide the bug under test,
# because the variable that names the path is one of the ones a replace would drop.
cat >"$work/showenv.sh" <<EOS
#!/bin/sh
env | grep -E '^[AB]=' | sort >"$work/seen.\$\$"
exec sleep 300
EOS
chmod 755 "$work/showenv.sh"
seen() { cat "$work"/seen.* 2>/dev/null | sort | tr '\n' ' '; }
# A function, not `test -n "$(seen)"`: the substitution in an argument is expanded once, before
# `wait_until` polls, so the check would look at the empty string for fifteen seconds.
env_written() { [ -n "$(seen)" ]; }
"$PM3" start "$work/showenv.sh" --name e --env A=1 --env B=2 >/dev/null 2>&1 ||
  fail "could not start e"
wait_until 15000 env_written || fail "e did not write its environment"
grep -q '^A=1$' "$work"/seen.* || fail "the first start did not see A=1"
rm -f "$work"/seen.*
"$PM3" restart e --env A=9 >/dev/null 2>&1 || fail "could not restart e with --env"
wait_until 15000 env_written || fail "e did not write its environment after the restart"
grep -q '^A=9$' "$work"/seen.* || fail "the restart did not apply A=9: $(seen)"
grep -q '^B=2$' "$work"/seen.* ||
  fail "--env at restart dropped a variable the app already had: $(seen)"
echo "  restart --env A=9: the app runs with A=9 and B=2"

# 8. The rest of `--env`'s contract, pinned so a later change cannot make it mean something else:
#    an empty value sets an empty string (it does not delete the variable), a word without `=`
#    is refused, and the only way to drop a variable is a new record — `delete` then `start`.
# Before the restart, not after: the restarted app can write its file before the `rm` runs, and
# the check would then wait for something it had just deleted.
rm -f "$work"/seen.*
"$PM3" restart e --env B= >/dev/null 2>&1 || fail "restart --env B= failed"
wait_until 15000 env_written || fail "e did not write its environment after --env B="
grep -q '^B=$' "$work"/seen.* ||
  fail "--env B= did not set an empty value: $(seen)"
grep -q '^A=9$' "$work"/seen.* || fail "--env B= disturbed A: $(seen)"
echo "  --env B= sets an empty value and keeps the rest"

out=$("$PM3" restart e --env NOEQUALS 2>&1)
rc=$?
[ "$rc" -eq 1 ] || fail "a --env without '=' exited $rc (wanted 1)"
echo "$out" | grep -q "expects KEY=VALUE" ||
  fail "a --env without '=' was not explained: $(echo "$out" | head -1)"
echo "  --env without '=' is refused with its reason"

"$PM3" delete e >/dev/null 2>&1 || fail "could not delete e"
rm -f "$work"/seen.*
"$PM3" start "$work/showenv.sh" --name e --env A=1 >/dev/null 2>&1 || fail "could not restart e fresh"
wait_until 15000 env_written || fail "the fresh e did not write its environment"
grep -q '^B=' "$work"/seen.* && fail "a fresh record still carried B: $(seen)"
grep -q '^A=1$' "$work"/seen.* || fail "the fresh record lost A=1: $(seen)"
echo "  dropping a variable: delete then start, and B is gone"

"$PM3" kill >/dev/null 2>&1 || true
sleep 0.5
echo "OK: restart applies its options, --env merges, and an unknown option or target is a failure" \
  "instead of a success"
