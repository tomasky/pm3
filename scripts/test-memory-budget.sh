#!/usr/bin/env bash
#
# End-to-end check that a memory restart pays for itself.
#
# `max_restarts` is a budget for restarts, and a run that ended is the thing that
# spends it. In PM2 the increment lives in `HandleExit`, so a reload — which is what
# `max_memory_restart` triggers — has no separate door out of the budget: a hungry app
# that dies to its limit before `min_uptime` spends it like a crash and eventually
# becomes `errored`, while one whose runs last longer than `min_uptime` does not and
# keeps restarting for as long as it keeps growing.
#
# Ours had the second half by accident and not the first. Measured, `min_uptime =
# 10000`, `max_restarts = 2` and a limit the app always crosses:
#
#     status=online restarts=8 unstable=0
#
# Eight restarts, the budget untouched: `restart_managed` added to `restarts` itself
# instead of going through `record_restart`, so the number a user watches went up while
# the number that decides anything stayed at zero. `max_restarts` was not a limit at
# all for the memory path — a supervisor that restarts a growing app forever.
#
# Both halves are measured here, because each one is the other's false pass. A test
# that only watches the budget being spent passes if the supervisor stops *all* memory
# restarts; a test that only watches the app keep going passes if the budget is never
# read. The two apps are the same size and differ only in `min_uptime`, so the rule
# under test is the only thing that separates them.
#
# Usage: scripts/test-memory-budget.sh [path-to-pm3]

set -uo pipefail

cd "$(dirname "$0")/.." || exit 1

PM3=${1:-_build/native/release/build/cmd/pm3/pm3.exe}

work=$(mktemp -d)
export PM3_HOME="$work/home"
app="$work/fat-$$.sh"
trap 'pkill -9 -f "God Daemon ($PM3_HOME)" 2>/dev/null || true; pkill -9 -f "$app" 2>/dev/null || true; rm -rf "$work"' EXIT

# shellcheck source=scripts/lib.sh
. "$(dirname "$0")/lib.sh"

require_pm3
mkdir -p "$PM3_HOME"

fail() {
  echo "FAIL: $*" >&2
  echo "--- pm3.log tail ---" >&2
  tail -8 "$PM3_HOME/pm3.log" >&2 || true
  pkill -9 -f "God Daemon ($PM3_HOME)" 2>/dev/null || true
  pkill -9 -f "$app" 2>/dev/null || true
  exit 1
}

# The daemon's answer, not the dump's stale sample.
field() {
  "$PM3" list --json 2>/dev/null |
    python3 -c "
import json, sys
for a in json.load(sys.stdin):
    if a.get('name') == sys.argv[1]:
        print(a.get(sys.argv[2]))
        break
" "$1" "$2"
}

cat >"$app" <<'EOS'
#!/bin/bash
blob=$(head -c 90000000 /dev/zero | tr '\0' 'x')
while :; do sleep 0.1; done
EOS
chmod +x "$app"

echo "memory restarts and the budget in $PM3_HOME"

# 1. Runs shorter than `min_uptime`: every memory restart is unstable, so the budget
#    runs out at `max_restarts` and the app is errored rather than restarted again.
"$PM3" start "$app" --name unst --max-memory-restart 20M --min-uptime 10000 \
  --max-restarts 2 >/dev/null 2>&1 || fail "could not start unst"
wait_for_status unst online || fail "unst did not come online"
# Polled for the end state, not sampled at a fixed offset: in this regime `stopping` is
# a normal place for the app to be, and a single read at 16s can land in it. The claim
# is that the budget *stops* the app, which means `errored` is eventually true, not that
# it is true at one instant chosen in advance.
for _ in $(seq 1 80); do
  st=$(status_of unst)
  [ "$st" = "errored" ] && break
  sleep 0.25
done
u=$(field unst unstable_restarts)
r=$(field unst restarts)
echo "  min_uptime=10000, max_restarts=2 → status=$st restarts=$r unstable=$u"
[ "${u:-0}" -gt 0 ] ||
  fail "a memory restart inside min_uptime did not spend the unstable budget (unstable=${u:-0}): restarts went up, the budget did not"
[ "$st" = "errored" ] ||
  fail "an app restarted past max_restarts unstable times is '$st' after 20s, not errored: the budget does not stop it"
[ "${r:-0}" -le 3 ] ||
  fail "the budget stopped nothing: ${r} restarts against max_restarts=2"

# And the budget is not a trap. An operator who fixes the app has to be able to bring
# it back: measured, `pm3 restart` on the errored app gives `online restarts=1
# unstable=0` — a fresh budget, not one already spent — and six seconds later it has
# spent that one too (`errored restarts=3 unstable=2`). A budget only `pm3 delete`
# could clear would make an automatic restart limit into a manual data loss.
"$PM3" restart unst >/dev/null 2>&1 ||
  fail "pm3 restart failed on an app the budget had stopped"

