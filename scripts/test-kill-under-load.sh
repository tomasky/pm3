#!/usr/bin/env bash
#
# End-to-end check on `pm3 kill` arriving while a client drives the same apps.
#
# `kill` is the one command that must not lose: the daemon it answered has to die, and the
# apps it was told to halt have to be gone. `halt_all_managed` runs after the main loop
# notices `running = false`, and it takes no locks — while an in-flight handler (a 20-app
# restart pays a grace, ~1.8s) keeps running into the teardown.
#
# Measured before writing this, 20 apps:
#
#   kill alone → daemon gone in 360–500ms, pid file removed, 0 app processes
#
#   kill 50ms into a `restart all` → both commands exit 0. The original daemon always dies;
#   what survives is sometimes nothing and sometimes **one new daemon owning twenty live
#   apps**, because the `restart all` client found no daemon, spawned one, and restarted the
#   list `kill` keeps. PM2 7.1.3 measured the same way answers exit 1 for the restart and
#   0 for the kill and leaves 0 apps — it had nothing to start because that run never saved
#   (`pm2 save` is when PM2 writes the list; with a save, `pm2 kill` then `pm2 resurrect`
#   restores all of them) — and `pm2 ping` also spawns: `Spawning PM2 daemon with
#   pm2_home=…`. pm3 writes the list on every change, so "the restart won" is a real outcome
#   and not a leak.
#
# So the check is not "nothing runs after kill" — a later client may legitimately start a
# daemon. It is what is wrong whatever order the two commands landed in:
#
#   nothing outlives its daemon  — with a daemon answering, every app process is its child;
#                                  with none, no app process at all. An app reparented to
#                                  pid 1 is one that outlived the thing that owned it.
#   the table names what runs    — if a daemon answers, `status=online` iff its pid is alive
#   desired survives the storm   — the apps are still in the dump, so `resurrect` after the
#                                  final kill brings back twenty, not nineteen
#
# Read the daemon with `/proc`, never `pm3 list`: `pm3 list` with no daemon **spawns one**,
# so a poll loop built on it resurrects the daemon it is checking for and never converges —
# measured, that read "still alive after 80s" three times before this. And count apps by
# argv[0], never `pgrep -f probe-aN`: that matches `probe-a10` through `probe-a19` too, and
# `pgrep -f probe-a` matches this script's own command line — measured, it killed the suite
# with exit 137.
#
# Usage: scripts/test-kill-under-load.sh [path-to-pm3]
#   PM3_TEST_TRIALS   storm interleavings to run (default 4)

set -uo pipefail

cd "$(dirname "$0")/.." || exit 1

PM3=${1:-_build/native/release/build/cmd/pm3/pm3.exe}

work=$(mktemp -d)
export PM3_HOME="$work/home"
# Every probe this run starts carries the run's own name, so a probe left behind by an earlier
# run cannot be counted as one of these twenty. Measured, the counts were global before this and
# a leftover from a killed run made "20 app processes for 20 apps" fail while all twenty were up.
probe_tag=$(basename "$work")
export PM3_PROBE_TAG="$probe_tag"
# Kill the daemon by pid, from `ps`: `pkill -f "God Daemon ($PM3_HOME)"` does not
# work and never did — the parentheses are a regex group, so the pattern asks for
# "God Daemon " followed by the path with no bracket before it, and matches nothing.
# Measured, a suite that failed still had its daemon running afterwards and the next
# run read it as a leftover of its own and failed on that instead.
cleanup() {
  local d
  # shellcheck disable=SC2009  # `pgrep -f "God Daemon ($PM3_HOME)"` is the broken form
  for d in $(ps -eo pid=,args= | grep -F 'God Daemon (' | grep -F "$PM3_HOME" |
    grep -v grep | awk '{print $1}'); do
    kill -9 "$d" 2>/dev/null || true
  done
  pkill -9 -f "^pm3probe-$probe_tag-" 2>/dev/null || true
  rm -rf "$work"
}
trap cleanup EXIT

# shellcheck source=scripts/lib.sh
. "$(dirname "$0")/lib.sh"

