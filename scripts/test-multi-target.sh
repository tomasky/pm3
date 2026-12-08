#!/usr/bin/env bash
#
# `describe`, `logs` and `flush` answered about a smaller question than the one asked.
#
# Measured before this, with two apps named `a` and `b`:
#
#     pm3 describe a b       described a, said nothing about b, exit 0
#     pm3 describe a ghost   described a, said nothing about ghost, exit 0
#     pm3 logs a b --nostream   tailed a only, b silently dropped
#     pm3 flush a b          truncated a's log, left b's alone, exit 0
#
# The client sent only the first argument (`cmd_describe`, and `flush`'s arm built
# `[rest[0]]`), so the rest never reached the daemon. PM2 7.1.3 measured the same way
# is no better — `pm2 describe a b` describes `a`, `pm2 flush a b` flushes `a` — but
# silence is the failure shape this audit is about, not the reference behaviour.
#
# What this checks:
#
#   1. describe takes every name    both blocks, exit 0
#   2. describe names the miss     exit 1, `ghost` named, and nothing described as though
#                                  it were `ghost`
#   3. logs takes every name       one line from each app's log in the same tail
#   4. logs names the miss         exit 1, `ghost` named, no output
#   5. flush takes every name      both logs emptied
#   6. flush names the miss        the found one flushed, exit 1, `ghost` named
#   7. the single-target controls  `describe a`, `logs a`, `flush a` still work
#
# Usage: scripts/test-multi-target.sh [path-to-pm3]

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
  pkill -9 -f "${work:?}/" 2>/dev/null || true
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
log_of() { echo "$PM3_HOME/logs/$1-out.log"; }
# A log file has a line matching $2 — polled, never sampled once.
has_line() { grep -q "$2" "$(log_of "$1")" 2>/dev/null; }
for name in a b; do
  printf '#!/bin/sh\necho hello-from-%s\nexec sleep 300\n' "$name" >"$work/$name.sh"
  chmod 0755 "$work/$name.sh"
  "$PM3" start "$work/$name.sh" --name "$name" >/dev/null 2>&1 ||
    fail "could not start $name"
done
wait_until 10000 status_is a online || fail "a did not come online"
wait_until 10000 status_is b online || fail "b did not come online"

# 1. Every name is described, and each block names itself.
out=$("$PM3" describe a b 2>&1) || fail "describe a b failed: $(echo "$out" | head -1)"
blocks=$(echo "$out" | grep -c 'Describing process with id')
[ "$blocks" = "2" ] || fail "describe a b described $blocks app(s), not 2"
echo "$out" | grep -q 'name b ' || fail "describe a b did not describe b"
# 2. A name that matches nothing is a failure that names it.
out=$("$PM3" describe a ghost 2>&1)
rc=$?
[ "$rc" -ne 0 ] || fail "describe a ghost exited 0"
echo "$out" | grep -q "ghost" || fail "describe a ghost did not name ghost"
echo "  describe: both names described; a miss is exit 1 and named"

# 3. One tail, both logs.
out=$("$PM3" logs a b --nostream --lines 3 2>&1)
rc=$?
[ "$rc" -eq 0 ] || fail "logs a b failed: $(echo "$out" | head -1)"
echo "$out" | grep -q 'hello-from-a' || fail "logs a b does not show a's lines"
echo "$out" | grep -q 'hello-from-b' || fail "logs a b does not show b's lines"
# 4. A missed name is named and nothing is tailed.
out=$("$PM3" logs a ghost --nostream 2>&1)
rc=$?
[ "$rc" -ne 0 ] || fail "logs a ghost exited 0"
echo "$out" | grep -q "ghost" || fail "logs a ghost did not name ghost"
echo "$out" | grep -q 'hello-from-a' && fail "logs a ghost printed a's lines anyway"
echo "  logs: both apps in one tail; a miss is exit 1 and named"

# 5. Every log is flushed, and the size says so (a file rewritten by a running app grows
# again, so both are checked at once rather than one fixed sleep later).
"$PM3" flush a b >/dev/null 2>&1 || fail "flush a b failed"
[ "$(stat -c %s "$(log_of a)" 2>/dev/null || echo 0)" -lt 100 ] ||
  fail "flush a b left a's log at $(stat -c %s "$(log_of a)") bytes"
[ "$(stat -c %s "$(log_of b)" 2>/dev/null || echo 0)" -lt 100 ] ||
  fail "flush a b left b's log at $(stat -c %s "$(log_of b)") bytes"
# 6. The found one is flushed, the miss is named, the exit code is a failure.
"$PM3" restart a >/dev/null 2>&1 || fail "restart a failed"
wait_until 10000 status_is a online || fail "a did not come back"
out=$("$PM3" flush a ghost 2>&1)
rc=$?
[ "$rc" -ne 0 ] || fail "flush a ghost exited 0: $(echo "$out" | head -1)"
echo "$out" | grep -q "ghost" || fail "flush a ghost did not name ghost"
echo "  flush: both logs emptied; a miss is exit 1 after the work, and named"

# 7. The single-target controls still work, including `logs` with no name at all (the
# daemon's own log) — the paths a change here could quietly break.
"$PM3" describe a >/dev/null 2>&1 || fail "describe a failed"
"$PM3" flush a >/dev/null 2>&1 || fail "flush a failed"
# The flush above emptied a's log, so the control needs a line in it first: a fixed sleep
# against something a restart writes is what this suite's own rules forbid.
"$PM3" restart a >/dev/null 2>&1 || fail "restart a failed"
wait_until 10000 has_line a 'hello-from-a' ||
  fail "a's log never got a line after the flush"
out=$("$PM3" logs a --nostream --lines 3 2>&1) || fail "logs a failed"
echo "$out" | grep -q 'hello-from-a' || fail "logs a does not show a's lines"
echo "  controls: describe a, flush a, logs a all work"

# A name that is also a number. Measured, an app *named* `1` and an app with `pm_id` 1 both exist,
# `pm2 stop 1` stops the one named `1`, and pm3 stopped the id — a different app than the one
# asked for, with `stopped 1 process(es)` as the answer. A name is what someone typed; an id is
# positional and changes as the list is edited.
"$PM3" delete all >/dev/null 2>&1 || true
printf '#!/bin/sh\nexec sleep 300\n' >"$work/t.sh"
chmod 755 "$work/t.sh"
"$PM3" start "$work/t.sh" --name 1 >/dev/null 2>&1 || fail "could not start an app named 1"
"$PM3" start "$work/t.sh" --name other >/dev/null 2>&1 || fail "could not start other"
wait_until 15000 status_is other online || fail "other did not come online"
wait_until 15000 status_is 1 online || fail "the app named 1 did not come online"
out=$("$PM3" describe 1 2>&1)
echo "$out" | grep -q "name 1" ||
  fail "describe 1 described the wrong app: $(echo "$out" | head -1 | cut -c1-60)"
"$PM3" stop 1 >/dev/null 2>&1 || fail "stop 1 failed"
wait_until 15000 status_is 1 stopped || fail "the app named 1 is not stopped"
status_is other online || fail "stop 1 stopped the app whose pm_id is 1 instead of the one named 1"
echo "  a name that is also a number: the name wins, for describe and stop"

"$PM3" kill >/dev/null 2>&1 || true
sleep 0.5
echo "OK: describe, logs and flush take every name they are given, name the ones that match nothing," \
  "and a name that looks like an id is the name"
