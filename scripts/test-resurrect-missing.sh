#!/usr/bin/env bash
#
# End-to-end check on `pm3 resurrect` when one of the apps it is asked to bring back cannot
# start: a script that is gone, and an interpreter that is gone.
#
# Measured before this, 20 apps, one script deleted after the `kill`:
#
#   exit=0   "resurrected 20 process(es)"
#   20 records, 19 online, 19 live
#   a7: status=errored exit=127 restarts=16     ← sixteen launches of a file that is not there
#
# The daemon knew, in the other half of the same case: `pm3 resurrect` with a deleted
# *interpreter* printed `could not resolve via-interp: Interpreter … is NOT AVAILABLE in
# PATH` and still exited **0**, so `pm3 resurrect && …` carried on as if the list were back.
#
# PM2 7.1.3 measured the same way is worse, not better: exit 0, `Process … restored`, and the
# app listed **`online` with `pid N/A`** — a record that says a process that does not exist is
# running. That is the direction this repository refuses, so the fix is not "match PM2".
#
# What is checked, and why each half matters:
#
#   the exit status says failure     a script that reads success loses the app silently
#   the message names the app        "resurrected 19" alone leaves the missing one to guess
#   the rest do come up              a failure that refuses everything is not a fix
#   no crash loop                    the record is refused, not launched sixteen times
#   nothing says online with no pid  the record that could not start is not "online"
#
# Usage: scripts/test-resurrect-missing.sh [path-to-pm3]

set -uo pipefail

cd "$(dirname "$0")/.." || exit 1

PM3=${1:-_build/native/release/build/cmd/pm3/pm3.exe}

work=$(mktemp -d)
export PM3_HOME="$work/home"
# Kill the daemon by pid, from `ps`: `pkill -f "God Daemon ($PM3_HOME)"` does not
# work and never did — the parentheses are a regex group, so the pattern asks for
# "God Daemon " followed by the path with no bracket before it, and matches nothing.
# Measured, a suite that failed still had its daemon running afterwards and the next
# run read it as a leftover of its own and failed on that instead.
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

# No daemon for this home, read from `/proc` by `lib.sh`: the ways that ask `ps` or `pgrep`
# match their own command line, and did — see `daemon_pids`.
no_daemon_left() { [ "$(daemon_count_exact)" = "0" ]; }

# The table, as the fields this suite reads.
table() {
  "$PM3" list --json >"$work/table.json" 2>/dev/null || return 1
}

