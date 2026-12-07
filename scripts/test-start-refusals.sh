#!/usr/bin/env bash
# A start that cannot work is refused and recorded nowhere; a restart of something that cannot
# run names the app instead of restarting it into `errored`.
#
# Measured before this: `pm3 start ./dir` answered `started d (pm_id 0)` and the app sat
# `errored` — the default interpreter for an extension-less path is node, and node cannot run a
# directory either. `pm3 start ./plain --interpreter none` (mode 644) answered the same way.
# And with a script deleted under a running app, `pm3 restart a` answered
# `restarted 1 process(es)` while the app went to `errored` after sixteen restarts. PM2 7.1.3
# measures identically in all three cases — exit 0, the app `errored` — so this is a place not
# to copy it: nothing about those starts can ever work.
#
# Usage: scripts/test-start-refusals.sh [path-to-pm3]
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1

PM3=${1:-_build/native/release/build/cmd/pm3/pm3.exe}

work=$(mktemp -d)
export PM3_HOME="$work/home"
trap 'cleanup_work "$work"' EXIT

# shellcheck source=scripts/lib.sh
. "$(dirname "$0")/lib.sh"

require_pm3
mkdir -p "$PM3_HOME"

fail() { echo "FAIL: $*" >&2; exit 1; }

# The answer is the refusal on stderr, exit 1, and no record: a refusal that still stored the
# app would leave a row that can never come online.
refused() {
  local what=$1 script=$2 want=$3
  shift 3
  local out rc
  out=$("$PM3" start "$script" "$@" 2>&1)
  rc=$?
  [ "$rc" -eq 1 ] || fail "$what: exit $rc (wanted 1) — $(echo "$out" | grep -v spawning | head -1)"
  echo "$out" | grep -q "$want" ||
    fail "$what: the answer does not say '$want' — $(echo "$out" | grep -v spawning | head -1)"
  local rows
  rows=$("$PM3" list --json 2>/dev/null | python3 -c 'import json,sys; print(len(json.load(sys.stdin)))')
  [ "$rows" -eq 0 ] || fail "$what: the refusal still recorded $rows app(s)"
  echo "  $what: exit 1, '$want', nothing recorded"
}

# 1. A directory. No interpreter can run it, whatever `--interpreter` says.
mkdir -p "$work/dir"
refused "a directory" "$work/dir" "Script is a directory" --name d

# 2. A file that is not executable, with the interpreter told not to run it for us.
printf 'echo hi\n' >"$work/plain"
chmod 644 "$work/plain"
refused "a plain file with --interpreter none" "$work/plain" "Script is not executable" \
  --name p --interpreter none

# 3. The control: the same `--interpreter none` over an executable file starts, so the check
#    refuses what cannot run and nothing else.
printf '#!/bin/sh\nexec sleep 300\n' >"$work/ex"
chmod 755 "$work/ex"
"$PM3" start "$work/ex" --name e --interpreter none >"$work/e.out" 2>&1 ||
  fail "an executable file with --interpreter none was refused — $(head -1 "$work/e.out")"
status_is e online || fail "e did not come online: $(field_of e status)"

# 4. A restart of an app whose script is gone. The old process stays: it is still running the
#    program it started with, and stopping it to reach `errored` would lose a working service.
printf '#!/bin/sh\nexec sleep 300\n' >"$work/a.sh"
printf '#!/bin/sh\nexec sleep 300\n' >"$work/c.sh"
chmod 755 "$work/a.sh" "$work/c.sh"
"$PM3" start "$work/a.sh" --name a >/dev/null 2>&1 || fail "could not start a"
"$PM3" start "$work/c.sh" --name c >/dev/null 2>&1 || fail "could not start c"
wait_until 15000 status_is a online || fail "a did not come online"
wait_until 15000 status_is c online || fail "c did not come online"
a_pid=$(field_of a pid)
c_pid=$(field_of c pid)
rm -f "$work/a.sh"

out=$("$PM3" restart all 2>&1)
rc=$?
[ "$rc" -eq 1 ] || fail "restart all with one broken app exited $rc (wanted 1) — $(echo "$out" | head -1)"
echo "$out" | grep -q "could not restart a: Script not found" ||
  fail "restart all did not name a: $(echo "$out" | head -1)"
# e, a and c are the three apps here; one of them cannot be restarted, so the count is two.
echo "$out" | grep -q "restarted 2 process(es)" ||
  fail "restart all miscounted what it restarted: $(echo "$out" | head -1)"
[ "$(field_of a pid)" = "$a_pid" ] ||
  fail "a was restarted anyway (pid $a_pid → $(field_of a pid))"
status_is a online || fail "a is no longer online: $(field_of a status)"
wait_until 15000 status_is c online || fail "c did not come back online"
c_new=$(field_of c pid)
[ "$c_new" != "$c_pid" ] || fail "c was not restarted (pid $c_pid unchanged)"
echo "  restart all: exit 1, named a, restarted c ($c_pid → $c_new), a left on $a_pid"

# 5. The same for the one app, which used to answer `restarted 1 process(es)`.
out=$("$PM3" restart a 2>&1)
rc=$?
[ "$rc" -eq 1 ] || fail "restart a exited $rc (wanted 1) — $(echo "$out" | head -1)"
echo "$out" | grep -q "could not restart a: Script not found" ||
  fail "restart a did not say why: $(echo "$out" | head -1)"
[ "$(field_of a pid)" = "$a_pid" ] || fail "restart a disturbed the running process"
echo "  restart a: exit 1, 'could not restart a: Script not found', pid unchanged"

"$PM3" kill >/dev/null 2>&1 || true
wait_for_no_daemon || fail "pm3 kill left a daemon behind"

echo "OK: a directory and a non-executable file are refused and recorded nowhere, an" \
  "executable one still starts, and a restart of a broken app names it without touching what runs"
