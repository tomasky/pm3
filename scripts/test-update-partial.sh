#!/usr/bin/env bash
#
# End-to-end check on `pm3 update`: the daemon is replaced, and the report says whether the
# apps actually came back.
#
# `update` is `save` → `kill` → rotate the token → start a daemon → `resurrect`. Every app is
# already stopped at the moment the last step runs, so this is the one command where a quiet
# failure costs the whole list. Measured before the resurrect fix, with one script deleted:
# `resurrect` answered `resurrected 4 process(es)` for four that came up and exited **0**, so
# `update` printed `>>>>>>>>>> pm3 updated` and exited 0 with an app gone.
#
# Measured now, 5 apps with `a3.sh` deleted before the update:
#
#   exit=1
#   pm3: resurrected 4 process(es); could not start a3: Script not found: …
#   5 records, 4 online, 4 live
#   a3: status=stopped desired=online restarts=0
#   "pm3 updated" printed 0 times
#
# and the happy path: exit 0, daemon pid **changed**, token **rotated** (a leaked token is
# dead after an update), 5 of 5 back, `pm3 update` printing `resurrected 5 process(es)` and
# `>>>>>>>>>> pm3 updated`.
#
# What each half is for:
#
#   exit status and the "pm3 updated" line — the operator's only signal, and a script's
#   the daemon really was replaced          — an update that keeps the old daemon is not one
#   the token really was rotated            — the security reason `update` exists at all
#   the apps came back                      — the thing the update is *for*
#
# Usage: scripts/test-update-partial.sh [path-to-pm3]

set -uo pipefail

cd "$(dirname "$0")/.." || exit 1

PM3=${1:-_build/native/release/build/cmd/pm3/pm3.exe}

work=$(mktemp -d)
export PM3_HOME="$work/home"
# Kill the daemon by pid, read from `/proc` by `lib.sh` (`pgrep -f "God Daemon ($PM3_HOME)"`
# matches nothing: the parentheses are a regex group — measured).
cleanup() {
  local d
  for d in $(daemon_pids); do
    kill -9 "$d" 2>/dev/null || true
  done
  pkill -9 -f "^probe-a" 2>/dev/null || true
  rm -rf "$work"
}
trap cleanup EXIT

# shellcheck source=scripts/lib.sh
. "$(dirname "$0")/lib.sh"

fail() {
  echo "FAIL: $*" >&2
  echo "  daemons for this home: $(daemon_pids)" >&2
  echo "--- pm3.log tail ---" >&2
  tail -8 "$PM3_HOME/pm3.log" >&2 || true
  exit 1
}

# `wait_until` runs a command repeatedly, so the predicate is a function: `[ "$(…)" = 0 ]`
# passed as arguments is evaluated once, before the wait starts.
no_daemon_left() { [ "$(daemon_count_exact)" = "0" ]; }

online_count() {
  "$PM3" list --json >"$work/table.json" 2>/dev/null || return 1
  python3 -c 'import json,sys; print(sum(1 for x in json.load(open(sys.argv[1])) if x["status"] == "online"))' "$work/table.json"
}

# `status=online` iff its pid is alive, for every record.
online_matches_proc() {
  "$PM3" list --json >"$work/table.json" 2>/dev/null || return 1
  python3 - "$work/table.json" <<'PY'
import json, os, sys
for a in json.load(open(sys.argv[1])):
    if a["status"] not in ("online", "stopped", "errored"):
        sys.exit(1)
    alive = bool(a["pid"]) and os.path.isdir("/proc/%d" % a["pid"])
    if (a["status"] == "online") != alive:
        sys.exit(1)
PY
}

field_of_app() {
  python3 -c '
import json, sys
for a in json.load(open(sys.argv[1])):
    if a["name"] == sys.argv[2]:
        print(a[sys.argv[3]])
        break
' "$work/table.json" "$1" "$2"
}

require_pm3
mkdir -p "$PM3_HOME"

