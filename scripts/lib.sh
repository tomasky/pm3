#!/usr/bin/env bash
#
# Helpers shared by the end-to-end suites. Sourced, never run directly.
#
# Every suite used to sleep for a fixed `sleep 1` or `sleep 2` after an action,
# because there was no shared way to wait for the thing the action was supposed
# to cause. A fixed sleep is wrong in both directions at once: too slow on an
# idle machine and a flake on a loaded CI runner. `wait_until` polls the
# condition and gives up at a deadline, so a failure says which condition never
# came true instead of "the next assertion happened to run too early".
#
# The suites set `PM3` and `PM3_HOME` before sourcing this; everything here
# reads them from the environment rather than taking them as arguments, so the
# call sites stay short.

# --- waiting -----------------------------------------------------------------

now_ms() { date +%s%3N; }

# wait_until <timeout_ms> <cmd...>
#
# Returns 0 once `cmd` succeeds, 1 when the deadline passes. The 50 ms step is
# a compromise: short enough that the suites do not pad their own runtime,
# long enough that polling `pm3 list` (which opens a socket) does not turn into
# a busy loop.
wait_until() {
  local timeout=$1
  shift
  local started deadline
  started=$(now_ms)
  deadline=$((started + timeout))
  while :; do
    "$@" && return 0
    if [ "$(now_ms)" -ge "$deadline" ]; then
      # One line on stderr, naming the predicate and the time: the caller's own message says
      # what broke, this says which condition was still false and for how long, which is the
      # part that cannot be reconstructed after the fact from a suite that just says FAIL.
      printf 'wait_until: still false after %sms: %s\n' \
        "$(($(now_ms) - started))" "$*" >&2
      return 1
    fi
    sleep 0.05
  done
}

# --- observing ---------------------------------------------------------------

# The daemon rewrites its argv into `PM3 vX.Y.Z: God Daemon (<home>)`, so the
# home directory is what identifies the daemons belonging to one suite.
daemon_count() {
  pgrep -f -c "God Daemon \($PM3_HOME\)" || true
}

# Pids of the daemons for this home, exact: a process whose `argv[0]` is
# `PM3 v<version>: God Daemon (<home>)`.
#
# This exists because four other ways to ask the question were measured wrong on this box:
#
#   `pgrep -f "God Daemon ($PM3_HOME)"` — the parentheses are a regex group, so the pattern
#   asks for `God Daemon ` followed by the path with **no** bracket before it. It matches
#   nothing, which is why a suite's cleanup trap never killed its daemon.
#
#   `ps | awk -v a="God Daemon ($PM3_HOME)" ...` — `ps` lists the `awk` doing the matching,
#   and its own command line contains the pattern, so the count is never zero. Measured with
#   `PM3_HOME` set to a directory that never existed: it answered "1 daemon".
#
#   adding `index($0, "PM3 v") > 0` as a guard — the guard is in the awk program text, so
#   `ps` shows that too, and the guard matches itself. Measured, it reported two daemons for
#   one, 3 trials of 3, while `ps | grep -F "$PM3_HOME"` listed exactly one.
#
#   `pgrep -c` — counts zombies, and this container's pid 1 does not reap them.
#
# `argv[0]` is compared whole, so nothing here can match a command line that merely mentions
# a daemon. Names are produced through the top-level `pm3_daemon_pids`.
daemon_pids() {
  python3 - "$PM3_HOME" <<'PY'
import os, sys
suffix = "God Daemon (%s)" % sys.argv[1]
pids = []
for entry in os.listdir("/proc"):
    if not entry.isdigit():
        continue
    try:
        argv0 = open("/proc/%s/cmdline" % entry, "rb").read().split(b"\0")[0].decode()
    except OSError:
        continue
    if argv0.startswith("PM3 v") and argv0.endswith(suffix):
        pids.append(entry)
# Nothing to say prints nothing: an empty line here reads as one daemon to
# `wc -l` and makes `[ -n "$(daemon_pids)" ]` true when the answer is none.
if pids:
    print(" ".join(sorted(pids, key=int)))
PY
}

# How many daemons for this home. `set --` with no output yields `$#` = 0.
daemon_count_exact() {
  # shellcheck disable=SC2046  # the word splitting is the point: one pid per word
  set -- $(daemon_pids)
  echo $#
}

# How many copies of an app are running. The full path is passed in, so only the
# copies carry it — the shell running the suite does not, because the path lives
# in a variable.
#
# Zombies are not copies. `pgrep` counts them: a killed process keeps its cmdline
# until it is reaped, and in a container whose pid 1 does not reap (this one: `express-
# agent serve`, measured, 700 zombies) they accumulate. Measured on the way to the
# last audit round, `pgrep -f -c` said an app was still running 60s after `pm3 kill`
# when every one of those was a `<defunct>` entry. `ps` is asked and `Z` is dropped.
# shellcheck disable=SC2009,SC2126  # `pgrep` is what is being avoided, and `grep -c`
# counts matching lines while this counts processes — the same thing here only by
# accident, and not worth relying on.
#
# `|| true` is load-bearing: the counting pipelines below end in `grep`, and under
# `set -o pipefail` a `grep` that matches nothing fails the pipeline even though `wc`
# printed the 0 that was wanted. Every caller writes `x=$(app_count …)` in a script with
# `set -e`, so the assignment would exit the suite — silently, having just printed the
# right number. That is how this suite went red for a while with no message: the count
# was 0, the status was 1.
app_count() {
  ps -eo stat=,args= 2>/dev/null | grep -F -- "$1" | grep -v '^Z' |
    grep -v grep | wc -l | tr -d ' ' || true
}

