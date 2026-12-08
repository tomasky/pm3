#!/usr/bin/env bash
#
# End-to-end check on `pm3 logs`: the only command that runs until interrupted.
#
# It has two jobs that pull against each other — follow new lines, and stop on SIGINT
# the way a person expects — and a tail that fails either one is a different command:
# one that does not follow is a `cat`; one that will not stop is a process someone has
# to `kill -9` in another shell; and one that dies with a non-zero status breaks
# `pm3 logs | head` in any script.
#
# The last assertion is the one that matters most: a reader that stops the app it reads
# is the failure that makes this command dangerous. Measured, SIGINT leaves t1 `online`
# and `pm3 doctor` clean.
#
# Usage: scripts/test-logs-tail.sh [path-to-pm3]

set -uo pipefail
cd "$(dirname "$0")/.." || exit 1

PM3=${1:-_build/native/release/build/cmd/pm3/pm3.exe}

work=$(mktemp -d)
export PM3_HOME="$work/home"
mkdir -p "$PM3_HOME"

# shellcheck source=scripts/lib.sh
. "$(dirname "$0")/lib.sh"

app="$work/talker-$$.sh"
cat >"$app" <<'EOS'
#!/bin/sh
i=0
while :; do echo "hello $i"; i=$((i+1)); sleep 0.2; done
EOS
chmod +x "$app"

cleanup() {
  pkill -9 -f "God Daemon ($PM3_HOME)" 2>/dev/null || true
  pkill -9 -f "$app" 2>/dev/null || true
  rm -rf "$work" "$app"
}
trap cleanup EXIT

fail() {
  echo "FAIL: $*" >&2
  echo "--- seen ---" >&2; head -6 "$work/seen" 2>/dev/null >&2 || true
  exit 1
}

echo "pm3 logs in $PM3_HOME"

"$PM3" start "$app" --name t1 >/dev/null 2>&1 || fail "could not start t1"
wait_for_status t1 online || fail "t1 did not come online"
sleep 1.5

# 1. It prints what is already there.
timeout 15 "$PM3" logs t1 >"$work/seen" 2>&1 &
reader=$!
sleep 3
greps=$(grep -c "hello" "$work/seen" || true)
echo "  lines after 3s: ${greps:-0}"
[ "${greps:-0}" -gt 0 ] ||
  fail "pm3 logs printed nothing for an app that has been writing for 1.5s"

# 2. It follows: the count has to grow while nothing restarts.
before=$greps
sleep 3
after=$(grep -c "hello" "$work/seen" || true)
echo "  lines after 6s: ${after:-0}"
[ "${after:-0}" -gt "${before:-0}" ] ||
  fail "pm3 logs stopped following: ${before:-0} lines after 3s and ${after:-0} after 6s of an app still writing"

# 3. SIGINT stops it, cleanly.
kill -INT "$reader" 2>/dev/null || true
stopped=0
for _ in $(seq 1 50); do
  kill -0 "$reader" 2>/dev/null || { stopped=1; break; }
  sleep 0.1
done
wait "$reader" 2>/dev/null
code=$?
echo "  SIGINT → exit=$code, stopped=$stopped"
[ "$stopped" = "1" ] || fail "pm3 logs kept running after SIGINT"
[ "$code" = "0" ] || [ "$code" = "130" ] ||
  fail "pm3 logs exited $code on SIGINT; a signal that a reader is expected to take is not a failure"

# 4. And the app was not touched by any of it: a reader that stops the app it reads is
#    the failure that makes `pm3 logs` dangerous.
st=$(status_of t1)
[ "$st" = "online" ] || fail "t1 is '$st' after pm3 logs was interrupted"
"$PM3" doctor >/dev/null 2>&1 || fail "doctor reports a problem after pm3 logs was interrupted"

# 5. The default log file names are PM2's. Measured, `pm2 logs` prints
#    `~/.pm2/logs/<name>-out.log` and `~/.pm2/logs/<name>-error.log`, while pm3 wrote
#    `<name>-err.log` — a script or a log shipper following PM2's name watched a file nothing
#    wrote, and pm3 created a second, empty one without saying so.
out_header=$("$PM3" logs t1 --nostream --lines 1 2>/dev/null |
  grep -E 'last [0-9]+ lines:' | sed 's/^.*logs\///; s/ last .*//')
case "$out_header" in
  "t1-out.log
t1-error.log" | "t1-error.log
t1-out.log") ;;
  *)
    fail "the default log names are not PM2's: $(echo "$out_header" | tr '\n' ' ')"
    ;;
esac
echo "  default names: $(echo "$out_header" | tr '\n' ' ')"

