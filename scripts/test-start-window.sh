#!/usr/bin/env bash
#
# End-to-end check on the window where a daemon exists but is not yet reachable.
#
# The daemon renames itself for `ps` before it publishes `daemon.port`, because a
# title has to be set before anything else can look for the process. In between it
# loads its dump, binds a socket and writes the port file — and for that whole
# stretch `daemon_already_running` answers "no daemon", because it asks the socket
# and nothing else. A client that runs in that window spawned a second daemon for a
# home that already had one. Measured: ten starts in ten.
#
# The second daemon is not harmless. Both hold the home, the loser never publishes
# a port, and nothing can list or stop it: it is the orphan `pm3 doctor --fix`
# exists to clean up, created by the supervisor itself. `test-doctor-orphan.sh` was
# where this surfaced — it starts two daemons on purpose and the batch run found
# three, which is exactly one client's worth of "there is nothing here".
#
# The fix is `find_daemons`: it reads /proc and asks the process, which is the one
# source that does not go quiet while a daemon is loading. Under the start lock, a
# daemon that exists means waiting for its port, not spawning a second one.
#
# Usage: scripts/test-start-window.sh [path-to-pm3]

set -euo pipefail

cd "$(dirname "$0")/.." || exit 1

PM3=${1:-_build/native/release/build/cmd/pm3/pm3.exe}

work=$(mktemp -d)
export PM3_HOME="$work/home"
trap 'for p in $(pgrep -f "God Daemon ($PM3_HOME)" || true); do kill -9 "$p" 2>/dev/null || true; done; rm -rf "$work"' EXIT

# shellcheck source=scripts/lib.sh
. "$(dirname "$0")/lib.sh"

require_pm3

fail() {
  echo "FAIL: $*" >&2
  pgrep -af "God Daemon \($PM3_HOME\)" >&2 || true
  ls -la "$PM3_HOME" >&2 || true
  exit 1
}

echo "start window in $PM3_HOME"

version=$("$PM3" version | awk '{print $2}') || fail "version failed"
title="PM3 v$version: God Daemon ($PM3_HOME)"

# Ten rounds, because this is a race: one round that happens to miss the window
# says nothing, and the whole point is that the window is usually hit.
runs=10
for i in $(seq 1 "$runs"); do
  rm -rf "$PM3_HOME"
  mkdir -p "$PM3_HOME"
  # Started the way an operator, or a systemd unit, or `pm3 daemon` starts one —
  # with no client involved to do the waiting for it.
  "$PM3" daemon "$title" >/dev/null 2>&1 &
  disown $! 2>/dev/null || true
  # The smallest gap this test can ask in: a cold client process, immediately.
  "$PM3" list >/dev/null 2>&1 || true
  sleep 1.5
  n=$(pgrep -f -c "God Daemon \($PM3_HOME\)" || true)
  n=${n:-0}
  [ "$n" -eq 1 ] ||
    fail "round $i: $n daemons for one home; a client in the start window spawned its own"
  for p in $(pgrep -f "God Daemon \($PM3_HOME\)" || true); do kill -9 "$p" 2>/dev/null || true; done
  sleep 0.2
done

# And the waiting client was told something usable, not left with a silent failure:
# the daemon it waited for answered once it was up.
rm -rf "$PM3_HOME"
mkdir -p "$PM3_HOME"
app="$work/app-$$.sh"
write_sleep_app "$app"
"$PM3" daemon "$title" >/dev/null 2>&1 &
disown $! 2>/dev/null || true
"$PM3" start "$app" --name s1 >/dev/null 2>&1 ||
  fail "a client that waited for a starting daemon could not then start an app"
wait_for_status s1 online || fail "s1 is not online through the daemon the client waited for"
n=$(pgrep -f -c "God Daemon \($PM3_HOME\)" || true)
[ "${n:-0}" -eq 1 ] || fail "$n daemons after a client used the daemon that was already there"

"$PM3" kill >/dev/null 2>&1 || true
wait_for_no_daemon || fail "pm3 kill left a daemon behind"

echo "OK: $runs rounds, one daemon per home, and the waiting client got to use it"
