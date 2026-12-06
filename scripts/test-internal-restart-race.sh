#!/usr/bin/env bash
#
# End-to-end check on the daemon's own restarts running against a client command.
#
# The per-app lock from the previous round covers two *clients*. It does not cover the
# daemon restarting an app on its own: the monitor when `max_memory_restart` is crossed, and
# the supervisor when an app exits. Those call `restart_managed` from inside the app's own
# task, and cooperation with a stop is `wants_stop()`, not the lock.
#
# Measured before writing this: whether that cooperation is enough.
#
#   memory restart (an app over 20M every monitor tick) + 3 clients, 120 stop/restart
#   commands interleaved → at most **1** child of the daemon at any 50ms sample, final
#   `status=stopped pid=0 alive=False desired=stopped`
#
#   crash loop (exits 1, `restart_delay` 200ms) + 2 clients, 60 commands → never more than
#   one child, final `status=errored(1) pid=0 desired=stopped` — it crashed, and it is not
#   to be resurrected, which is the documented rule for a spent budget
#
# So this suite fixes nothing in the product. It does have teeth in one direction: against
# the pre-lock build — the same code, without the per-app lock — the three clients' own
# restarts duplicate the root, and it reports the count. What it holds is that the
# *internal* paths do not add a duplicate on top of that, and that the two together leave a
# table whose every record names a live process.
#
# Both halves are measured, because each is the other's false pass:
#
#   at most one child throughout  — a storm that ends consistent could still have run two
#                                   copies for a while, one of them gone by the end
#   the table matches /proc at end — "online, pid dead" passes a child count of one and has
#                                   still lost the app
#
# The child count is the daemon's, not `pgrep -f <script>`: these apps `exec`, so the
# script's path is not in the cmdline afterwards — measured twice in this audit, that reads
# 0 while ten are running.
#
# Usage: scripts/test-internal-restart-race.sh [path-to-pm3]

set -uo pipefail

cd "$(dirname "$0")/.." || exit 1

PM3=${1:-_build/native/release/build/cmd/pm3/pm3.exe}

work=$(mktemp -d)
export PM3_HOME="$work/home"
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
  pkill -9 -f "$work" 2>/dev/null || true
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

# The app's own root processes: children of the daemon whose cmdline names the app's
# script.
#
# Not "children of the daemon". Measured, that counts the app's *pipeline* too: this app
# runs `head -c 90000000 /dev/zero | tr …`, and when a restart kills the shell those
# members are reparented to the daemon (it is a subreaper) — so a 50ms sample during a
# storm read **7** and **11** children for one app that was running exactly one copy. The
# number was mine, not the daemon's: the same binaries read 1 at rest.
live_roots() {
  ps -eo ppid=,stat=,args= 2>/dev/null |
    awk -v d="$1" -v a="$2" '$1 == d && $2 !~ /^Z/ && index($0, a) > 0' |
    wc -l | tr -d ' '
}

# Run `$2` clients of `$3` commands each against app `$1`, and answer the peak number of
# children the daemon had while they ran.
storm() {
  local app=$1 dpid=$2 clients=$3 rounds=$4
  local script=$5
  local max=0 k i c
  local pids=()
  for ((c = 0; c < clients; c = c + 1)); do
    (
      for ((i = 0; i < rounds; i = i + 1)); do
        if [ $(((i + c) % 2)) = 0 ]; then
          timeout 30 "$PM3" restart "$app" >/dev/null 2>&1
        else
          timeout 30 "$PM3" stop "$app" >/dev/null 2>&1
        fi
      done
    ) &
    pids+=($!)
  done
  local running=1
  while [ "$running" = "1" ]; do
    running=0
    for c in "${pids[@]}"; do
      kill -0 "$c" 2>/dev/null && running=1
    done
    [ "$running" = "0" ] && break
    k=$(live_roots "$dpid" "$script")
    [ "${k:-0}" -gt "$max" ] && max=$k
    sleep 0.05
  done
  for c in "${pids[@]}"; do
    wait "$c" 2>/dev/null || true
  done
  printf '%s' "$max"
}

