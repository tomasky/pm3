#!/usr/bin/env bash
#
# End-to-end check on names that do not fit the column.
#
# `list` cuts at 38 characters of content plus `…`, which is PM2's `fitColumn` — a
# display decision. The question is what the table hands back, because it is the only
# place most operators read a name from. Measured, for a 45-character app:
#
#     list shows: 'wwww…www…' (40 chars)
#     pm3 stop <the 38 characters shown> → pm3: no such process, exit 1
#
# — true, and useless: the app was one character away from the name on screen, and the
# only way to learn the rest was `pm3 list --json`. So the refusal now says where the
# rest is, without changing what is selected. An exact match is never a prefix of
# itself, so `pm3 stop worker` still leaves `worker-extra` alone, which is measured here
# too: a hint is not worth a stop that hits the wrong app.
#
# State is read from `pm3 list --json`, never from the table: the table is the thing
# under test, so reading it back would make a cut name look like a missing app — which
# is exactly the bug this suite exists to keep visible.
#
# Usage: scripts/test-long-names.sh [path-to-pm3]

set -uo pipefail

cd "$(dirname "$0")/.." || exit 1

PM3=${1:-_build/native/release/build/cmd/pm3/pm3.exe}

work=$(mktemp -d)
export PM3_HOME="$work/home"
app="$work/app-$$.sh"
trap 'pkill -9 -f "God Daemon ($PM3_HOME)" 2>/dev/null || true; pkill -9 -f "$app" 2>/dev/null || true; rm -rf "$work"' EXIT

# shellcheck source=scripts/lib.sh
. "$(dirname "$0")/lib.sh"

require_pm3
mkdir -p "$PM3_HOME"
printf '#!/bin/sh\nexec sleep 300\n' >"$app"
chmod +x "$app"

fail() {
  echo "FAIL: $*" >&2
  echo "--- pm3.log tail ---" >&2
  tail -6 "$PM3_HOME/pm3.log" >&2 || true
  exit 1
}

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

echo "long names in $PM3_HOME"

long=$(printf 'w%.0s' $(seq 1 45))
"$PM3" start "$app" --name "$long" >/dev/null 2>&1 ||
  fail "could not start a 45-character name"
sleep 1
[ "$(field "$long" status)" = "online" ] ||
  fail "a 45-character name did not come online, so the rest of this proves nothing"
echo "  started: 45 characters, online"

# The table cuts it, and the cut is the fixed width it claims to be.
shown=$("$PM3" list 2>/dev/null | grep -F 'wwww' | head -1 |
  awk -F'│' '{print $3}' | sed 's/^ *//;s/ *$//')
# The width is measured in characters, not bytes: `${#shown}` counts bytes in the C
# locale, and `…` is three of them, so the first version of this line read a correct
# 38-wide cut as 40 and called it a bug.
width=$(printf '%s' "$shown" | python3 -c 'import sys; print(len(sys.stdin.read()))')
echo "  list shows: '${shown}' (${width} chars)"
case "$shown" in
  *…*) ;;
  *) fail "a 45-character name was not cut in the table: '$shown'" ;;
esac
[ "$width" = "38" ] ||
  fail "the cut is ${width} characters; PM2's fitColumn is 38 including the ellipsis"

# Typing what the table shows: refused, and the refusal says where the rest of the
# name is. The app must not move.
trunc=${shown%…}
out=$(timeout 30 "$PM3" stop "$trunc" 2>&1) && code=0 || code=$?
echo "  stop the cut name → exit=$code: $(echo "$out" | head -1 | cut -c1-100)"
[ "$code" = "1" ] || fail "stop with a name that does not exist exited $code, expected 1"
case "$out" in
  *"38 characters"*) ;;
  *) fail "the refusal does not say the table cut the name: $out" ;;
esac
case "$out" in
  *"$long"*) ;;
  *) fail "the refusal does not name the full app: $out" ;;
esac
[ "$(field "$long" status)" = "online" ] ||
  fail "a stop with a cut name touched the real app (now '$(field "$long" status)')"
echo "  the real app is still online"

# The full name works, which is the point of saying it.
"$PM3" stop "$long" >/dev/null 2>&1 || fail "could not stop the app by its full name"
sleep 0.5
[ "$(field "$long" status)" = "stopped" ] || fail "the full name did not stop the app"
echo "  the full name stops it"

# A prefix is not a name: the hint must not have become a match.
"$PM3" start "$app" --name worker >/dev/null 2>&1 || fail "could not start worker"
"$PM3" start "$app" --name worker-extra >/dev/null 2>&1 ||
  fail "could not start worker-extra"
sleep 1
"$PM3" stop worker >/dev/null 2>&1 || fail "could not stop worker"
sleep 0.5
[ "$(field worker status)" = "stopped" ] || fail "worker is not stopped"
[ "$(field worker-extra status)" = "online" ] ||
  fail "stopping 'worker' also stopped 'worker-extra' ($(field worker-extra status)): a prefix was read as a name"
echo "  'stop worker' left worker-extra online"

# And the hard ceiling is a refusal, not a truncation: 64 bytes is the name.
too_long=$(printf 'y%.0s' $(seq 1 65))
out=$(timeout 30 "$PM3" start "$app" --name "$too_long" 2>&1) && code=0 || code=$?
echo "  65 characters → exit=$code: $(echo "$out" | head -1 | cut -c1-80)"
[ "$code" = "1" ] || fail "a 65-character name exited $code; the ceiling is a refusal"
case "$out" in
  *"64"*) ;;
  *) fail "the refusal does not name the ceiling: $out" ;;
esac

"$PM3" kill >/dev/null 2>&1 || true
wait_for_no_daemon || fail "pm3 kill left a daemon behind"
for p in $(pgrep -f "$app" || true); do kill -9 "$p" 2>/dev/null; done

echo "OK: the table cuts, the cut name names the full one, a prefix is not a name, and 64 is the ceiling"
