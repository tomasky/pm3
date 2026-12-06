#!/usr/bin/env bash
#
# End-to-end check on what `pm3 start --out-file` says about a log path the user chose.
#
# A managed log is created `0600` by the daemon, and a symlink on it is removed. An
# `--out-file` is the user's own path and pm3 cannot make the same promise: measured, a file
# another user had already created `0666` in a world-writable directory was appended to
# unchanged, so the app's `SECRET_TOKEN=…` banner landed in a file every local user could read —
# and `pm3 start` said nothing but `started b (pm_id 1)`. The path stays the user's decision, so
# the daemon log says what it costs instead of taking the path over. Not the `pm3 start` output:
# PM2 says nothing at all here, and a line in the answer becomes a nag for someone who set a log
# path `0644` on purpose.
#
# Measured shapes and what each must say:
#
#   a fresh path in a world-writable dir   created `0600`, no warning (pm3's own promise holds)
#   a file another uid pre-created `0666`  warned, naming the uid
#   this user's own file, `0644`           warned, naming the mode and `chmod 600`
#   this user's own file, `0600`           no warning (nothing to say)
#
# The empty warning is half the check: a version that warns on every `--out-file` would pass the
# three cases above and be noise. The suite needs root and a second user for the foreign-owner
# case only; without them it runs the three that do not and says so.
#
# Usage: scripts/test-out-file-warnings.sh [path-to-pm3]

set -uo pipefail

cd "$(dirname "$0")/.." || exit 1

PM3=${1:-_build/native/release/build/cmd/pm3/pm3.exe}

work=$(mktemp -d)
export PM3_HOME="$work/home"
cleanup() {
  local d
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
  tail -6 "$PM3_HOME/pm3.log" 2>/dev/null >&2 || true
  exit 1
}

require_pm3
mkdir -p "$PM3_HOME" "$work/shared"
chmod 0700 "$PM3_HOME"
chmod 0777 "$work/shared"
printf '#!/bin/sh\necho "SECRET_TOKEN=abc123"\nsleep 300\n' >"$work/a.sh"
chmod 0755 "$work/a.sh"

# Start one app on `$1`, and answer the message the daemon sent back.
start_out() {
  "$PM3" start --out-file "$1" "$work/a.sh" --name "${2:-a}" 2>&1 | head -1
}

# 1. Fresh path: created `0600`, nothing to say.
msg=$(start_out "$work/shared/fresh.log" a)
sleep 2
[ "$(stat -c %a "$work/shared/fresh.log")" = "600" ] ||
  fail "a fresh --out-file was created $(stat -c %a "$work/shared/fresh.log"), not 0600"
echo "$msg" | grep -q 'warning' && fail "a fresh 0600 path produced a line in the start answer: $msg"
echo "  fresh path: created 0600, no warning"

# 2. This user's own file, 0644: warned, naming the mode.
"$PM3" kill >/dev/null 2>&1
sleep 1
printf 'x\n' >"$work/mine.log"
chmod 0644 "$work/mine.log"
msg=$(start_out "$work/mine.log" b)
echo "$msg" | grep -q 'warning' && fail "the start answer carries the warning: $msg"
grep -q '00644\|0644' "$PM3_HOME/pm3.log" || fail "a 0644 --out-file was not recorded on the daemon log"
grep -q 'chmod 600' "$PM3_HOME/pm3.log" || fail "the log does not say what to do"
echo "  own 0644 file: recorded on the daemon log, naming the mode and the remedy"

# 3. This user's own file, 0600: silent.
"$PM3" kill >/dev/null 2>&1
sleep 1
printf 'x\n' >"$work/quiet.log"
chmod 0600 "$work/quiet.log"
msg=$(start_out "$work/quiet.log" c)
echo "$msg" | grep -q 'warning' && fail "a 0600 file this user owns produced a line in the start answer: $msg"
echo "  own 0600 file: no warning"

# 4. A file another uid pre-created: warned, naming the uid. Needs root and a second user.
"$PM3" kill >/dev/null 2>&1
sleep 1
if [ "$(id -u)" -eq 0 ] && [ -n "$(getent passwd daemon 2>/dev/null)" ]; then
  printf 'attacker line\n' >"$work/shared/foreign.log"
  chown daemon:daemon "$work/shared/foreign.log"
  chmod 0666 "$work/shared/foreign.log"
  msg=$(start_out "$work/shared/foreign.log" d)
  echo "$msg" | grep -q 'warning' && fail "the start answer carries the warning: $msg"
  grep -q 'owned by uid' "$PM3_HOME/pm3.log" || fail "a file owned by another uid was not recorded on the daemon log"
  echo "  file owned by another uid: recorded on the daemon log, naming it"
else
  echo "  SKIP: a file owned by another uid needs root and a second user"
fi

# 5. A symlink on the path. The user's own is followed (their decision); another account's is
#    removed, because it is not. Measured before this, with `--out-file` in a world-writable
#    directory and a link planted by a second user, the app's output was appended into a
#    root-owned file of the attacker's choosing while the start answer only said the link would
#    be followed — `TARGET-ORIGINAL` grew a line.
"$PM3" kill >/dev/null 2>&1
sleep 1
printf 'OWN-TARGET\n' >"$work/own-target.log"
ln -sfn "$work/own-target.log" "$work/own-link.log"
msg=$(start_out "$work/own-link.log" e)
sleep 2
[ -L "$work/own-link.log" ] || fail "a symlink this user made was removed; it is their decision"
grep -q 'SECRET_TOKEN' "$work/own-target.log" || fail "a symlink this user made was not followed"
grep -q 'follows the link' "$PM3_HOME/pm3.log" || fail "the daemon log does not say the user's link is followed"
echo "  own symlink: kept and followed, and the daemon log says so"

"$PM3" kill >/dev/null 2>&1
sleep 1
if [ "$(id -u)" -eq 0 ] && [ -n "$(getent passwd daemon 2>/dev/null)" ]; then
  printf 'FOREIGN-TARGET\n' >"$work/foreign-target.log"
  chmod 0644 "$work/foreign-target.log"
  rm -f "$work/shared/planted.log"
  ln -sfn "$work/foreign-target.log" "$work/shared/planted.log"
  chown -h daemon:daemon "$work/shared/planted.log"
  msg=$(start_out "$work/shared/planted.log" f)
  sleep 2
  grep -q 'SECRET_TOKEN' "$work/foreign-target.log" &&
    fail "the app's output followed a symlink owned by another account"
  [ -L "$work/shared/planted.log" ] && fail "a symlink owned by another account was left in place"
  grep -q 'owned by uid' "$PM3_HOME/pm3.log" || fail "the daemon log does not name the link's owner"
  echo "  symlink owned by another account: removed, not followed, and named on the daemon log"
else
  echo "  SKIP: a symlink owned by another account needs root and a second user"
fi

"$PM3" kill >/dev/null 2>&1 || true
sleep 1
echo "OK: an --out-file that is not private is recorded on the daemon log, the start answer stays quiet, and a link another account planted is not followed"
