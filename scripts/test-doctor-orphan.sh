#!/usr/bin/env bash
#
# End-to-end check that `pm3 doctor --fix` really cleans up an orphan.
#
# A daemon binds an arbitrary port and publishes it in `daemon.port`, so a
# second daemon for one home is unreachable: it keeps the processes it started,
# but `pm3 list` cannot show them and `pm3 kill` cannot stop them. `doctor`
# reports it; `--fix` has to remove it *and* the processes it was supervising.
#
# The processes are the part that is easy to get wrong. A `SIGKILL` to the
# daemon does not end what it started — the kernel reparents them — so a
# `--fix` that only signals the daemon leaves a second copy of the service
# running next to the one the survivor owns. This test counts copies. Measured,
# a run that had started two daemons ended with **three**: the start window was
# open and a `pm3 start` spawned a second one, which is why `doctor` exists.
#
# Usage: scripts/test-doctor-orphan.sh [path-to-pm3]

set -euo pipefail

cd "$(dirname "$0")/.."

PM3=${1:-_build/native/release/build/cmd/pm3/pm3.exe}

work=$(mktemp -d)
# The script name carries the pid, so `pgrep -f` cannot match the shell running
# this test and the counts stay honest.
app="$work/app-$$.sh"

export PM3_HOME="$work/home"
trap 'cleanup_work "$work"' EXIT

# shellcheck source=scripts/lib.sh
. "$(dirname "$0")/lib.sh"

require_pm3
write_sleep_app "$app"

status_of_s1() { status_of s1; }

fail() {
  echo "FAIL: $*" >&2
  echo "daemons: $(daemon_count)  copies: $(app_count "$app")  state: $(status_of_s1)" >&2
  # Which daemons, not only how many: "found 3" is unactionable without the
  # argv that made each one match, and the extra one is usually a daemon a
  # client spawned because it could not reach the one already there.
  pgrep -af "God Daemon \($PM3_HOME\)" >&2 || true
  ls -la "$PM3_HOME" >&2 || true
  echo "--- pm3 list ---" >&2
  "$PM3" list >&2 || true
  exit 1
}

# A daemon started by hand is exactly the case the start lock cannot cover: an
# older build, or an operator, can always start another one.
start_daemon() {
  local want=$1
  "$PM3" daemon "PM3 v$("$PM3" version | awk '{print $2}'): God Daemon ($PM3_HOME)" \
    >/dev/null 2>&1 &
  # `disown`: the daemon is killed on purpose later, and bash would otherwise
  # print a "Killed" line for a job this script stopped expecting to end.
  disown $!
  wait_for_daemons "$want" ||
    fail "expected $want daemon(s), found $(daemon_count)"
  # Counted is not serving: the daemon rewrites its argv before it publishes
  # `daemon.port`, and a client that runs in that window cannot reach it, so it
  # spawns a daemon of its own — which is how this test used to find three
  # daemons where it had started two.
  wait_for_daemon_answer ||
    fail "a daemon is running but does not answer on daemon.port"
}

echo "orphan test in $PM3_HOME"

# --- The orphan owns the app, the survivor has it stopped --------------------
# This is what a crash looks like: the daemon that started the service is not
# the one the client reaches, so the survivor copied `stopped` out of the dump.
start_daemon 1
"$PM3" start "$app" --name s1 >/dev/null 2>&1 || fail "could not start s1"
wait_for_status s1 online || fail "s1 did not come online"

copies_before=$(app_count "$app")
[ "$copies_before" -ge 1 ] || fail "the app is not running at all"

# Now the orphan: the app above belongs to a daemon the client no longer
# reaches.
start_daemon 2
# A second daemon is countable as soon as it rewrites its argv, but it publishes
# `daemon.port` only after it has loaded the dump and bound its socket. Reading
# the status the moment the count says two therefore still talks to the first
# daemon — which owns the app and reports it online, not stopped. Waiting for
# stopped is waiting for the port to change hands, which is the thing under test.
wait_for_status s1 stopped ||
  fail "the survivor never took over daemon.port (saw '$(status_of_s1)')"

"$PM3" doctor >/dev/null 2>&1 && fail "doctor found nothing while two daemons run"

# Let the survivor start its own copy first, which is the harder case: one copy
# is supervised and one is a stray, and only the stray may be signalled.
"$PM3" resurrect >/dev/null 2>&1 || true
wait_for_status s1 online || fail "the survivor did not start its own copy of s1"

"$PM3" doctor --fix >/dev/null 2>&1 || fail "--fix reported a problem"

wait_for_daemons 1 || true

left=$(daemon_count)
[ "$left" -eq 1 ] || fail "--fix left $left daemon(s)"
copies_after=$(app_count "$app")
[ "$copies_after" -le "$copies_before" ] ||
  fail "copies went from $copies_before to $copies_after"
[ "$copies_after" -ge 1 ] || fail "--fix ended the service without restarting it"

"$PM3" doctor >/dev/null 2>&1 || fail "doctor is still unhappy after --fix"
[ ! -e "$PM3_HOME/.pm3-doctor-probe" ] || fail "--fix left its probe file behind"

"$PM3" kill >/dev/null 2>&1 || true
wait_for_no_daemon || fail "pm3 kill left a daemon behind"

# The token belongs to the state directory, not to one daemon: after the orphan
# is gone the survivor must still answer, which it cannot if the orphan
# overwrote the file with its own secret.
[ -s "$PM3_HOME/daemon.token" ] || fail "no token after --fix"
"$PM3" list >/dev/null 2>&1 || fail "the survivor refuses clients after --fix"

echo "OK: --fix removed the orphan and ended the ${copies_before}-copy stray"
