#!/usr/bin/env bash
#
# End-to-end check on a daemon that is up and will not answer.
#
# The client has to tell three things apart, and only the first one means "spawn a
# daemon":
#
#   no port file, or the connect is refused  → nothing is there, spawn one
#   connected, answered                      → use it
#   connected, said nothing                  → something is there, say so
#
# Measured before the third case existed, against a socket that accepts and never
# answers: `pm3 list` sat silent for **42s**, spawned a daemon anyway, and printed
#
#     no processes managed by pm3
#
# with exit 0 — a supervisor announcing an empty process list about a home it never
# read, while every app in it was still running. The second daemon could not reach
# the first either, so it became the orphan `pm3 doctor --fix` exists to clean up.
#
# The instrument here is a plain listening socket in Python that accepts and never
# writes: no SIGSTOP, nothing that could be blamed on the kernel, and the port file
# points at it, which is exactly what a wedged daemon looks like to a client.
#
# Usage: scripts/test-silent-daemon.sh [path-to-pm3]

set -uo pipefail

cd "$(dirname "$0")/.." || exit 1

PM3=${1:-_build/native/release/build/cmd/pm3/pm3.exe}

work=$(mktemp -d)
export PM3_HOME="$work/home"
cleanup() {
  pkill -9 -f "blackhole.py $work" 2>/dev/null || true
  for pid in $(pgrep -f "God Daemon ($PM3_HOME)" || true); do
    kill -9 "$pid" 2>/dev/null || true
  done
  rm -rf "$work"
}
trap cleanup EXIT

# shellcheck source=scripts/lib.sh
. "$(dirname "$0")/lib.sh"

require_pm3

fail() {
  echo "FAIL: $*" >&2
  echo "--- pm3.log tail ---" >&2
  tail -10 "$PM3_HOME/pm3.log" >&2 || true
  exit 1
}

echo "silent daemon in $PM3_HOME"

mkdir -p "$PM3_HOME"
python3 scripts/blackhole.py "$PM3_HOME/daemon.port" 60 >"$work/bh.out" 2>&1 &
bh=$!
for _ in $(seq 1 100); do
  [ -s "$PM3_HOME/daemon.port" ] && break
  sleep 0.1
done
[ -s "$PM3_HOME/daemon.port" ] || fail "the blackhole never published a port"
port=$(cat "$PM3_HOME/daemon.port")

started=$(date +%s%3N)
out=$("$PM3" list 2>&1) && code=0 || code=$?
elapsed=$(( $(date +%s%3N) - started ))

# 1. It fails, and says so on stderr rather than exiting 0 with an empty list.
[ "$code" -ne 0 ] || fail "a silent daemon answered with exit 0: $out"
case "$out" in
  *"no processes managed"*)
    fail "a silent daemon was reported as an empty process list"
    ;;
  *"never answered"*) ;;
  *) fail "the failure does not name the silence: $out" ;;
esac
# 2. The message names the port, so the operator can look at what is holding it.
case "$out" in
  *"$port"*) ;;
  *) fail "the message does not name port $port: $out" ;;
esac
# 3. And it is not mistaken for the build-skew warning, which sends the operator to
#    run a command that cannot help.
case "$out" in
  *out-of-date*) fail "a silent daemon was reported as version skew" ;;
  *) ;;
esac
# 4. No second daemon: the whole point. Something already holds this home.
n=$(pgrep -f -c "God Daemon \($PM3_HOME\)" || true)
[ "${n:-0}" -eq 0 ] ||
  fail "the client spawned a daemon instead of reporting the silent one"

# 5. Bounded. Two waits of ten seconds was 42s in practice; the version probe is
#    one second now and the request keeps its ten, so this must stay well under a
#    minute and must not grow into a silent hang.
[ "$elapsed" -lt 30000 ] ||
  fail "reporting a silent daemon took ${elapsed}ms; expected well under 30s"
echo "  reported in ${elapsed}ms, exit $code"

# 6. Silence is not damage: a real daemon still works once the port is free.
kill -9 "$bh" 2>/dev/null || true
wait "$bh" 2>/dev/null || true
rm -f "$PM3_HOME/daemon.port"
app="$work/app-$$.sh"
write_sleep_app "$app"
"$PM3" start "$app" --name s1 >/dev/null 2>&1 ||
  fail "a real daemon could not be started after the silent one"
wait_for_status s1 online || fail "s1 is not online through the daemon started after"

"$PM3" kill >/dev/null 2>&1 || true
wait_for_no_daemon || fail "pm3 kill left a daemon behind"

echo "OK: a silent daemon is reported by port, in ${elapsed}ms, without spawning a second one"