# 6. A stream whose daemon goes away says so, once, on stderr — and keeps following. Measured,
#    `pm2 logs` streaming when its daemon was killed printed nothing, never exited, and the
#    person watching could not tell a quiet app from a daemon that was gone. Following continues
#    on purpose: a SIGKILLed daemon leaves its apps running, and those files still grow.
cat >"$work/watch.sh" <<'EOS'
#!/bin/sh
i=0
while :; do echo tick-$i; i=$((i+1)); sleep 0.2; done
EOS
chmod 755 "$work/watch.sh"
"$PM3" start "$work/watch.sh" --name w >/dev/null 2>&1 || fail "could not start w"
wait_until 15000 status_is w online || fail "w did not come online"
( timeout 12 "$PM3" logs w >"$work/watch.out" 2>"$work/watch.err" ) &
stream=$!
wait_until 15000 test -s "$work/watch.out" || fail "the log stream printed nothing"
d=$(daemon_pids | head -1)
[ -n "$d" ] || fail "no daemon to kill for the stream test"
kill -9 "$d" 2>/dev/null || true
wait_until 15000 grep -q "the daemon is gone" "$work/watch.err" ||
  fail "the stream never said the daemon was gone — stderr: $(head -2 "$work/watch.err" 2>/dev/null)"
grep -q "the daemon is gone" "$work/watch.out" &&
  fail "the notice went to stdout, where a payload reader would take it for a log line"
kill -0 "$stream" 2>/dev/null || fail "the stream exited instead of following what the daemon left"
echo "  a stream whose daemon was killed says so on stderr and keeps following"
kill "$stream" 2>/dev/null || true
pkill -9 -f -- "$work/watch.sh" 2>/dev/null || true

# 7. A log path that is gone is named, not silently dropped from the answer. Measured, PM2
#    7.1.3 tails the files that are left and says nothing (with both deleted it prints the header
#    and exits 0), so a reader gets a smaller answer with no reason. The daemon keeps writing to
#    the file it opened, and the path comes back when the log rotates and the app writes again.
# The app writes one line and then goes quiet: the path cannot be recreated behind the check's
# back, because only a rotation would reopen it and a rotation happens on a write. (Measured
# with a continuously writing app: a rotation recreated the file mid-check and the notice
# correctly disappeared — the check was the racy part, not pm3.)
cat >"$work/gone.sh" <<'EOS'
#!/bin/sh
echo line-0
exec sleep 300
EOS
chmod 755 "$work/gone.sh"
"$PM3" start "$work/gone.sh" --name g --out-file "$work/g.log" >/dev/null 2>&1 ||
  fail "could not start g"
wait_until 15000 test -s "$work/g.log" || fail "g wrote nothing to its log"
rm -f "$work/g.log"
"$PM3" logs g --nostream >"$work/g.out" 2>"$work/g.err"
rc=$?
[ "$rc" -eq 0 ] || fail "a missing log file made the read exit $rc, where PM2 exits 0"
grep -q "$work/g.log is gone" "$work/g.err" ||
  fail "the missing log file was not named — stderr: [$(head -2 "$work/g.err" | tr '\n' ' ')] file: $(test -f "$work/g.log" && echo back || echo gone) stdout: [$(head -2 "$work/g.out" | tr '\n' ' ')]"
grep -q "is gone" "$work/g.out" &&
  fail "the notice went to stdout, among the log lines"
echo "  a log file that is gone is named on stderr and the read still exits 0"

# And the notice's advice has to be true: an app that keeps writing gets its path back after
# `reloadLogs`, and the notice stops.
"$PM3" start "$work/gone.sh" --name g2 --out-file "$work/g2.log" >/dev/null 2>&1 ||
  fail "could not start g2"
wait_until 15000 test -s "$work/g2.log" || fail "g2 wrote nothing to its log"
cat >"$work/writer.sh" <<'EOS'
#!/bin/sh
i=0
while :; do echo line-$i; i=$((i+1)); sleep 0.3; done
EOS
chmod 755 "$work/writer.sh"
"$PM3" delete g2 >/dev/null 2>&1
"$PM3" start "$work/writer.sh" --name g2 --out-file "$work/g2.log" >/dev/null 2>&1 ||
  fail "could not start the writing g2"
wait_until 15000 test -s "$work/g2.log" || fail "the writing g2 wrote nothing"
rm -f "$work/g2.log"
"$PM3" reloadLogs >/dev/null 2>&1
wait_until 15000 test -f "$work/g2.log" ||
  fail "reloadLogs did not bring the path back (the notice tells the user to run it)"
"$PM3" logs g2 --nostream >/dev/null 2>"$work/g3.err"
grep -q "is gone" "$work/g3.err" && fail "the notice stayed after the path came back"
echo "  after reloadLogs a writing app has its path back and no notice"

"$PM3" kill >/dev/null 2>&1 || true
wait_for_no_daemon || fail "pm3 kill left a daemon behind"
echo "OK: pm3 logs tails, follows, stops on SIGINT without touching the app, uses PM2's file names," \
  "names a daemon that went away mid-stream, and names a log file that is gone"