fail() {
  echo "FAIL: $*" >&2
  echo "--- pm3.log tail ---" >&2
  tail -8 "$PM3_HOME/pm3.log" >&2 || true
  exit 1
}

# One [argv0, ppid] read of every process, exact: `probe-a1` cannot match `probe-a10`, and
# this script's own command line — which carries these words — cannot match at all, because
# it is argv[0] that is compared.
cat >"$work/psx.py" <<'PY'
import os, sys

def argv(pid):
    try:
        return [a.decode() for a in open("/proc/%d/cmdline" % pid, "rb").read().split(b"\0") if a]
    except OSError:
        return []

def ppid(pid):
    try:
        for line in open("/proc/%d/status" % pid):
            if line.startswith("PPid:"):
                return int(line.split()[1])
    except OSError:
        pass
    return 0

def exe(pid):
    try:
        return os.readlink("/proc/%d/exe" % pid)
    except OSError:
        return ""

home = os.environ["PM3_HOME"]
tag = os.environ["PM3_PROBE_TAG"]
# The daemon the suite is testing, by the binary it runs. `argv[0]` alone is not enough: a
# daemon renames itself to `PM3 v<version>: God Daemon (<home>)` as its first act, and until
# it does it is an ordinary `<path>/pm3 daemon` — so a check that reads only the title reports
# its children as "apps that outlived their daemon" for as long as the rename has not happened
# (measured: seventeen of them, parent named and alive).
pm3_exe = os.path.realpath(os.environ.get("PM3", ""))
daemons, probes = [], []
for p in os.listdir("/proc"):
    if not p.isdigit():
        continue
    pid = int(p)
    a = argv(pid)
    # `PM3 v0.3.1: God Daemon (<home>)` is one argv[0], not a name plus an argument.
    renamed = a and a[0].startswith("PM3 v") and "God Daemon (%s)" % home in a[0]
    if renamed or (pm3_exe and exe(pid) == pm3_exe):
        daemons.append(pid)
    elif a and a[0].startswith("pm3probe-%s-a" % tag):
        probes.append((a[0], pid, ppid(pid)))

mode = sys.argv[1]
if mode == "daemons":
    print(len(daemons))
elif mode == "probes":
    print(len(probes))
elif mode == "owned":
    # Every app must be a child of a live daemon; answer the ones that are not.
    print(" ".join("%s(%d) parent=%d" % (name, pid, pp)
                   for name, pid, pp in probes if pp not in daemons))
PY
psx() { python3 "$work/psx.py" "$@"; }

# Settle: the daemon is gone and no app is left, or a daemon is answering and owns them.
# Polled because a new daemon takes a moment to start its apps.
settled() {
  local dl pr unowned
  dl=$(psx daemons)
  pr=$(psx probes)
  unowned=$(psx owned)
  if [ "$dl" = "0" ] && [ "$pr" = "0" ]; then return 0; fi
  if [ "$dl" -ge 1 ] && [ -z "$unowned" ]; then return 0; fi
  return 1
}

apps_up() {
  [ "$(psx probes)" = "20" ] && [ -z "$(psx owned)" ]
}

start_apps() {
  local k
  for k in $(seq 1 20); do
    printf '#!/bin/bash\nexec -a "pm3probe-%s-a%s" sleep 300\n' "$probe_tag" "$k" >"$work/a$k.sh"
    chmod +x "$work/a$k.sh"
    "$PM3" start "$work/a$k.sh" --name "a$k" >/dev/null 2>&1 ||
      fail "could not start a$k"
  done
  # Polled for the twenty, not for `settled`: `settled` is true with no app running at all
  # (daemon up, nothing started yet), so this used to assert 20 immediately after a wait that
  # had already been satisfied by nothing — measured, it failed as "the 20 apps never came up"
  # on a loaded box where every app did come up.
  # The budget bounds failure detection, not the measurement: twenty apps on a loaded box
  # measured up to twenty-odd seconds to come up here, and a shorter wait failed as "the 20 apps
  # never came up" while every one of them did.
  wait_until 60000 apps_up || fail "$(psx probes) app processes for 20 apps"
}

