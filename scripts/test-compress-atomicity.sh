#!/usr/bin/env bash
#
# End-to-end check on how a compressed rotation reaches its name.
#
# `compress_file` used to stream straight into `<log>.log.gz`, so the archive name
# existed before the archive did. Measured: freezing the daemon the instant the
# name appeared left a 556KB `.gz` that `gzip -t` rejects — and `prune` counted it
# as one of `retain`, so a partial file could push a good archive out of the same
# window it was born in. Nothing in the name, the size or a directory listing says
# "not finished"; only `gzip -t` does, and only if someone runs it.
#
# So the bytes now go to `<log>.log.gz.tmp` and the name appears by rename. This
# test pins the half that is easy to get right by accident (a complete archive
# never fails `gzip -t`) and the half that is easy to forget: a daemon killed
# mid-stream leaves a `.tmp`, and the next boot has to sweep it, because a
# `.gz.tmp` under `logs/` is abandoned by definition — the encoder that owned it
# died with the process.
#
# Usage: scripts/test-compress-atomicity.sh [path-to-pm3]

set -euo pipefail

cd "$(dirname "$0")/.."

PM3=${1:-_build/native/release/build/cmd/pm3/pm3.exe}

work=$(mktemp -d)
export PM3_HOME="$work/home"
app="$work/fat-$$.sh"
trap 'pkill -9 -f "God Daemon ($PM3_HOME)" 2>/dev/null || true; pkill -9 -f "$app" 2>/dev/null || true; rm -rf "$work"' EXIT

# shellcheck source=scripts/lib.sh
. "$(dirname "$0")/lib.sh"

require_pm3

fail() {
  echo "FAIL: $*" >&2
  ls -l "$PM3_HOME/logs" >&2 || true
  # The daemon's own log, because "g1 is not online" has at least three causes
  # (never launched, launched and exited, launched and not yet noticed) and the
  # next person should not have to re-run this suite to learn which one it was.
  echo "--- pm3.log tail ---" >&2
  tail -12 "$PM3_HOME/pm3.log" >&2 || true
  exit 1
}

echo "compress atomicity in $PM3_HOME"

# ~67MB of text: one line is 56 bytes, so 1.2M lines clears the 50MB threshold
# below with room to spare, and takes a few seconds to write. Quoted heredoc, so
# `$i` is the app's loop counter rather than this script's.
cat >"$app" <<'EOS'
#!/bin/sh
i=0
while [ $i -lt 1200000 ]; do
  echo "0123456789abcdef0123456789abcdef padding padding $i"
  i=$((i+1))
done
exec sleep 300
EOS
chmod +x "$app"

"$PM3" set logrotate:max_size 200M >/dev/null 2>&1 || fail "could not set max_size"
"$PM3" set logrotate:compress true >/dev/null 2>&1 || fail "could not set compress"
"$PM3" start "$app" --name g1 >/dev/null 2>&1 || fail "could not start g1"
wait_for_status g1 online || fail "g1 did not come online"

# Wait for a log big enough that compressing it is not instantaneous.
for _ in $(seq 1 400); do
  bytes=$(du -sb "$PM3_HOME/logs" 2>/dev/null | cut -f1)
  [ "${bytes:-0}" -gt 50000000 ] && break
  sleep 0.25
done
[ "${bytes:-0}" -gt 50000000 ] || fail "g1 never produced a log worth compressing"

"$PM3" reloadLogs >/dev/null 2>&1 || fail "could not rotate"
# The pid comes from `daemon.pid`, not from `pgrep`. `pgrep -f "God Daemon (…)"`
# reads the parentheses as a regex group, so it matches the title *without* them
# and finds nothing — the same mistake made the "no daemon left behind" assertion
# in `test-connection-flood.sh` true no matter what. `daemon.pid` is the answer
# the daemon itself wrote.
dpid=$(cat "$PM3_HOME/daemon.pid" 2>/dev/null || true)
[ -n "$dpid" ] || fail "no daemon.pid to read the daemon's pid from"
kill -0 "$dpid" 2>/dev/null || fail "daemon.pid names $dpid, which is not running"