start_apps() {
  local k
  for k in $(seq 1 5); do
    printf '#!/bin/bash\nexec -a "probe-a%s" sleep 300\n' "$k" >"$work/a$k.sh"
    chmod +x "$work/a$k.sh"
    "$PM3" start "$work/a$k.sh" --name "a$k" >/dev/null 2>&1 || fail "could not start a$k"
  done
  wait_until 15000 online_matches_proc || fail "the 5 apps never settled online"
  [ "$(online_count)" = "5" ] || fail "$(online_count) of 5 online before the update"
}

# 1. The happy path: the daemon is replaced and everything comes back.
start_apps
pid_before=$(cat "$PM3_HOME/daemon.pid")
token_before=$(sha256sum "$PM3_HOME/daemon.token" | cut -c1-16)
pids_before=$("$PM3" list --json 2>/dev/null | python3 -c 'import json,sys; print(",".join(str(x["pid"]) for x in json.load(sys.stdin)))')

"$PM3" update >"$work/out1" 2>&1
rc=$?
echo "  happy path: exit=$rc, $(grep -c 'pm3 updated' "$work/out1") 'pm3 updated' line(s)"
[ "$rc" -eq 0 ] || fail "update exited $rc with nothing missing: $(grep -v '^[│├└┌]' "$work/out1" | tail -2)"
grep -q 'pm3 updated' "$work/out1" || fail "update did not print 'pm3 updated'"

pid_after=$(cat "$PM3_HOME/daemon.pid")
[ "$pid_before" != "$pid_after" ] ||
  fail "the daemon pid did not change ($pid_before): an update that keeps the old daemon is not one"
token_after=$(sha256sum "$PM3_HOME/daemon.token" | cut -c1-16)
[ "$token_before" != "$token_after" ] ||
  fail "the token was not rotated: update is where a leaked token is supposed to die"

wait_until 20000 online_matches_proc || fail "the table does not match /proc after the update"
[ "$(online_count)" = "5" ] || fail "$(online_count) of 5 online after the update"
pids_after=$("$PM3" list --json 2>/dev/null | python3 -c 'import json,sys; print(",".join(str(x["pid"]) for x in json.load(sys.stdin)))')
[ "$pids_before" != "$pids_after" ] || fail "the apps kept their pids across an update: they were not restarted"

# 2. One script gone: the daemon is still replaced, the report has to say the list is not.
rm -f "$work/a3.sh"
"$PM3" update >"$work/out2" 2>&1
rc=$?
echo "  a3.sh deleted: exit=$rc, $(grep -c 'pm3 updated' "$work/out2") 'pm3 updated' line(s), $(grep -c 'a3' "$work/out2") mention(s) of a3"
[ "$rc" -ne 0 ] ||
  fail "update exited 0 with a3 gone: the list is not back and the report says it is"
grep -q 'pm3 updated' "$work/out2" &&
  fail "update printed 'pm3 updated' while a3 could not start"
grep -q 'a3' "$work/out2" || fail "the report does not name a3: $(grep -v '^[│├└┌]' "$work/out2" | tail -2)"

wait_until 20000 online_matches_proc || fail "the table does not match /proc after the partial update"
online=$(online_count)
echo "  $online of 5 online; a3 is $(field_of_app a3 status)"
[ "$online" = "4" ] || fail "$online of 5 online: a missing script took others with it"
[ "$(field_of_app a3 restarts)" = "0" ] || fail "a3 was launched $(field_of_app a3 restarts) times against a script that is not there"

# 3. The control: the script comes back, so the same command has to succeed again.
printf '#!/bin/bash\nexec -a "probe-a3" sleep 300\n' >"$work/a3.sh"
chmod +x "$work/a3.sh"
"$PM3" update >"$work/out3" 2>&1
rc=$?
echo "  a3.sh back: exit=$rc"
[ "$rc" -eq 0 ] || fail "update exited $rc with everything present: $(grep -v '^[│├└┌]' "$work/out3" | tail -2)"
wait_until 20000 online_matches_proc || fail "the table does not match /proc after the final update"
[ "$(online_count)" = "5" ] || fail "$(online_count) of 5 online after restoring a3"

"$PM3" kill >/dev/null 2>&1 || true
wait_until 15000 no_daemon_left || fail "kill left a daemon at the end"
echo "OK: update replaces the daemon, rotates the token, and only claims success when the whole list came back"
