#!/usr/bin/env bash
#
# End-to-end check on the one failure log rotation exists to survive: the disk is
# full anyway.
#
# Two things have to be true at once. The daemon must keep supervising — a full log
# partition is a reason to drop log lines, not a reason to take every app down with
# it — and it must say what it dropped, because a silent gap in a log is
# indistinguishable from a quiet app.
#
# Both were measured before this test existed and both already held:
#
#     log write failed for .../f1-out.log: OSError(... No space left on device)
#     daemon alive while full: yes    app status while full: online
#     log writes to ... work again (2577888 bytes were dropped while the file ...)
#
# The first version of the measurement said the opposite of the last line — "no
# recovery line" — because its app wrote a fixed number of lines and then slept: it
# was not writing when the space came back, so there was nothing to recover. An app
# that never stops writing is the only way "logging resumed" means anything.
#
# The filesystem has to be small enough to fill, which needs a mount, which needs
# root. Without it this suite skips and says so rather than reporting a pass it did
# not earn.
#
# Usage: scripts/test-disk-full.sh [path-to-pm3]

set -uo pipefail

cd "$(dirname "$0")/.." || exit 1

PM3=${1:-_build/native/release/build/cmd/pm3/pm3.exe}

SUDO=""
if [ "$(id -u)" != "0" ]; then
  if command -v sudo >/dev/null 2>&1 && sudo -n true 2>/dev/null; then
    SUDO="sudo"
  else
    echo "SKIP: test-disk-full needs a tmpfs mount, so it needs root (or passwordless sudo)"
    exit 0
  fi
fi

work=$(mktemp -d)
export PM3_HOME="$work/home"
mnt="$work/disk"
app="$work/fast-$$.sh"
trap 'cleanup_work "$work"' EXIT

# shellcheck source=scripts/lib.sh
. "$(dirname "$0")/lib.sh"

require_pm3
mkdir -p "$mnt" || { echo "FAIL: cannot make $mnt" >&2; exit 1; }
$SUDO mount -t tmpfs -o size=1m tmpfs "$mnt" 2>/dev/null || {
  echo "SKIP: could not mount a tmpfs at $mnt"
  exit 0
}
# The tmpfs root is a *new* inode: the kernel makes it root-owned whatever the directory under
# it was, so `chmod 700` alone leaves the invoking user unable to write and the daemon fails with
# `logs/f1-out.log: Permission denied`. Measured as a non-root user on a machine with sudo; as
# root it worked, which is why this only ever failed in CI.
$SUDO chown "$(id -u):$(id -g)" "$mnt"
chmod 700 "$mnt"
mkdir -p "$PM3_HOME"
ln -s "$mnt" "$PM3_HOME/logs" 2>/dev/null || true

fail() {
  echo "FAIL: $*" >&2
  echo "--- pm3.log ---" >&2
  grep -E "failed|again" "$PM3_HOME/pm3.log" 2>/dev/null | tail -4 >&2 || true
  exit 1
}

echo "disk full in $mnt"

# No sleep in the loop: the writer has to still be writing when the disk fills and
# when the space returns, or the test measures a quiet app instead of a recovery.
cat >"$app" <<'EOS'
#!/bin/sh
i=0
while :; do
  echo "0123456789abcdef padding padding padding $i"
  i=$((i+1))
done
EOS
chmod +x "$app"

# The rotated log lives under `logs/`, which is the tmpfs; the state files stay in
# `$PM3_HOME`, so a full log disk does not also take the process table with it —
# that separation is the thing being trusted here.
"$PM3" set logrotate:max_size 400K >/dev/null 2>&1 || fail "could not set max_size"
"$PM3" set logrotate:compress true >/dev/null 2>&1 || fail "could not set compress"
"$PM3" start "$app" --name f1 >/dev/null 2>&1 || fail "could not start f1"
wait_for_status f1 online || fail "f1 did not come online"

# Fill it for real: wait for the daemon to report the write it could not make,
# rather than for a free-space threshold it may never reach.
filled=0
for _ in $(seq 1 200); do
  if grep -q "log write failed" "$PM3_HOME/pm3.log" 2>/dev/null; then
    filled=1
    break
  fi
  sleep 0.1
done
[ "$filled" = "1" ] || fail "the disk never filled, so this proves nothing"

# 1. The daemon survived the failure it just reported.
dpid=$(cat "$PM3_HOME/daemon.pid" 2>/dev/null || true)
if [ -z "$dpid" ] || ! kill -0 "$dpid" 2>/dev/null; then
  fail "the daemon died when the log disk filled"
fi
# 2. And so did the app: a full disk is not a reason to stop supervising.
status=$(status_of f1)
[ "$status" = "online" ] || fail "f1 is '$status' while the log disk is full"