# Freeze the moment the temp name appears: that is the middle of the stream.
#
# The poll is a glob, not `ls`: the window is a few tens of milliseconds (this text
# compresses at roughly 1GB/s), and an `ls` per attempt spends a fork and an exec
# inside the window it is trying to catch. Glob expansion is the shell's own work,
# so the loop runs thousands of times per window instead of dozens.
frozen=0
attempt=0
while [ "$attempt" -lt 200000 ]; do
  set -- "$PM3_HOME"/logs/*.gz.tmp
  if [ -e "$1" ]; then
    kill -STOP "$dpid" 2>/dev/null && frozen=1
    break
  fi
  attempt=$((attempt + 1))
done
[ "$frozen" = "1" ] ||
  fail "no .gz.tmp ever appeared: either the compressor still writes under the final name, or it finished before the poll caught it (attempt=$attempt)"
sleep 0.3

# The property: while the stream is in flight, nothing has the archive's name.
# `find -printf` rather than `ls -t`: a rotated name can contain anything the app
# name can, and sorting by mtime needs the timestamp, not the output order.
newest_by_mtime() {
  find "$1" -maxdepth 1 -name "$2" -printf '%T@ %p\n' 2>/dev/null |
    sort -n | tail -1 | cut -d' ' -f2-
}
if [ -n "$(newest_by_mtime "$PM3_HOME/logs" '*.log.gz')" ]; then
  # A *previous* rotation may legitimately have finished; only a `.gz` newer than
  # the frozen one would mean the name precedes the bytes.
  newest=$(newest_by_mtime "$PM3_HOME/logs" '*.log.gz')
  if [ "$newest" -nt "$(newest_by_mtime "$PM3_HOME/logs" '*.gz.tmp')" ]; then
    fail "$(basename "$newest") has the archive name while its bytes are still streaming"
  fi
fi
tmp=$(newest_by_mtime "$PM3_HOME/logs" '*.gz.tmp')
[ -n "$tmp" ] || fail "the temp name vanished before the test could look at it"
# Deliberately no assertion on the temp's size. The first version asserted it was
# non-empty and failed in a full run on a 0-byte temp: the poll had caught the file
# at the instant `open` created it, before the encoder wrote anything, which is a
# legal moment — the bytes were not there yet because they had not been written
# yet. The property is that the *archive's* name is absent while the stream is in
# flight, and that is asserted above; requiring the temp to have grown would only
# assert that the test looked late enough.

# A hard kill mid-stream leaves the temp behind — that is the case the next boot
# has to clean, and it is why this half of the test needs a real SIGKILL.
kill -9 "$dpid" 2>/dev/null || true
pkill -9 -f "$app" 2>/dev/null || true
sleep 0.5
wait_for_no_daemon || fail "a daemon survived SIGKILL"
ls "$PM3_HOME"/logs/*.gz.tmp >/dev/null 2>&1 ||
  fail "SIGKILL left no temp, so the sweep below proves nothing"

# Every archive that does carry the name must be whole.
for f in "$PM3_HOME"/logs/*.log.gz; do
  [ -e "$f" ] || continue
  gzip -t "$f" 2>/dev/null || fail "$(basename "$f") is not a valid archive"
done

# The next daemon sweeps the abandoned temp; nothing else would ever remove it.
"$PM3" list >/dev/null 2>&1 || fail "list failed after the hard kill"
sleep 1
if ls "$PM3_HOME"/logs/*.gz.tmp >/dev/null 2>&1; then
  fail "a .gz.tmp from the killed daemon survived the next boot"
fi

# And the app it was compressing for still comes back.
"$PM3" resurrect >/dev/null 2>&1 || fail "could not resurrect after the hard kill"
wait_for_status g1 online || fail "g1 is not online after a resurrect"
"$PM3" kill >/dev/null 2>&1 || true
wait_for_no_daemon || fail "pm3 kill left a daemon behind"

echo "OK: the archive name appears only when whole, and a killed temp is swept"
