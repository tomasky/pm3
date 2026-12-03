#!/usr/bin/env bash
#
# End-to-end check that the connection cap stops a flood without taking the
# controls with it.
#
# The cap protects the daemon from a local process that opens sockets and never
# finishes a request: 128 × up to 8 MiB of buffer is not a busy machine, it is the
# OOM killer arriving with every supervised app attached. But measured before this,
# holding all 128 slots did not just deny service to the flood — it denied the
# *operator*:
#
#     list exit=1 :  >>>> In-memory pm3 is out-of-date, do:
#     kill exit=0 : refused: the daemon is serving 128 connections already
#     stop exit=1 :  >>>> In-memory pm3 is out-of-date, do:
#
# Three separate lies in three lines. `kill` reported success having done nothing;
# `list` and `stop` blamed the build; and the daemon went on supervising apps
# nobody could reach, with `SIGKILL` as the only way back in. So this test pins
# what has to be true while the flood is still held: the refusal says it is a
# refusal and exits non-zero, and control comes back on its own — a slot that is
# held costs its holder time too.
#
# Usage: scripts/test-control-lockout.sh [path-to-pm3]

set -euo pipefail

cd "$(dirname "$0")/.."

PM3=${1:-_build/native/release/build/cmd/pm3/pm3.exe}

work=$(mktemp -d)
export PM3_HOME="$work/home"
app="$work/idle-$$.sh"
trap 'pkill -9 -f "God Daemon ($PM3_HOME)" 2>/dev/null || true; pkill -9 -f "$app" 2>/dev/null || true; rm -rf "$work"' EXIT

# shellcheck source=scripts/lib.sh
. "$(dirname "$0")/lib.sh"

require_pm3
write_sleep_app "$app"

fail() {
  echo "FAIL: $*" >&2
  pkill -9 -f "God Daemon ($PM3_HOME)" 2>/dev/null || true
  exit 1
}

echo "control through a flood in $PM3_HOME"

"$PM3" start "$app" --name s1 >/dev/null 2>&1 || fail "could not start s1"
wait_for_status s1 online || fail "s1 did not come online"
port=$(cat "$PM3_HOME/daemon.port")
token=$(cat "$PM3_HOME/daemon.token")

# Held open for the length of this test and never given a request line: the shape
# of a lockout attempt, not of a slow client.
python3 - "$port" <<'PY' &
import socket, sys, time
port = int(sys.argv[1])
socks = []
for _ in range(200):
    try:
        socks.append(socket.create_connection(("127.0.0.1", port), timeout=1))
    except OSError:
        pass
time.sleep(40)
for s in socks:
    s.close()
PY
flood=$!
sleep 1

# 1. The flood is real: the slots really are gone, so the checks below are not
#    passing against a daemon that was never under pressure.
out=$("$PM3" list 2>&1) && code=0 || code=$?
[ "$code" -ne 0 ] || fail "the flood did not fill the cap, so this proves nothing"
case "$out" in
  *refused*) ;;
  *) fail "a full daemon answered '$out'; expected a refusal" ;;
esac

# 2. A refusal is reported as a refusal. It used to be read as version skew, which
#    sends the operator to run a command that cannot help.
case "$out" in
  *out-of-date*) fail "a refusal was reported as version skew" ;;
  *) ;;
esac

# 3. And the same for `kill`, which must not exit 0 without killing anything.
if "$PM3" kill >/dev/null 2>&1; then
  fail "pm3 kill exited 0 while the daemon refused it"
fi
[ -n "$(pgrep -f 'God Daemon \(' || true)" ] ||
  fail "kill exited non-zero but the daemon is gone, so this asserted nothing"

# 4. Control comes back while the flood is still holding every slot. The budget is
#    the daemon's own request-line deadline (5s) plus slack for the client's
#    retries; if a slot could be held forever this is where it shows.
waited=0
until [ "$waited" -ge 15 ]; do
  if "$PM3" list >/dev/null 2>&1; then
    echo "  control returned after ${waited}s with the flood still held"
    break
  fi
  sleep 1
  waited=$((waited + 1))
done
[ "$waited" -lt 15 ] ||
  fail "15s of a held flood and the daemon is still unreachable: the cap is a lockout"

# 5. The deadline is a deadline, not a per-byte idle timeout. The flood above
#    cannot tell those apart: its 72 over-cap connections are refused for capacity,
#    which looks like being cut. So this phase stays *under* the cap — 20 drips
#    against a cap of 128 — where the only thing that can end a socket is the
#    deadline, and `drip_timing.py` reads the answer each socket gets.
#
#    The reading is the measurement, and the first version of this phase proved it:
#    it only wrote, and counted a write error as "cut". Measured, that reported
#    100 sockets cut at 5.0s as held until 12s — TCP accepts a write to a closed
#    socket until the reset comes back — and the conclusion drawn from it, "the
#    deadline fires late", was wrong. Writing here sees the close; the number that
#    means something is when the answer arrives:
#
#        conn 19: ended at 5002ms: b'{"ok":false,"msg":"refused: no request within ...'
#        summary: opened=20 ended=20 named=20 worst_lifetime=5012ms
python3 scripts/drip_timing.py "$port" 20 8 >"$PM3_HOME/drip.log" 2>&1 ||
  fail "a drip outlived the deadline: $(tail -1 "$PM3_HOME/drip.log")"
tail -1 "$PM3_HOME/drip.log" | grep -q 'ended=20 named=20 ' ||
  fail "not every drip was cut by the deadline: $(tail -1 "$PM3_HOME/drip.log")"
grep -q 'no request within' "$PM3_HOME/drip.log" ||
  fail "the daemon cut the drips without saying why"
tail -1 "$PM3_HOME/drip.log" | sed 's/^/  /' >&2
# The daemon is still the daemon after being dripped at: not stabbed, not stale.
"$PM3" list >/dev/null 2>&1 || fail "control is missing after the drip phase"


# 6. The app was never touched by any of this.
status_of s1 | grep -q online || fail "s1 is not online after the flood"

# 7. The token still decides: a connection that does finish a request with the
#    wrong token is refused for that reason, not for capacity.
python3 scripts/token_probe.py "$port" "wrong-token" "$token" ||
  fail "a wrong token was not refused while the daemon was under load"

# 8. Now that control is back, the kill has to work — the way out that SIGKILL
#    used to be.
"$PM3" kill >/dev/null 2>&1 || fail "pm3 kill failed after control returned"
wait_for_no_daemon || fail "pm3 kill left a daemon behind"
wait "$flood" 2>/dev/null || true

echo "OK: refusals name themselves and exit non-zero, a drip is still cut at the deadline, and control returns"
