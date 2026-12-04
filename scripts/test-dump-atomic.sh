#!/usr/bin/env bash
#
# End-to-end check on `dump.json` under concurrent saves: every read sees a whole file.
#
# `save` is called from more than one place and more than one task, and every call is a
# set of awaits. Written in place with `O_TRUNC`, a reader lands in the truncate window
# and finds nothing. Measured, 548 000 reads against a daemon saving on a restart loop:
#
#   511 278 parsed, 36 709 failed — every failure a 0-byte file (6.7%)
#
# Moving to temp-and-rename is not enough on its own, which is the part worth keeping:
#
#   439 949 parsed, 2 121 failed — still 0-byte, 0.4%
#
# because both savers used the same `<path>.tmp`. Each writer now gets its own temp name,
# and the same measurement over 462 000 reads answered 0 failures, no leftover temps.
#
# Both halves are measured, because each is the other's false pass:
#
#   the file must parse        — a 0-byte dump is the failure this was written for
#   and hold every record      — a write that published a *short but valid* list would
#                                pass a parse check and still lose an app; and this is
#                                the state a `resurrect` reads.
#
# This is not a test-only concern: the client reads the same file (`dump_apps` in
# `client/ipc.mbt`) to budget a `stop`. A client that reads the empty window budgets
# the 5s default instead of the sum of the graces.
#
# Usage: scripts/test-dump-atomic.sh [path-to-pm3]

set -uo pipefail

cd "$(dirname "$0")/.." || exit 1

PM3=${1:-_build/native/release/build/cmd/pm3/pm3.exe}

work=$(mktemp -d)
export PM3_HOME="$work/home"
trap 'pkill -9 -f "God Daemon ($PM3_HOME)" 2>/dev/null || true; pkill -9 -f "$work" 2>/dev/null || true; rm -rf "$work"' EXIT

# shellcheck source=scripts/lib.sh
. "$(dirname "$0")/lib.sh"

apps=5
rounds=60
fail() {
  echo "FAIL: $*" >&2
  echo "--- pm3.log tail ---" >&2
  tail -6 "$PM3_HOME/pm3.log" >&2 || true
  exit 1
}

require_pm3
mkdir -p "$PM3_HOME"

for i in $(seq 1 "$apps"); do
  printf '#!/bin/sh\nsleep 300\n' >"$work/a$i.sh"
  chmod +x "$work/a$i.sh"
  "$PM3" start "$work/a$i.sh" --name "a$i" >/dev/null 2>&1 || fail "could not start a$i"
done
sleep 2
wait_for_daemons 1 10000 || fail "no daemon after starting $apps apps"

# Saves in the background: each restart writes the dump at least twice.
(
  for _ in $(seq 1 "$rounds"); do
    for i in $(seq 1 "$apps"); do
      timeout 30 "$PM3" restart "a$i" >/dev/null 2>&1
    done
  done
) &
saver=$!

python3 - "$PM3_HOME/dump.json" "$apps" <<'PY' || fail "a reader saw a dump that was not a whole process list"
import json, sys, time
path, count = sys.argv[1], int(sys.argv[2])
ok = 0
short = []
undecodable = []
t0 = time.time()
while time.time() - t0 < 20:
    raw = open(path, "rb").read()
    try:
        apps = json.loads(raw)
    except json.JSONDecodeError as e:
        undecodable.append(f"{len(raw)}b: {e.msg}")
        continue
    if len(apps) != count:
        short.append(f"{len(apps)} records")
        continue
    ok += 1
print(f"  reads: {ok} whole, {len(undecodable)} unreadable, {len(short)} short")
if undecodable:
    print(f"    unreadable: {undecodable[:3]}")
if short:
    print(f"    short: {short[:3]}")
sys.exit(1 if (undecodable or short) else 0)
PY

wait "$saver" 2>/dev/null || true
temps=$(find "$PM3_HOME" -maxdepth 1 -name 'dump.json.tmp*' | wc -l | tr -d ' ')
echo "  leftover temp files: $temps"
[ "$temps" = "0" ] ||
  fail "$temps dump.json.tmp* left behind: a failed write that does not clean up turns the next rename into a race it never entered"

"$PM3" doctor >/dev/null 2>&1 || fail "doctor reports a problem after the storm"
"$PM3" kill >/dev/null 2>&1 || true
wait_for_no_daemon || fail "pm3 kill left a daemon behind"
for p in $(pgrep -f -- "$work/a" || true); do kill -9 "$p" 2>/dev/null; done

echo "OK: every read of dump.json is a whole process list, with no temp left behind"
