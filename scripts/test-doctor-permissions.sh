#!/usr/bin/env bash
#
# End-to-end check on `pm3 doctor` noticing that a running daemon's state directory or token
# file has been loosened *after* it started.
#
# The daemon checks both at startup and refuses an insecure home (measured elsewhere: a 0777
# home with pm3 run as `nobody` allowed another user to replace `daemon.token` and drive the
# daemon). A daemon that is already running is not re-checking — so the drift is invisible
# unless `doctor` looks, and measured, it did not:
#
#   chmod 0777 home; chmod 0644 daemon.token, daemon running
#   pm3 doctor → "daemon.token  ok  present", "state dir  ok  writable", exit 0
#
# Now:
#
#   pm3 doctor         → both rows `fail`, naming 0644 / 0777 and the remedy, exit 1
#   pm3 doctor --fix   → chmod 0700 and 0600 before asking, so the table it prints is the
#                        repaired state, and it exits 0
#
# `--fix` must not restart anything: the point is to leave the running daemon alone while
# putting its credential back, so the suite checks the daemon pid and the app afterwards.
#
# Usage: scripts/test-doctor-permissions.sh [path-to-pm3]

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
  echo "--- shopt ---" >&2
  stat -c '  %n  mode=%a owner=%U' "$PM3_HOME" "$PM3_HOME/daemon.token" 2>/dev/null >&2 || true
  echo "--- doctor ---" >&2
  "$PM3" doctor 2>&1 | sed 's/^/  /' >&2 || true
  exit 1
}

require_pm3
mkdir -p "$PM3_HOME"
chmod 0700 "$PM3_HOME"
printf '#!/bin/sh\nexec sleep 300\n' >"$work/a.sh"
chmod 0755 "$work/a.sh"

"$PM3" start "$work/a.sh" --name a >/dev/null 2>&1 || fail "could not start a"
wait_until 10000 status_is a online || fail "a did not come online"
dpid=$(cat "$PM3_HOME/daemon.pid")

# 1. The control: a healthy home is `ok` and exits 0, with the modes in the detail so a user
#    can see what "ok" means.
"$PM3" doctor >"$work/ok" 2>&1
rc=$?
[ "$rc" -eq 0 ] || fail "doctor exited $rc on a healthy home: $(grep -E 'fail|warn' "$work/ok" | head -2)"
grep -q '00600\|0600' "$work/ok" || fail "the token row does not name its mode on a healthy home"
grep -q '00700\|0700' "$work/ok" || fail "the state dir row does not name its mode on a healthy home"
echo "  healthy home: exit 0, both rows name their mode"

# 2. Loosen both while the daemon runs — the drift the startup checks cannot see.
chmod 0777 "$PM3_HOME"
chmod 0644 "$PM3_HOME/daemon.token"
"$PM3" doctor >"$work/bad" 2>&1
rc=$?
[ "$rc" -ne 0 ] || fail "doctor exited 0 with a 0777 home and a 0644 token"
grep -q '0644' "$work/bad" || fail "the token row does not report 0644: $(grep 'daemon.token' "$work/bad" | head -1)"
grep -q '0777' "$work/bad" || fail "the state dir row does not report 0777: $(grep 'state dir' "$work/bad" | head -1)"
"$PM3" doctor --json >"$work/bad.json" 2>/dev/null
python3 - "$work/bad.json" <<'PY' || fail "doctor --json does not report both rows as failures"
import json, sys
rows = {r["check"]: r["state"] for r in json.load(open(sys.argv[1]))}
for name in ("daemon.token", "state dir"):
    assert rows.get(name) == "fail", f"{name}: {rows.get(name)}"
PY
echo "  loosened while running: doctor exits $rc and both rows say fail (json too)"

# 3. `--fix` puts the modes back and leaves the daemon and the app alone.
"$PM3" doctor --fix >"$work/fixed" 2>&1
rc=$?
[ "$rc" -eq 0 ] || fail "doctor --fix exited $rc after repairing: $(grep -E 'fail' "$work/fixed" | head -2)"
[ "$(stat -c %a "$PM3_HOME")" = "700" ] || fail "after --fix the home is $(stat -c %a "$PM3_HOME"), not 700"
[ "$(stat -c %a "$PM3_HOME/daemon.token")" = "600" ] ||
  fail "after --fix the token is $(stat -c %a "$PM3_HOME/daemon.token"), not 600"
[ "$(cat "$PM3_HOME/daemon.pid")" = "$dpid" ] || fail "doctor --fix restarted the daemon; it was supposed to leave it alone"
[ -d "/proc/$dpid" ] || fail "the daemon died during --fix"
wait_until 10000 status_is a online || fail "the app is not online after --fix"
echo "  --fix: modes back to 0700/0600, same daemon pid $dpid, app still online"

# 4. And it is really fixed: asking again is a clean report, not a repaired-looking one.
"$PM3" doctor >"$work/again" 2>&1 || fail "doctor still fails after --fix: $(grep -E 'fail' "$work/again" | head -2)"
echo "  doctor after --fix: exit 0"

"$PM3" kill >/dev/null 2>&1 || true
echo "OK: doctor reports a loosened state directory and token while the daemon runs, and --fix restores the modes without touching it"
