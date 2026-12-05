#!/usr/bin/env bash
#
# End-to-end check on the daemon refusing to serve from a state directory it cannot secure.
#
# Measured before this, and it was a real escalation:
#
#   PM3_HOME 0777, owned by root, pm3 run as `nobody` → the `chmod 0700` fails with EPERM and
#   the failure was swallowed by `catch { _ => () }`, so the daemon served from a
#   world-writable directory
#
#   a second user (`daemon`) then `rm`s `daemon.token` (allowed: 0777, no sticky bit), writes
#   its own token `0644`, and waits
#
#   the daemon dies or is restarted by its owner, and the next daemon **adopts** that token,
#   because the old check was "long enough to be one of ours"
#
#   now user `daemon` drives it: {"ok":true,"msg":"started evil (pm_id 1)"} — a script
#   running as `nobody` with another user's bytes in it
#
# Two refusals close it, and each is checked here on its own, because either one alone leaves
# a hole:
#
#   a state directory other users can write     → refused, naming the path and its mode
#   a token file that is not 0600 or not ours   → refused, naming the mode and the reason
#
# The second case is also a plain mistake (`chmod 644 daemon.token` by hand), so the check
# ends by fixing the mode and showing the same daemon serves again: a refusal that cannot be
# undone by the documented remedy is a wall, not a guard.
#
# Needs root (to run pm3 as another user) and the `nobody` user; skipped with a message
# otherwise, because pretending to have checked is worse than saying it was not.
#
# Usage: scripts/test-state-dir-refusal.sh [path-to-pm3]

set -uo pipefail

cd "$(dirname "$0")/.." || exit 1

PM3=${1:-_build/native/release/build/cmd/pm3/pm3.exe}

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

# shellcheck source=scripts/lib.sh
. "$(dirname "$0")/lib.sh"

fail() {
  echo "FAIL: $*" >&2
  echo "--- pm3.log tail ---" >&2
  tail -8 "$work/home/pm3.log" 2>/dev/null >&2 || true
  exit 1
}

require_pm3

if [ "$(id -u)" -ne 0 ]; then
  echo "SKIP: needs root to run pm3 as another user (this suite checks a directory the daemon's user cannot tighten)"
  exit 0
fi
passwd_line=$(getent passwd nobody 2>/dev/null | head -1)
[ -n "$passwd_line" ] || {
  echo "SKIP: no 'nobody' user on this box"
  exit 0
}
nogroup=$(id -gn nobody)

app="$work/a.sh"
printf '#!/bin/sh\nexec sleep 300\n' >"$app"
chmod 0755 "$app"

# 1. A world-writable state directory, owned by root, with pm3 run as `nobody`: the chmod
#    cannot succeed (not the owner) and the daemon has to refuse instead of serving.
chmod 0755 "$work"
mkdir -p "$work/home"
chown root:root "$work/home"
chmod 0777 "$work/home"
out=$(su -s /bin/sh nobody -c "PM3_HOME=$work/home $PM3 start $app --name a" 2>&1)
rc=$?
sleep 1
grep -q 'refusing to serve' "$work/home/pm3.log" 2>/dev/null ||
  fail "a 0777 state directory was served from silently (client said: $(echo "$out" | head -1))"
grep -q '0777' "$work/home/pm3.log" ||
  fail "the refusal does not name the mode it found: $(grep 'refusing' "$work/home/pm3.log" | tail -1)"
[ "$rc" -ne 0 ] || fail "pm3 start exited 0 although the daemon refused to serve"
echo "  0777 home: refused, and the log names the path and mode"
if compgen -G "$work/home/daemon.port" >/dev/null; then
  fail "the refusal left daemon.port behind, so clients chase a socket nobody listens on"
fi

# The refusal has to be about the directory, not the app: a private home in the same place
# serves fine, which is the control for everything above.
rm -rf "${work:?}/home"
mkdir -p "$work/home"
chown "nobody:$nogroup" "$work/home"
chmod 0700 "$work/home"
su -s /bin/sh nobody -c "PM3_HOME=$work/home $PM3 start $app --name a" >/dev/null 2>&1 ||
  fail "a 0700 home owned by the daemon's user was refused"
sleep 1
[ -f "$work/home/daemon.token" ] || fail "a 0700 home produced no daemon.token"
echo "  0700 home owned by the daemon's user: serves"
su -s /bin/sh nobody -c "PM3_HOME=$work/home $PM3 kill" >/dev/null 2>&1
sleep 1

# 2. A token file readable by everyone, in an otherwise private home — the shape a
#    world-writable directory let another user plant, and also a plain `chmod 644` mistake.
chmod 0600 "$work/home/daemon.token" 2>/dev/null ||
  fail "no token to chmod: the control above did not run"
chmod 0644 "$work/home/daemon.token"
out=$(su -s /bin/sh nobody -c "PM3_HOME=$work/home $PM3 start $app --name a" 2>&1)
rc=$?
sleep 1
grep -q 'not 0600' "$work/home/pm3.log" 2>/dev/null ||
  fail "a 0644 token file was adopted silently (client said: $(echo "$out" | head -1))"
[ "$rc" -ne 0 ] || fail "pm3 start exited 0 with a 0644 token file"
echo "  0644 token: refused, and the log says a 0644 token is one another user may know"

# 3. The documented remedy works: fix the mode and the same home serves again.
chmod 0600 "$work/home/daemon.token"
su -s /bin/sh nobody -c "PM3_HOME=$work/home $PM3 start $app --name a" >/dev/null 2>&1 ||
  fail "after chmod 0600 the daemon still refuses: the refusal is a wall, not a guard"
sleep 1
online=$(su -s /bin/sh nobody -c "PM3_HOME=$work/home $PM3 list --json" 2>/dev/null |
  python3 -c 'import json,sys; print(sum(1 for x in json.load(sys.stdin) if x["status"] == "online"))' 2>/dev/null)
[ "$online" = "1" ] || fail "after chmod 0600 there is no online app (list said $online)"
echo "  chmod 0600: serves again with 1 app online"

su -s /bin/sh nobody -c "PM3_HOME=$work/home $PM3 kill" >/dev/null 2>&1 || true
sleep 1
pkill -9 -f "$work/home" 2>/dev/null || true
echo "OK: an unsecurable state directory and a shared token file are refusals, and fixing the mode is enough"