kill_everything() {
  timeout 60 "$PM3" kill >/dev/null 2>&1 || true
  wait_until 30000 no_daemon_and_no_apps || fail "pm3 kill left $(psx daemons) daemons and $(psx probes) apps"
}

no_daemon_and_no_apps() {
  [ "$(psx daemons)" = "0" ] && [ "$(psx probes)" = "0" ]
}

require_pm3
mkdir -p "$PM3_HOME"

# 1. `kill` alone: the contract, and the baseline for everything below.
start_apps

start=$(now_ms)
"$PM3" kill >/dev/null 2>&1 || fail "pm3 kill failed"
wait_until 30000 no_daemon_and_no_apps || fail "kill alone left $(psx daemons) daemons, $(psx probes) apps"
ms=$(( $(now_ms) - start ))
[ -f "$PM3_HOME/daemon.pid" ] && fail "kill alone left daemon.pid behind"
echo "  kill alone, 20 apps: gone in ${ms}ms, pid file removed"

# 1b. `kill` is idempotent: its goal is "no daemon", so a second one that finds the first
# still tearing down has already achieved it. Measured before this, that second kill exited
# 1 with `refused: the daemon is shutting down; nothing was done`, which a script wrapping it
# (`pm3 kill && pm3 start`) reads as failure. `pm2 kill` measured three times in a row exits
# 0 every time.
out=$("$PM3" kill 2>&1)
rc=$?
[ "$rc" -eq 0 ] || fail "a second kill exited $rc: $(echo "$out" | head -1)"
out=$("$PM3" kill 2>&1)
rc=$?
[ "$rc" -eq 0 ] || fail "a kill with no daemon exited $rc: $(echo "$out" | head -1)"
# And the end state is no daemon — a kill with nothing to kill must not leave one behind.
wait_until 6000 no_daemon_and_no_apps || fail "kill with no daemon left $(psx daemons) daemon(s)"
# The daemon log gets a banner line per boot. Two kills after a kill must not print another
# one: `/proc` can only say what exists now, so the boot count is what says a kill with no
# daemon did not start a daemon just to kill it.
starts=$(grep -c 'New PM3 Daemon started' "$PM3_HOME/pm3.log" 2>/dev/null || true)
[ "${starts:-0}" -eq 1 ] ||
  fail "the daemon was started ${starts:-0} times; a kill with no daemon started one"
echo "  kill again / kill with no daemon: exit 0 each, and the daemon booted once"

# 2. `kill` landing in the middle of `restart all`.
#
# Each trial is a dice roll on one interleaving, so the count is the coverage: four is what the
# full run pays for on every commit, and `PM3_TEST_TRIALS=8` in a nightly or a release check buys
# twice the window for the same code. The default is the number that was measured (the storm
# failures of this audit were caught on trials 1 and 3 of 4), and a value that is not a positive
# number is the default rather than a suite that silently runs zero trials.
trials=${PM3_TEST_TRIALS:-4}
case "$trials" in
  '' | *[!0-9]*) trials=4 ;;
esac
[ "$trials" -ge 1 ] || trials=4
for trial in $(seq 1 "$trials"); do
  start_apps
  ( timeout 60 "$PM3" restart all >/dev/null 2>&1; echo $? >"$work/rcR" ) &
  r=$!
  sleep 0.05
  ( timeout 60 "$PM3" kill >/dev/null 2>&1; echo $? >"$work/rcK" ) &
  k=$!
  wait "$r" 2>/dev/null
  wait "$k" 2>/dev/null
  wait_until 30000 settled || fail "trial $trial: not settled — $(psx daemons) daemons, $(psx probes) apps, unowned: $(psx owned)"
  dl=$(psx daemons)
  pr=$(psx probes)
  echo "  trial $trial: restart exit=$(cat "$work/rcR") kill exit=$(cat "$work/rcK") → $dl daemon(s), $pr app process(es)"
  # Whichever won, no app may outlive its daemon and none may be doubled.
  [ -z "$(psx owned)" ] || fail "trial $trial: apps outlived their daemon: $(psx owned)"
  [ "$pr" -le 20 ] || fail "trial $trial: $pr app processes for 20 apps"
  if [ "$dl" -ge 1 ]; then
    # A daemon is answering: the table has to name what runs.
    "$PM3" list --json >"$work/table.json" 2>/dev/null || fail "trial $trial: pm3 list failed"
    problem=$(table_matches_processes "$work/table.json") ||
      fail "trial $trial: the table does not match what is running — $problem"
  fi
  kill_everything