# A process that has exited but not been reaped. It is not alive — it holds no
# descriptors and no port — so anything that means "still running" has to say which
# question it is asking. `kill -0` succeeds on one, which is how a zombie daemon
# measured as a live daemon.
zombie_count() {
  ps -eo ppid=,stat=,args= 2>/dev/null | awk -v p="$1" '$1 == p && $2 ~ /^Z/' |
    wc -l | tr -d ' ' || true
}

# One field of one app's record, read from `pm3 list --json` and not from the printed
# table: the table cuts names at 38 characters and has no `exit_code` column, so a field
# read there is a field that is not there.
field_of() {
  "$PM3" list --json 2>/dev/null |
    python3 -c '
import json, sys
for a in json.load(sys.stdin):
    if a.get("name") == sys.argv[1]:
        print(a.get(sys.argv[2]))
        break
' "$1" "$2"
}

# The status column for an app, or empty when it is not in the table.
status_of() {
  "$PM3" list 2>/dev/null | grep " $1 " |
    grep -oE 'online|stopped|launching|stopping|errored' | head -1
}

# --- conditions, for `wait_until` --------------------------------------------

daemons_are() { [ "$(daemon_count)" -eq "$1" ]; }

status_is() { [ "$(status_of "$1")" = "$2" ]; }

# The daemon answers commands again: what "up" means to a client, as opposed to
# "a process with the right title exists".
pm3_answers() { "$PM3" list >/dev/null 2>&1; }

# --- waiting for the things the suites wait for ------------------------------

wait_for_daemons() { wait_until "${2:-10000}" daemons_are "$1"; }

wait_for_status() { wait_until "${3:-10000}" status_is "$1" "$2"; }

# No optional timeout here on purpose: a helper that reads `${1:-…}` looks like
# it might be expecting the suite's own arguments, to the linter and to a reader,
# and ten seconds is the same deadline every other wait uses.
wait_for_no_daemon() { wait_until 10000 daemons_are 0; }

# The same wait with the caller's bound, for a shutdown whose cost scales with the app
# count: a kill of N apps pays one grace for the batch now, but the bookkeeping after it
# is still per app, and a fixed 10s is a promise the daemon never made. Two names rather
# than a default argument, so a caller that forgets the bound is a compile-time-visible
# `shellcheck` remark at every site instead of a silently shorter wait.
wait_for_no_daemon_within() { wait_until "${1:-10000}" daemons_are 0; }

wait_for_daemon_answer() { wait_until 10000 pm3_answers; }

# --- setup -------------------------------------------------------------------

# Refuse to run against a binary that is not there, with the reason it is not.
require_pm3() {
  if [ ! -x "$PM3" ]; then
    echo "not executable: $PM3" >&2
    echo "build it first: moon build --target native --release" >&2
    exit 1
  fi
}

# An app whose whole job is to stay up: one process, no children of its own, so
# `app_count` means exactly what it says.
write_sleep_app() {
  printf '#!/bin/sh\nwhile :; do sleep 1; done\n' >"$1"
  chmod +x "$1"
}

# --- removing a suite's work tree -------------------------------------------

# Kill everything a suite started and remove its tree, without racing the processes that are
# still writing into it.
#
# Measured in a full e2e run: `test-state-permissions` passed every assertion and failed anyway,
# because its `trap` sent a signal and removed the directory in the same breath — the daemon
# wrote `pm3.log` between the directory scan and the unlink, `rm` answered "Directory not empty",
# and bash takes the trap's status as the script's. The wait is what makes the removal safe; the
# `|| true` is what stops a leftover directory from failing a suite that has already said OK.
cleanup_work() {
  local work=${1:?cleanup_work needs the work tree}
  local d wait_left=50
  # `-F`, because the daemon's title carries parentheses that `grep` would read as a group.
  pkill -9 -f "God Daemon ($work/home)" 2>/dev/null || true
  while [ "$wait_left" -gt 0 ]; do
    # `|| true`: a `grep` that finds nothing returns 1, and under `pipefail` that would end a
    # trap that begins with a failed command substitution.
    # shellcheck disable=SC2009  # `pgrep -f "God Daemon (…)"` reads the parens as a regex group
    d=$(ps -eo args= 2>/dev/null | grep -F "God Daemon ($work/home)" | grep -v grep || true)
    [ -z "$d" ] && break
    wait_left=$((wait_left - 1))
    sleep 0.05
  done
  # Everything else the suite started names its own path, which lives under `$work`.
  pkill -9 -f "$work" 2>/dev/null || true
  rm -rf "$work" 2>/dev/null || true
}

# --- the process table against /proc ----------------------------------------

# A row that says `online` must name a pid that exists, and a row whose pid is gone must not
# say `online`. Prints the first disagreement and returns 1; prints nothing and returns 0 when
# the table matches. Three suites carried their own copy of this Python before, each slightly
# different — and the one that read a single sample of a cycling status failed under load — so
# it lives here once.
#
# `settled` treats `launching` and `stopping` as "not an answer yet" rather than as a
# disagreement, for a caller that polls it; the default mode is the final check.
table_matches_processes() {
  local json=${1:?table_matches_processes needs a list --json file}
  local mode=${2:-final}
  python3 - "$json" "$mode" <<'PY'
import json, os, sys

apps = json.load(open(sys.argv[1]))
mode = sys.argv[2]
for a in apps:
    if mode == "settled" and a["status"] not in ("online", "stopped", "errored"):
        print("%s: %s (in flight)" % (a["name"], a["status"]))
        sys.exit(1)
    alive = bool(a["pid"]) and os.path.isdir("/proc/%d" % a["pid"])
    if (a["status"] == "online") != alive:
        print("%s: status=%s pid=%s alive=%s" % (a["name"], a["status"], a["pid"], alive))
        sys.exit(1)
PY
}
