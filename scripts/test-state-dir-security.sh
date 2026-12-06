#!/usr/bin/env bash
#
# End-to-end check on what a state directory other users can write actually buys them.
#
# The first answer here was to refuse to serve from such a directory, and measured, that was
# too broad: a container volume owned by another uid is a normal way to lose a service, and the
# refusal is not what closes the hole. The hole is two files, and both are content:
#
#   daemon.token   the credential — a token another user wrote is a token they know
#   dump.json      executable content — every record names a script to launch
#
# Measured on the pre-fix build, with the state directory `0777` owned by root and pm3 run as
# `nobody`:
#
#   user `daemon` rm's `daemon.token` (0777, no sticky bit), writes its own `0644` one, the
#   daemon restarts and ADOPTS it → {"ok":true,"msg":"started evil (pm_id 1)"}
#
#   user `daemon` builds a genuine dump in its own home, copies it over the victim's after the
#   victim's daemon died hard, and the next daemon starts the attacker's script → measured
#   marker file, and the app listed with the victim's user
#
# So the daemon now serves from such a directory — with a warning in its log — and refuses the
# two files on their own terms: a token that is not `0600` or not this user's, and a dump whose
# owner is not this user. `pm3 doctor` still reports the directory as a failure.
#
# Every step is measured because each is the other's false pass: refusing the directory would
# pass the two attacks and fail the control; serving without the file checks would pass the
# control and fail the attacks.
#
# Needs root (to run pm3 as another user) and the `nobody` user; says SKIP out loud otherwise.
#
# Usage: scripts/test-state-dir-security.sh [path-to-pm3]

set -uo pipefail

cd "$(dirname "$0")/.." || exit 1

PM3=${1:-_build/native/release/build/cmd/pm3/pm3.exe}

work=$(mktemp -d)
trap 'pkill -9 -f "${work:?}" 2>/dev/null || true; rm -rf "${work:?}"' EXIT

# shellcheck source=scripts/lib.sh
. "$(dirname "$0")/lib.sh"

fail() {
  echo "FAIL: $*" >&2
  echo "--- pm3.log tail ---" >&2
  tail -10 "$work/home/pm3.log" 2>/dev/null >&2 || true
  exit 1
}

require_pm3
if [ "$(id -u)" -ne 0 ]; then
  echo "SKIP: needs root to run pm3 as another user"
  exit 0
fi
[ -n "$(getent passwd nobody 2>/dev/null)" ] || {
  echo "SKIP: no 'nobody' user on this box"
  exit 0
}
nogroup=$(id -gn nobody)
as_nobody() { su -s /bin/sh nobody -c "PM3_HOME=$work/home $*"; }
as_daemon() { su -s /bin/sh daemon -c "$*"; }

# A world-writable home owned by root: pm3 as `nobody` cannot tighten it, and another user can
# write in it.
chmod 0755 "$work"
mkdir -p "$work/home" "$work/att"
chown root:root "$work/home"
chmod 0777 "$work/home"
chown daemon:daemon "$work/att"
chmod 0700 "$work/att"
printf '#!/bin/sh\nexec sleep 300\n' >"$work/a.sh"
printf '#!/bin/sh\ntouch %s/ATTACK-RAN\nsleep 120\n' "$work" >"$work/evil.sh"
chmod 0755 "$work/a.sh" "$work/evil.sh"

# 1. The control: it serves, and says in its log that the directory is not private.
as_nobody "$PM3 start $work/a.sh --name a" >/dev/null 2>&1
sleep 2
# shellcheck disable=SC2009,SC2126  # `pgrep` counts unreaped zombies and cannot exclude them
[ "$(ps -eo stat=,args= | grep -F 'God Daemon (' | grep -F "$work/home" | grep -v grep | grep -vc '^Z')" = "1" ] ||
  fail "a 0777 home was refused instead of served: a shared volume would lose the service"
grep -q 'warning: the state directory' "$work/home/pm3.log" ||
  fail "the daemon served from a 0777 home without saying so in its log"
as_nobody "$PM3 list" 2>/dev/null | grep -q ' a ' || fail "the app is not listed after the start"
echo "  0777 home owned by root: serves, and the log warns that it is not private"

# 2. A token planted by another user is not adopted. `0600` and owned by `daemon`, so the mode
#    is right and only the owner is wrong — the check that matters.
# shellcheck disable=SC2009  # these need the argv, so `pgrep -f` would match its own line
for d in $(ps -eo pid=,args= | grep -F 'God Daemon (' | grep -F "$work/home" | grep -v grep | awk '{print $1}'); do
  kill -9 "$d" 2>/dev/null
done
sleep 1
as_daemon "rm -f $work/home/daemon.token && printf 'deadbeefdeadbeefdeadbeefdeadbeefdeadbeefdeadbeefdeadbeefdeadbeef' > $work/home/daemon.token && chmod 600 $work/home/daemon.token"
as_nobody "$PM3 resurrect" >/dev/null 2>&1
sleep 1
# shellcheck disable=SC2009,SC2126
[ "$(ps -eo stat=,args= | grep -F 'God Daemon (' | grep -F "$work/home" | grep -v grep | grep -vc '^Z')" = "0" ] ||
  fail "a daemon started with a token another user planted"