# The record has to agree with `/proc`: online iff its pid is alive, and never a live pid
# for a record that says stopped.
#
# Polled, not sampled once. `launching` and `stopping` are states a crash loop passes
# *through*: a single read of `status=launching pid=<alive>` is not a disagreement, and the
# first version of this read it as one and failed under the full suite's load — the same
# mistake twice already in this audit, a fixed sample of a cycling value.
settled_table() {
  "$PM3" list --json >"$work/table.json" 2>/dev/null || return 1
  python3 - "$work/table.json" <<'PY'
import json, os, sys
apps = json.load(open(sys.argv[1]))
for a in apps:
    if a["status"] not in ("online", "stopped", "errored"):
        sys.exit(1)  # in flight: not an answer yet
    alive = bool(a["pid"]) and os.path.isdir("/proc/%d" % a["pid"])
    if (a["status"] == "online") != alive:
        sys.exit(1)
PY
}

check_table() {
  local what=$1
  wait_until 20000 settled_table ||
    fail "$what: the table does not match what is running after 20s — $(python3 - "$work/table.json" <<'PY'
import json, sys
apps = json.load(open(sys.argv[1]))
print(" ".join("%s %s pid=%s alive=%s" % (
    a["name"], a["status"], a["pid"],
    bool(a["pid"]) and __import__("os").path.isdir("/proc/%d" % a["pid"])) for a in apps))
PY
)"
  python3 - "$work/table.json" "$what" <<'PY'
import json, sys
apps = json.load(open(sys.argv[1]))
print("  " + sys.argv[2] + ": " + ", ".join(
    f"{a['name']} {a['status']} pid={a['pid']}" for a in apps))
PY
}

require_pm3
mkdir -p "$PM3_HOME"

# 1. The monitor's memory restart, against three clients.
cat >"$work/grow.sh" <<'EOS'
#!/bin/bash
blob=$(head -c 90000000 /dev/zero | tr '\0' 'x')
while :; do sleep 0.1; done
EOS
chmod +x "$work/grow.sh"
"$PM3" start "$work/grow.sh" --name mg --max-memory-restart 20M --min-uptime 1000 \
  --max-restarts 100000 >/dev/null 2>&1 || fail "could not start mg"
sleep 2
wait_for_daemons 1 10000 || fail "no daemon after starting mg"
dpid=$(cat "$PM3_HOME/daemon.pid" 2>/dev/null)

peak=$(storm mg "$dpid" 3 20 "$work/grow.sh")
sleep 3
echo "  memory restart + 3 clients × 20 commands: peak children $peak"
[ "${peak:-0}" -le 1 ] ||
  fail "$peak children of the daemon during the storm: the monitor restarted an app a client was stopping"
check_table "after the memory-restart storm"

"$PM3" stop mg >/dev/null 2>&1 || fail "could not stop mg"
sleep 1
check_table "after stopping mg"

# 2. The supervisor's crash restart, against two clients. A crash loop never has a child to
#    count for long, so the count is a weak half here and the table is the strong one: the
#    end state must be one of the two the rules allow — stopped because the user asked, or
#    errored because the budget is spent and it is not to be resurrected — and never
#    `online` about a process that is gone.
rm -f "$work/grow.sh"
printf '#!/bin/sh\nexit 1\n' >"$work/crash.sh"
chmod +x "$work/crash.sh"
"$PM3" start "$work/crash.sh" --name cr --min-uptime 1000 --max-restarts 100000 \
  --restart-delay 200 >/dev/null 2>&1 || fail "could not start cr"
sleep 2
peak=$(storm cr "$dpid" 2 15 "$work/crash.sh")
sleep 3
echo "  crash loop + 2 clients × 15 commands: peak children $peak"
[ "${peak:-0}" -le 1 ] ||
  fail "$peak children of the daemon during the crash storm"
check_table "after the crash-loop storm"
# The two clients end on different commands — even and odd round counts — so whichever lands
# last decides: this used to read `online` and fail, which is a state `restart` legitimately
# leaves behind. The deterministic question is what a *stop* leaves: asked explicitly.
"$PM3" stop cr >/dev/null 2>&1 || fail "pm3 stop cr failed after the crash-loop storm"
wait_until 10000 status_is cr stopped || fail "cr is '$(field_of cr status)' after a stop"
status=$(field_of cr status)
case "$status" in
  stopped | errored) ;;
  *) fail "cr ended '$status': a stopped or errored app is not one that was stopped while crashing" ;;
esac
echo "  cr ended $status, which is a state the rules allow"

"$PM3" doctor >/dev/null 2>&1 || fail "doctor reports a problem after the storms"
"$PM3" kill >/dev/null 2>&1 || true
wait_for_no_daemon_within 30000 || fail "pm3 kill left a daemon behind"
pkill -9 -f -- "$work" 2>/dev/null || true
echo "OK: the daemon's own restarts and a client's commands leave one child and a table that names it"
