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
  local deadline=$(($(now_ms) + timeout))
  while :; do
    "$@" && return 0
    [ "$(now_ms)" -ge "$deadline" ] && return 1
    sleep 0.05
  done
}

# --- observing ---------------------------------------------------------------

# The daemon rewrites its argv into `PM3 vX.Y.Z: God Daemon (<home>)`, so the
# home directory is what identifies the daemons belonging to one suite.
daemon_count() {
  pgrep -f -c "God Daemon \($PM3_HOME\)" || true
}

# How many copies of an app are running. The full path is passed in, so only the
# copies carry it — the shell running the suite does not, because the path lives
# in a variable.
app_count() {
  pgrep -f -c -- "$1" || true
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