# 3. Free the space under the writer, the way an operator would.
$SUDO rm -f "$mnt"/f1-out__*.log "$mnt"/f1-out__*.log.gz* 2>/dev/null || true

# 4. Logging resumes, and the daemon says how much it dropped — a gap that is
#    counted is a different thing from a gap that is silent.
recovered=0
for _ in $(seq 1 100); do
  if grep -q "work again" "$PM3_HOME/pm3.log" 2>/dev/null; then
    recovered=1
    break
  fi
  sleep 0.1
done
[ "$recovered" = "1" ] || fail "logging never recovered after the space came back"
grep -oE "work again \([0-9]+ bytes were dropped" "$PM3_HOME/pm3.log" |
  tail -1 | grep -qE '\([1-9][0-9]* bytes' ||
  fail "the recovery line does not say how much was dropped"

status=$(status_of f1)
[ "$status" = "online" ] || fail "f1 is '$status' after recovering from a full disk"

# 3. The process list itself. The dump lives in PM3_HOME, which is not the tmpfs unless the
#    whole home is; here the state directory is on the real disk, so this phase fills the tmpfs
#    with a second mount and points PM3_HOME at it for a fresh daemon — the same full disk, with
#    the one file that decides what `resurrect` brings back.
#
#    Measured before this: `pm3 start b` answered `started b (pm_id 1)` with exit 0 while the dump
#    on disk still listed only `a`, and the daemon log said nothing at all.
"$PM3" kill >/dev/null 2>&1 || true
wait_for_no_daemon || fail "pm3 kill left a daemon behind"

$SUDO umount "$mnt" 2>/dev/null || true
state_mnt="$work/state-disk"
mkdir -p "$state_mnt" || fail "cannot make $state_mnt"
$SUDO mount -t tmpfs -o size=1m tmpfs "$state_mnt" 2>/dev/null || {
  echo "SKIP: could not mount a second tmpfs for the state directory"
  exit 0
}
$SUDO chown "$(id -u):$(id -g)" "$state_mnt"
chmod 700 "$state_mnt"
export PM3_HOME="$state_mnt/home"
mkdir -p "$PM3_HOME"
cat >"$work/idle-$$.sh" <<'EOS'
#!/bin/sh
exec sleep 300
EOS
chmod 755 "$work/idle-$$.sh"
"$PM3" start "$work/idle-$$.sh" --name keep >/dev/null 2>&1 || fail "could not start keep"
wait_until 15000 status_is keep online || fail "keep did not come online"
# Fill it to the last byte: anything less and the small dump still fits, which is how the first
# version of this measurement "passed".
$SUDO dd if=/dev/zero of="$state_mnt/filler" bs=1k count=2048 2>/dev/null || true
"$PM3" start "$work/idle-$$.sh" --name lost1 >/dev/null 2>&1 || fail "the start failed outright"
"$PM3" start "$work/idle-$$.sh" --name lost2 >/dev/null 2>&1 || fail "the start failed outright"
wait_until 15000 grep -q "could not write" "$PM3_HOME/pm3.log" ||
  fail "a dump that could not be written was not reported — $(tail -2 "$PM3_HOME/pm3.log")"
saves=$(grep -c "could not write" "$PM3_HOME/pm3.log")
[ "$saves" -eq 1 ] || fail "the stale dump was reported $saves times; it should be said once"
dump=$(python3 - "$PM3_HOME/dump.json" <<'PY'
import json, sys
print(",".join(a["name"] for a in json.load(open(sys.argv[1]))))
PY
)
echo "$dump" | grep -q "keep" || fail "the dump lost the app that was there before the disk filled"
echo "$dump" | grep -q "lost1" && fail "the dump claims a record it could not have written"
echo "  a dump that could not be written: reported once, and the disk copy is stale"

$SUDO rm -f "$state_mnt/filler"
"$PM3" delete lost1 >/dev/null 2>&1 || true
wait_until 15000 grep -q "work again" "$PM3_HOME/pm3.log" ||
  fail "the recovery of the dump was not reported — $(tail -2 "$PM3_HOME/pm3.log")"
dump=$(python3 - "$PM3_HOME/dump.json" <<'PY'
import json, sys
print(",".join(a["name"] for a in json.load(open(sys.argv[1]))))
PY
)
echo "$dump" | grep -q "lost2" || fail "the dump is still stale after the space came back: $dump"
echo "  after the space came back: one recovery line and a current dump"

"$PM3" kill >/dev/null 2>&1 || true
wait_for_no_daemon || fail "pm3 kill left a daemon behind"
$SUDO umount "$state_mnt" 2>/dev/null || true

echo "OK: a full log disk drops lines, names the drop, and the daemon keeps supervising; a dump"
echo "    that cannot be written is named once and recovers"