# `status=online` iff its pid is alive — for every record, not just the one under test.
online_matches_proc() {
  table || return 1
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

count_online() {
  table || return 1
  python3 -c 'import json,sys; print(sum(1 for x in json.load(open(sys.argv[1])) if x["status"] == "online"))' "$work/table.json"
}

field_of_app() {
  table || return 1
  python3 -c '
import json, sys
apps = json.load(open(sys.argv[1]))
for a in apps:
    if a["name"] == sys.argv[2]:
        print(a[sys.argv[3]])
        break
' "$work/table.json" "$1" "$2"
}

require_pm3
mkdir -p "$PM3_HOME"

start_named_scripts() {
  local k
  for k in $(seq 1 20); do
    printf '#!/bin/bash\nexec -a "probe-a%s" sleep 300\n' "$k" >"$work/a$k.sh"
    chmod +x "$work/a$k.sh"
    "$PM3" start "$work/a$k.sh" --name "a$k" >/dev/null 2>&1 ||
      fail "could not start a$k"
  done
  wait_until 15000 online_matches_proc || fail "the 20 apps never settled online"
  [ "$(count_online)" = "20" ] || fail "$(count_online) of 20 online before the kill"
}

# 1. A script deleted while the daemon was down.
start_named_scripts
"$PM3" kill >/dev/null 2>&1 || fail "kill failed"
wait_until 15000 no_daemon_left || fail "kill left a daemon"
rm -f "$work/a7.sh"

"$PM3" resurrect >"$work/out" 2>&1
rc=$?
echo "  deleted script: exit=$rc, $(head -1 "$work/out")"
[ "$rc" -ne 0 ] ||
  fail "resurrect with a deleted script exited 0: a script that reads success loses the app"
grep -q 'a7' "$work/out" ||
  fail "the message does not name a7, so the missing app is left to guess: $(head -1 "$work/out")"
grep -qi 'script not found' "$work/out" ||
  fail "the message does not say the script is missing: $(head -1 "$work/out")"

wait_until 20000 online_matches_proc || fail "the table does not match /proc after a failed resurrect"
online=$(count_online)
[ "$online" = "19" ] || fail "$online of 20 online: a missing script took others with it"
echo "  19 of 20 came up; a7 is $(field_of_app a7 status), restarts=$(field_of_app a7 restarts)"
[ "$(field_of_app a7 status)" = "stopped" ] ||
  fail "a7 is $(field_of_app a7 status): a record that says online must name a live process"
[ "$(field_of_app a7 restarts)" = "0" ] ||
  fail "a7 was launched $(field_of_app a7 restarts) times against a script that is not there"

# Put the script back before the next case, or every later resurrect answer carries a7's
# failure too and the interpreter case is not isolated: measured, the control below read
# `could not start a7: Script not found` after everything had been restored, because the
# suite had restored everything except that.
printf '#!/bin/bash\nexec -a "probe-a7" sleep 300\n' >"$work/a7.sh"
chmod +x "$work/a7.sh"

# 2. An interpreter that is gone, from a record that was started with it. This is the case
#    where the daemon knew the reason and still exited 0.
"$PM3" kill >/dev/null 2>&1 || fail "kill failed"
wait_until 15000 no_daemon_left || fail "kill left a daemon"
ln -s /bin/sh "$work/interp"
printf 'sleep 300\n' >"$work/s.sh"
chmod +x "$work/s.sh"
"$PM3" start "$work/s.sh" --name via-interp --interpreter "$work/interp" >/dev/null 2>&1 ||
  fail "could not start via-interp"
wait_until 10000 status_is via-interp online || fail "via-interp did not come online"
"$PM3" kill >/dev/null 2>&1 || fail "kill failed"
wait_until 15000 no_daemon_left || fail "kill left a daemon"
rm -f "$work/interp"
"$PM3" resurrect >"$work/out2" 2>&1
rc=$?
echo "  deleted interpreter: exit=$rc, $(head -1 "$work/out2")"
[ "$rc" -ne 0 ] || fail "resurrect with a deleted interpreter exited 0"
grep -q 'via-interp' "$work/out2" || fail "the message does not name via-interp"

# 3. The control: nothing missing, so the same command has to succeed and say so.
"$PM3" kill >/dev/null 2>&1 || fail "kill failed"
wait_until 15000 no_daemon_left || fail "kill left a daemon"
ln -s /bin/sh "$work/interp"
"$PM3" resurrect >"$work/out3" 2>&1
rc=$?
echo "  nothing missing: exit=$rc, $(head -1 "$work/out3")"
[ "$rc" -eq 0 ] ||
  fail "resurrect exited $rc with every script and interpreter present: $(head -1 "$work/out3")"
wait_until 20000 online_matches_proc || fail "the table does not match /proc after the control"
# 21, not 20: `via-interp` was added and restored too, and pinning the number is the point
# of the assertion — an earlier version of this read "21 of 20" because it forgot its own app.
[ "$(count_online)" = "21" ] || fail "$(count_online) of 21 online after restoring everything"

"$PM3" kill >/dev/null 2>&1 || true
wait_until 15000 no_daemon_left || fail "kill left a daemon at the end"
echo "OK: a resurrect that cannot start every app exits non-zero, names it, starts the rest, and launches nothing in a loop"
