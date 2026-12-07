#!/usr/bin/env bash
#
# End-to-end check that concurrent clients start exactly one daemon.
#
# pm3 has no fixed socket path: the daemon binds an arbitrary port and
# publishes it in `daemon.port`. Two clients that both miss that file would
# both spawn a daemon, and the loser would keep supervising processes while
# being invisible to `pm3 list` and unreachable by `pm3 kill`. The unit tests
# cover the lock itself; this test covers the thing the lock is for, against
# the real binary. Measured after the lock: **8 clients, 1 daemon**; without it the
# same run leaves two, and the loser keeps the processes it started.
#
# Usage: scripts/test-concurrent-start.sh [path-to-pm3]

set -euo pipefail

cd "$(dirname "$0")/.."

PM3=${1:-_build/native/release/build/cmd/pm3/pm3.exe}
CLIENTS=${PM3_TEST_CLIENTS:-8}

work=$(mktemp -d)
export PM3_HOME="$work/home"
trap 'cleanup_work "$work"' EXIT

# shellcheck source=scripts/lib.sh
. "$(dirname "$0")/lib.sh"

require_pm3

fail() {
  echo "FAIL: $*" >&2
  echo "daemons: $(daemon_count)" >&2
  echo "state: $PM3_HOME" >&2
  ls -la "$PM3_HOME" >&2 || true
  exit 1
}

echo "racing $CLIENTS clients against $PM3_HOME"
for _ in $(seq "$CLIENTS"); do
  "$PM3" list >/dev/null 2>&1 &
done
wait

# A daemon that is still publishing its port is not yet visible to `ps` with a
# test home, and one that lost the race exits on its own, so wait for the count
# to be exactly one rather than for a fixed while: `sleep 1` here was a guess
# that a loaded runner can miss in either direction.
wait_for_daemons 1 || true

running=$(daemon_count)
[ "$running" -eq 1 ] || fail "expected 1 daemon, found $running"

# The survivor must actually answer, otherwise "one daemon" could just mean
# "one broken daemon".
"$PM3" list >/dev/null 2>&1 || fail "the remaining daemon does not answer"

# The start lock must not be left behind.
[ ! -e "$PM3_HOME/daemon.lock" ] || fail "daemon.lock was left behind"

# `pm3 doctor` must agree with what the race left behind: it exits non-zero on
# a failed check, and an orphan is exactly that.
if ! out=$("$PM3" doctor 2>&1); then
  echo "$out" >&2
  fail "pm3 doctor reported a problem after a clean start"
fi
echo "$out" | grep -q "fail" && fail "pm3 doctor reports a failed check"
echo "$out" | grep -q "reachable through daemon.port" ||
  fail "pm3 doctor does not confirm the daemon is reachable"
# The probe file the writability check writes must not be left behind.
[ ! -e "$PM3_HOME/.pm3-doctor-probe" ] || fail "pm3 doctor left its probe file behind"

"$PM3" kill >/dev/null 2>&1 || true
wait_for_no_daemon || true

leftover=$(daemon_count)
[ "$leftover" -eq 0 ] || fail "pm3 kill left $leftover daemon(s) running"

echo "OK: $CLIENTS clients started 1 daemon, and pm3 kill removed it"
