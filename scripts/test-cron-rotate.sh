#!/usr/bin/env bash
#
# End-to-end check on the cron side of log rotation: `rotate_interval` is a schedule
# the daemon evaluates every tick, and the one failure mode it has is silence. A
# scheduler that never fires looks exactly like a scheduler with nothing due, so the
# measurement has to wait out a real boundary rather than read the policy back.
#
# Usage: scripts/test-cron-rotate.sh [path-to-pm3]

set -uo pipefail
cd "$(dirname "$0")/.." || exit 1

PM3=${1:-_build/native/release/build/cmd/pm3/pm3.exe}

work=$(mktemp -d)
export PM3_HOME="$work/home"
mkdir -p "$PM3_HOME"

# shellcheck source=scripts/lib.sh
. "$(dirname "$0")/lib.sh"

app="$work/writer-$$.sh"
cat >"$app" <<'EOS'
#!/bin/sh
i=0
while :; do echo "line $i padding padding padding"; i=$((i+1)); sleep 0.05; done
EOS
chmod +x "$app"

cleanup() {
  pkill -9 -f "God Daemon ($PM3_HOME)" 2>/dev/null || true
  pkill -9 -f "$app" 2>/dev/null || true
  rm -rf "$work" "$app"
}
trap cleanup EXIT

fail() {
  echo "FAIL: $*" >&2
  echo "--- pm3.log tail ---" >&2; tail -8 "$PM3_HOME/pm3.log" >&2 || true
  ls -l "$PM3_HOME/logs" 2>/dev/null >&2 || true
  exit 1
}

echo "rotate_interval in $PM3_HOME"

"$PM3" set logrotate:max_size 200M >/dev/null 2>&1 || fail "could not set max_size"
# Every five seconds rather than once a minute: the subject here is that the *cron trigger*
# rotates and the live log resumes, and waiting out a minute boundary cost this suite up to
# fifty-nine seconds for that. `test-cron-restart.sh` still crosses a real minute boundary with a
# five-field pattern, so the minute form is covered where it costs a few seconds.
"$PM3" set logrotate:rotate_interval "*/5 * * * * *" >/dev/null 2>&1 ||
  fail "could not set rotate_interval"
shown=$("$PM3" logrotate 2>/dev/null | grep -E "rotate_interval" | head -1)
echo "  policy: $shown"
case "$shown" in
  *"*/5 * * * * *"*) ;;
  *) fail "rotate_interval did not survive the round trip to the config file: $shown" ;;
esac

# No alignment needed with a five-second trigger: the next fire is at most five seconds away.
now=$(date +%S)
"$PM3" start "$app" --name r1 >/dev/null 2>&1 || fail "could not start r1"
wait_for_status r1 online || fail "r1 did not come online"
sleep 2
before=$(find "$PM3_HOME/logs" -maxdepth 1 -name '*__*.log' 2>/dev/null | wc -l | tr -d ' ')

echo "  waiting for the five-second trigger (from ${now}s)…"
fired=0
for _ in $(seq 1 30); do
  sleep 1
  now=$(find "$PM3_HOME/logs" -maxdepth 1 -name '*__*.log' 2>/dev/null | wc -l | tr -d ' ')
  if [ "${now:-0}" -gt "${before:-0}" ]; then
    fired=1
    break
  fi
done
[ "$fired" = "1" ] ||
  fail "no rotation in a full minute with rotate_interval '0 * * * *': the cron trigger never fires"

# The rotated file is named for when it was cut, and it has bytes: an empty archive
# would mean the trigger fired but the file was rotated before anything was written.
new=$(find "$PM3_HOME/logs" -maxdepth 1 -name '*__*.log' -printf '%T@ %p\n' 2>/dev/null |
  sort -n | tail -1 | cut -d' ' -f2-)
[ -n "$new" ] || fail "the rotation reported nothing on disk"
[ "$(stat -c %s "$new")" -gt 0 ] || fail "$(basename "$new") is empty"
echo "  rotated: $(basename "$new") ($(stat -c %s "$new") bytes)"

# And the app kept writing into a fresh file: a rotation that stops the pump is worse
# than no rotation.
sleep 1
live="$PM3_HOME/logs/r1-out.log"
[ "$(stat -c %s "$live")" -gt 0 ] || fail "no new live log after the rotation"
st=$(status_of r1)
[ "$st" = "online" ] || fail "r1 is '$st' after the rotation"

"$PM3" kill >/dev/null 2>&1 || true
wait_for_no_daemon || fail "pm3 kill left a daemon behind"
echo "OK: a five-second cron trigger rotates, the archive has bytes, and the live log resumes"
