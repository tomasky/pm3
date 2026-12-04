#!/usr/bin/env bash
#
# End-to-end check on `stop_exit_codes`: the exit an app makes on purpose.
#
# A listed code must not be restarted, an unlisted one must still be, and no list at
# all must list nothing — three cases, and each is the others' false pass. A test that
# only watches "listed is not restarted" passes against a supervisor that restarts
# nothing; only watching "unlisted is restarted" passes against one that ignores the
# list; and dropping the third lets zero be read as a listed code by accident.
#
# The status has to be right too, and that is the half that was wrong. Measured, an
# app that exited with its own listed code:
#
#     exit 0 listed:   restarts=0 unstable=0 status=errored
#
# — not restarted, so the list was read, and reported as a crash anyway. PM2 folds a
# listed code into `stopping` alongside "the user asked" and `autorestart = false`,
# and then sets `STOPPED_STATUS` (`lib/God.js:447`), because an exit the supervisor was
# told to accept is not a failure. `errored` is what alerts are built on, so a poller
# that finishes its work would page someone every time it did.
#
# Usage: scripts/test-stop-exit-codes.sh [path-to-pm3]

set -uo pipefail

cd "$(dirname "$0")/.." || exit 1

PM3=${1:-_build/native/release/build/cmd/pm3/pm3.exe}

work=$(mktemp -d)
export PM3_HOME="$work/home"
ok_app="$work/done-$$.sh"
bad_app="$work/fail-$$.sh"
# 0 is the code the user listed; 3 is the one they did not.
printf '#!/bin/sh\nsleep 0.3\nexit 0\n' >"$ok_app"
printf '#!/bin/sh\nsleep 0.3\nexit 3\n' >"$bad_app"
chmod +x "$ok_app" "$bad_app"

trap 'pkill -9 -f "God Daemon ($PM3_HOME)" 2>/dev/null || true; pkill -9 -f "$ok_app" 2>/dev/null || true; pkill -9 -f "$bad_app" 2>/dev/null || true; rm -rf "$work"' EXIT

# shellcheck source=scripts/lib.sh
. "$(dirname "$0")/lib.sh"

require_pm3
mkdir -p "$PM3_HOME"

fail() {
  echo "FAIL: $*" >&2
  echo "--- pm3.log tail ---" >&2
  tail -8 "$PM3_HOME/pm3.log" >&2 || true
  pkill -9 -f "God Daemon ($PM3_HOME)" 2>/dev/null || true
  exit 1
}

field() {
  "$PM3" list --json 2>/dev/null |
    python3 -c "
import json, sys
for a in json.load(sys.stdin):
    if a.get('name') == sys.argv[1]:
        print(a.get(sys.argv[2]))
        break
" "$1" "$2"
}

counts() {
  echo "restarts=$(field "$1" restarts) unstable=$(field "$1" unstable_restarts) status=$(field "$1" status)"
}

echo "stop_exit_codes in $PM3_HOME"

# 1. The listed code: not restarted, and reported as the stop it was.
"$PM3" start "$ok_app" --name listed --stop-exit-codes 0 --max-restarts 5 \
  >/dev/null 2>&1 || fail "could not start listed"
wait_for_status listed online || fail "listed did not come online"
sleep 4
echo "  exit 0 listed:   $(counts listed)"
r=$(field listed restarts)
[ "${r:-x}" = "0" ] ||
  fail "an exit with a listed code was restarted ${r:-?} time(s): the list is not read"
st=$(field listed status)
[ "$st" = "stopped" ] ||
  fail "an app that exited with a listed code is '$st'; PM2 reports an intentional exit as stopped, and alerts are built on errored"

# 2. A code that is not listed: still restarted.
"$PM3" start "$bad_app" --name unlisted --stop-exit-codes 0 --max-restarts 5 \
  >/dev/null 2>&1 || fail "could not start unlisted"
wait_for_status unlisted online || fail "unlisted did not come online"
sleep 4
echo "  exit 3 unlisted: $(counts unlisted)"
r=$(field unlisted restarts)
[ "${r:-0}" -gt 0 ] ||
  fail "an exit with a code NOT in the list was not restarted (restarts=${r:-0}): the list swallows every code"

# 3. No list at all: nothing is listed, so exit 0 is a crash like any other.
#
# The daemon has to be gone before its home is: `rm -rf` under a live daemon leaves it
# holding a directory that no longer exists, and the next start then fails for a reason
# that has nothing to do with what is being measured.
"$PM3" kill >/dev/null 2>&1 || true
wait_for_no_daemon || fail "pm3 kill left a daemon behind before the third case"
sleep 0.3
rm -rf "$PM3_HOME"
mkdir -p "$PM3_HOME"
"$PM3" start "$ok_app" --name nolist --max-restarts 5 >/dev/null 2>&1 ||
  fail "could not start nolist"
wait_for_status nolist online || fail "nolist did not come online"
sleep 3
r=$(field nolist restarts)
echo "  exit 0, no list: restarts=${r:-0}"
[ "${r:-0}" -gt 0 ] ||
  fail "an app with no stop_exit_codes was not restarted on exit 0 (restarts=${r:-0}): zero is being read as a listed code"

"$PM3" kill >/dev/null 2>&1 || true
wait_for_no_daemon || fail "pm3 kill left a daemon behind"

echo "OK: a listed code stops and is reported as stopped, an unlisted one is restarted, and an absent list lists nothing"