# The reset is a *low* counter, visible in a window rather than at an instant: after
# `restart` the app climbs from 0 again, and the first sample can already be mid-cycle
# (`status=stopping`, or `unstable=1` if a monitor tick landed first). So the window is
# sampled and the minimum is what proves the reset — `restarts` falling below the
# `max_restarts=2` it had reached is the budget starting over.
min_r=99
min_u=99
for _ in $(seq 1 40); do
  r=$(field unst restarts)
  u=$(field unst unstable_restarts)
  [ "${r:-99}" -lt "$min_r" ] && min_r=${r:-99}
  [ "${u:-99}" -lt "$min_u" ] && min_u=${u:-99}
  sleep 0.1
done
echo "  after a manual restart → lowest seen restarts=$min_r unstable=$min_u (fresh budget)"
[ "$min_r" -lt 2 ] ||
  fail "a manual restart did not reset restarts (lowest seen ${min_r}, it had reached 2)"
[ "$min_u" -lt 2 ] ||
  fail "a manual restart did not start from a fresh budget (lowest unstable seen ${min_u})"

# And the fresh budget is spent again: the rule still applies, so the app returns to
# `errored` with `max_restarts` unstable restarts against it.
for _ in $(seq 1 160); do
  st=$(status_of unst)
  [ "$st" = "errored" ] && break
  sleep 0.25
done
u=$(field unst unstable_restarts)
r=$(field unst restarts)
echo "  after the fresh budget → status=$st restarts=$r unstable=$u"
[ "$st" = "errored" ] ||
  fail "the fresh budget was not spent again ('$st' after 40s): a manual restart may be clearing the rule and not only the count"

# 2. Runs longer than `min_uptime`: stable, so the budget resets and the app keeps
#    going. Not a bug — PM2's rule — but it is the half that would hide one.
#
# The daemon has to be gone before its home is: `rm -rf` under a live daemon leaves it
# holding a directory that no longer exists, and the next start then fails for a reason
# that has nothing to do with what is being measured.
"$PM3" kill >/dev/null 2>&1 || true
wait_for_no_daemon || fail "pm3 kill left a daemon behind before the second half"
sleep 0.3
rm -rf "$PM3_HOME"
mkdir -p "$PM3_HOME"

"$PM3" start "$app" --name stab --max-memory-restart 20M --max-restarts 2 \
  >/dev/null 2>&1 || fail "could not start stab"
wait_for_status stab online || fail "stab did not come online"

# Sampled, not read once. An app that crosses its memory limit every second is *in the
# restart cycle* most of the time: measured over 56 samples at 250ms, `online` 40,
# `stopping` 15, `stopped` 1 — so a single sample taken after a fixed sleep reads
# `stopping` about a quarter of the time and calls a correct supervisor stuck. That is
# exactly what happened: this assertion passed three runs in a row and then failed with
# `stab is 'stopping' though its runs are stable` while `restarts=3 unstable=0` — an
# app measured mid-stop, on its way back up.
#
# What the suite can honestly claim is about the whole window, not an instant of it:
# the budget never moves (runs are longer than `min_uptime`, so they are stable), the
# status is never `errored` (the budget never stopped it), and restarts keep climbing
# (it keeps going). The final `online` is a *reachable* state, so it is polled for
# rather than asserted from one read.
echo "  min_uptime=1000,  max_restarts=2 — sampling for 10s"
stab_last=""
stab_unstable_bad=""
stab_errored=""
for _ in $(seq 1 40); do
  st=$(status_of stab)
  u=$(field stab unstable_restarts)
  r=$(field stab restarts)
  [ "${u:-0}" = "0" ] || stab_unstable_bad="${stab_unstable_bad} ${u}"
  [ "$st" != "errored" ] || stab_errored="yes"
  stab_last="status=$st restarts=$r unstable=$u"
  sleep 0.25
done
echo "  after 10s of samples → $stab_last"
[ -z "$stab_unstable_bad" ] ||
  fail "a run longer than min_uptime counted as unstable (unstable was${stab_unstable_bad}): stable runs must not spend the budget"
[ -z "$stab_errored" ] ||
  fail "the status reached 'errored' although every run was longer than min_uptime: the budget stopped a stable app"
[ "${r:-0}" -gt 2 ] ||
  fail "a stable app was left at ${r:-0} restart(s) against max_restarts=2, though its runs are longer than min_uptime"
# It comes back up: poll for `online` instead of reading the cycle at one instant.
wait_for_status stab online || fail "stab never returned to online after its last restart"

"$PM3" kill >/dev/null 2>&1 || true
wait_for_no_daemon || fail "pm3 kill left a daemon behind"
for p in $(pgrep -f "$app" || true); do kill -9 "$p" 2>/dev/null; done

echo "OK: a memory restart spends the unstable budget exactly when PM2's rule says it does"