done

# 3. The apps are still desired online, so a resurrect after the storm brings back twenty —
#    not nineteen, which is what a guard that writes `desired=stopped` on the way out costs.
# A daemon that `kill` has already begun tearing down can still accept a connection for a
# moment; it now refuses with `the daemon is shutting down; nothing was done` rather than
# counting work its halt guard then refuses to do (measured: that is how the first version of
# this suite read `resurrected 20 process(es)` with 19 running). The answer says to run it
# again, and running it again starts a fresh daemon and does the work, so that is what this
# does — bounded, and it fails loudly if the refusal keeps coming.
attempt=0
while :; do
  out=$("$PM3" resurrect 2>&1)
  rc=$?
  [ "$rc" -eq 0 ] && break
  echo "$out" | grep -q 'shutting down' || fail "pm3 resurrect failed after the storm: $(echo "$out" | head -1)"
  attempt=$((attempt + 1))
  [ "$attempt" -le 5 ] || fail "the daemon kept refusing to resurrect: $(echo "$out" | head -1)"
  sleep 0.2
done
[ "$attempt" -eq 0 ] || echo "  resurrect retried $attempt time(s): the daemon was shutting down and said so"
if ! wait_until 60000 apps_up; then
  echo "--- not online:" >&2
  "$PM3" list --json 2>/dev/null | python3 -c '
import json, sys
for a in json.load(sys.stdin):
    if a["status"] != "online":
        print("   ", a["name"], a["status"], "pid=%s" % a["pid"])' >&2 || true
  # The dump's `desired` is the fact that separates the two causes: an app resurrect left
  # behind because its recorded wish was `stopped` (a start that was overwritten by a stale
  # supervisor, fixed by `Managed.generation`) is a different bug from one that was started and
  # died. Both were seen in this suite, and this line is what told them apart.
  python3 - "$PM3_HOME/dump.json" >&2 <<'PY' || true
import json, sys
for a in json.load(open(sys.argv[1])):
    if a.get("status") != "online":
        print("    dump:", a["name"], "desired=", a.get("desired_state"), "status=", a.get("status"))
PY
  fail "resurrect after the storm left $(psx probes) of 20 apps running"
fi
apps=$("$PM3" list --json 2>/dev/null | python3 -c 'import json,sys; print(len(json.load(sys.stdin)))')
[ "$apps" = "20" ] || fail "resurrect brought back $apps of 20 apps after the storm"
# Polled, not sampled once: `resurrect` returns as soon as the supervisors are launched, and
# the apps come online a moment later. Measured, a single read here caught 17 of 20 and
# reported it as "resurrect left 17 of 20 running" — a sample of work in flight, which is the
# same mistake this audit keeps finding in the product's own probes.
all_probes_up() { [ "$(psx probes)" = "20" ]; }
wait_until 20000 all_probes_up ||
  fail "resurrect left $(psx probes) of 20 apps running after 20s (table: $("$PM3" list --json 2>/dev/null | python3 -c 'import json,sys; print(", ".join("%s %s pid=%s" % (x["name"], x["status"], x["pid"]) for x in json.load(sys.stdin)))' 2>/dev/null))"
echo "  resurrect after the storm brought back 20 apps, all running"

kill_everything
"$PM3" doctor >/dev/null 2>&1 || fail "doctor reports a problem after the storms"
kill_everything
echo "OK: kill under load leaves no app without a daemon, a table that names what runs, and a list resurrect can restore"
