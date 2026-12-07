#!/usr/bin/env bash
# One command, one execution: a lifecycle command whose answer is slow is not sent a second
# time, and a read still is.
#
# Measured before this: `pm3 delete a` issued while `restart all` held the app's lock retried
# its request on every pass of the client's no-answer loop. The first copy deleted the app; the
# queued copies arrived after it was gone and answered `no such process`, and the client printed
# whichever answer came back first. 2 of 4 runs printed a failure for work that had been done,
# and the daemon log showed both requests for one command:
#
#     DEBUG delete args=[a] apps=1 missing=[] table=[a, b, c]
#     DEBUG delete args=[a] apps=0 missing=[a] table=[b, c]
#
# A duplicated `restart` is worse than a wrong answer: it pays its grace twice.
#
# Usage: scripts/test-command-once.sh [path-to-pm3]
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

# An app that ignores the polite signal, so a restart holds the lock for a while.
printf '#!/bin/sh\ntrap "" INT TERM\nwhile :; do sleep 0.1; done\n' >"$work/slow.sh"
chmod 755 "$work/slow.sh"

# `--kill-timeout 3000` on three apps makes the restart's shared grace outlast the 5s a
# lifecycle command used to be given, which is what produced the resend: the client gave up
# while the daemon was still stopping, sent the request again, and the second copy arrived after
# the first had already done the work.
trials=6
for trial in $(seq 1 "$trials"); do
  for n in a b c; do
    "$PM3" start "$work/slow.sh" --name "$n" --kill-timeout 3000 >/dev/null 2>&1 ||
      fail "trial $trial: could not start $n"
  done
  wait_until 15000 status_is a online || fail "trial $trial: a did not come online"
  wait_until 15000 status_is c online || fail "trial $trial: c did not come online"

  "$PM3" restart all >"$work/R" 2>&1 &
  r=$!
  # Into the restart's shared grace, where the app lock is held.
  sleep 0.4
  out=$("$PM3" delete a 2>&1)
  rc=$?
  out=$(printf '%s\n' "$out" | head -1)
  wait "$r" || true

  # The answer must be about the work: it either deleted the app or admitted it never got an
  # answer. `no such process` is the lie: the app was there when the command was issued.
  echo "$out" | grep -q "no such process" &&
    fail "trial $trial: one delete answered 'no such process' for an app that existed — $(echo "$out" | cut -c1-80)"
  echo "$out" | grep -q "deleted 1 process(es)" ||
    fail "trial $trial: the answer was neither success nor an honest no-answer: $(echo "$out" | cut -c1-90)"
  [ "$rc" -eq 0 ] || fail "trial $trial: exit $rc for a delete that happened"

  gone=$("$PM3" list --json 2>/dev/null |
    python3 -c 'import json,sys; print("yes" if "a" not in [x["name"] for x in json.load(sys.stdin)] else "no")')
  [ "$gone" = "yes" ] || fail "trial $trial: a is still in the table after a successful delete"

  "$PM3" delete all >/dev/null 2>&1 || true
  sleep 0.4
done
echo "  $trials/$trials deletes under a slow restart answered about their own work"

# A read may still be resent, and it has to keep working while the lock is held: this is what
# the retry loop is for, and the fix must not have removed it.
for n in a b c; do
  "$PM3" start "$work/slow.sh" --name "$n" --kill-timeout 2000 >/dev/null 2>&1 ||
    fail "could not start $n for the read trial"
done
wait_until 15000 status_is a online || fail "a did not come online for the read trial"
"$PM3" restart all >"$work/R2" 2>&1 &
r=$!
sleep 0.4
"$PM3" list --json >"$work/read.json" 2>&1 ||
  fail "a read during a slow restart did not answer: $(head -1 "$work/read.json")"
python3 -c 'import json,sys; assert len(json.load(open(sys.argv[1]))) == 3' "$work/read.json" ||
  fail "the read during a slow restart did not parse as the process list"
wait "$r" || true
echo "  a read during the same restart still answered with three apps"

"$PM3" kill >/dev/null 2>&1 || true
wait_for_no_daemon || fail "pm3 kill left a daemon behind"

echo "OK: a lifecycle command is sent once even when its answer is slow, and a read is still" \
  "retried while the daemon is busy"