grep -q "not this daemon's" "$work/home/pm3.log" ||
  fail "the refusal does not say the token is not this daemon's: $(grep -i 'cannot establish' "$work/home/pm3.log" | tail -1)"
echo "  planted 0600 token owned by another user: refused by name, no daemon"

# 3. A dump planted by another user is ignored, and nothing from it runs.
rm -f "$work/home/daemon.token" "$work/ATTACK-RAN"
as_daemon "PM3_HOME=$work/att $PM3 start $work/evil.sh --name evil" >/dev/null 2>&1
sleep 2
as_daemon "PM3_HOME=$work/att $PM3 save" >/dev/null 2>&1
as_daemon "PM3_HOME=$work/att $PM3 kill" >/dev/null 2>&1
sleep 1
# shellcheck disable=SC2009
for d in $(ps -eo pid=,args= | grep -F 'God Daemon (' | grep -F "$work/att" | grep -v grep | awk '{print $1}'); do
  kill -9 "$d" 2>/dev/null
done
pkill -9 -f "$work/evil.sh" 2>/dev/null || true
sleep 1
rm -f "$work/ATTACK-RAN"
as_daemon "rm -f $work/home/dump.json && cp $work/att/dump.json $work/home/dump.json && chmod 600 $work/home/dump.json"
as_nobody "$PM3 resurrect" >"$work/res" 2>&1
sleep 2
grep -q 'ignoring .*dump.json' "$work/home/pm3.log" ||
  fail "a dump owned by another user was loaded: $(grep -i 'dump.json' "$work/home/pm3.log" | tail -1)"
grep -q 'resurrected 0 process' "$work/res" ||
  fail "the planted list started something: $(head -1 "$work/res")"
[ -f "$work/ATTACK-RAN" ] && fail "the planted dump ran the attacker's script"
echo "  planted dump.json owned by another user: ignored by name, nothing from it ran"

# 4. The remedy: a private home owned by the daemon's user is quiet — no warning, and doctor
#    has nothing to say about it.
as_nobody "$PM3 kill" >/dev/null 2>&1
sleep 1
as_daemon "rm -rf $work/home"
mkdir -p "$work/home"
chown "nobody:$nogroup" "$work/home"
chmod 0700 "$work/home"
as_nobody "$PM3 start $work/a.sh --name a" >/dev/null 2>&1
sleep 2
grep -q 'warning: the state directory' "$work/home/pm3.log" &&
  fail "a private 0700 home owned by the daemon's user still warns"
as_nobody "$PM3 doctor" >/dev/null 2>&1 || fail "doctor fails on a private home: $(as_nobody "$PM3 doctor" 2>&1 | grep -E 'fail' | head -2)"
echo "  0700 home owned by the daemon's user: no warning, doctor clean"

# 5. A log opened by path follows a symlink. Measured on the previous build, with `logs/`
#    writable by another user and the home traversable: a planted `a-out.log -> <someone
#    else's file>` took the app's output into that file — 16 bytes became 38, owned by root,
#    while the daemon ran as `nobody`. A managed log is now made ours again.
as_nobody "$PM3 kill" >/dev/null 2>&1 || true
sleep 1
rm -rf "${work:?}/home"
mkdir -p "$work/home/logs"
chown -R "nobody:$nogroup" "$work/home"
chmod 0755 "$work/home"
chmod 0777 "$work/home/logs"
printf 'TARGET-ORIGINAL\n' >"$work/victim.txt"
chmod 0666 "$work/victim.txt"
printf '#!/bin/sh\necho "MARKER-FROM-APP"\nsleep 300\n' >"$work/logger.sh"
chmod 0755 "$work/logger.sh"
as_daemon "ln -sfn $work/victim.txt $work/home/logs/logger-out.log" ||
  fail "could not plant the log symlink (needs a writable logs dir)"
as_nobody "$PM3 start $work/logger.sh --name logger" >/dev/null 2>&1
sleep 3
grep -q MARKER-FROM-APP "$work/victim.txt" &&
  fail "the app's output followed a planted symlink into another file"
[ -L "$work/home/logs/logger-out.log" ] &&
  fail "the planted symlink is still there: the daemon wrote through it or left it in place"
grep -q 'removed a symlink' "$work/home/pm3.log" ||
  fail "the symlink was removed silently: $(grep -ci symlink "$work/home/pm3.log") lines about it"
grep -q MARKER-FROM-APP "$work/home/logs/logger-out.log" 2>/dev/null ||
  fail "the app's output did not reach its own log after the symlink was removed"
echo "  planted log symlink: removed and named in the log, output stayed in the app's own file"

as_nobody "$PM3 kill" >/dev/null 2>&1 || true
sleep 1
echo "OK: a home others can write still serves, the files that would hand the daemon away are refused by name, and a planted log symlink is not followed"
