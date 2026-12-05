#!/usr/bin/env bash
#
# End-to-end check on how long `daemon.token` lives, because the answer decides what
# `pm3 kill` means after a token leaks.
#
# Measured: the token outlives the daemon. `pm3 kill` leaves `daemon.token` byte for byte,
# the next daemon **adopts** it, and a request carrying the token from before the kill is
# answered — `scripts/token_probe.py` exits 1 on that pair, where 0 means "old refused, new
# accepted". Adoption is deliberate: it lets `pm3 doctor --fix` kill a daemon without locking
# every client out, and the token belongs to the state directory rather than to one process.
# The code said otherwise — `cmd_update` claimed "the token dies with the daemon that held
# it" — and a comment that says a leaked secret is dead when it is not is worse than no
# comment.
#
# So the rule this pins is the two-step one:
#
#   `pm3 kill`    keeps the token, and the old one still drives the next daemon
#   `pm3 update`  rotates it, and the old one is refused afterwards
#
# Both halves are needed. Only checking `update` would pass on a build that rotated on every
# start (and broke `doctor --fix`); only checking `kill` would pass on a build where nothing
# ever rotates.
#
# Usage: scripts/test-token-lifetime.sh [path-to-pm3]

set -uo pipefail

cd "$(dirname "$0")/.." || exit 1

PM3=${1:-_build/native/release/build/cmd/pm3/pm3.exe}
HERE=$(cd "$(dirname "$0")" && pwd)

work=$(mktemp -d)
export PM3_HOME="$work/home"
cleanup() {
  local d
  for d in $(daemon_pids); do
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
  echo "  daemons for this home: $(daemon_pids)" >&2
  echo "--- pm3.log tail ---" >&2
  tail -8 "$PM3_HOME/pm3.log" >&2 || true
  exit 1
}

no_daemon_left() { [ "$(daemon_count_exact)" = "0" ]; }

# Ask the daemon a question with a token, and answer whether it was accepted. The same
# question `token_probe.py` asks, without its expectation: here both answers are wanted.
token_accepted() {
  python3 - "$1" "$2" "$3" <<'PY'
import json, socket, sys
port, token, want = int(sys.argv[1]), sys.argv[2], sys.argv[3]
s = socket.create_connection(("127.0.0.1", port), timeout=5)
s.sendall((json.dumps({"cmd": "version", "args": [], "opts": {}, "flags": {}, "token": token}) + "\n").encode())
line = s.recv(4096).decode()
ok = '"ok":true' in line.replace(" ", "")
sys.exit(0 if ok == (want == "yes") else 1)
PY
}

require_pm3
mkdir -p "$PM3_HOME"
printf '#!/bin/sh\nexec sleep 300\n' >"$work/a.sh"
chmod +x "$work/a.sh"
"$PM3" start "$work/a.sh" --name a >/dev/null 2>&1 || fail "could not start a"
wait_until 10000 status_is a online || fail "a did not come online"

token_before=$(cat "$PM3_HOME/daemon.token")
port_before=$(cat "$PM3_HOME/daemon.port")
[ -n "$token_before" ] || fail "no daemon.token after a start"
echo "  started: token ${token_before:0:12}… on port $port_before"

# 1. `kill` keeps it, and the old token still drives the next daemon.
"$PM3" kill >/dev/null 2>&1 || fail "kill failed"
wait_until 15000 no_daemon_left || fail "kill left a daemon"
[ -f "$PM3_HOME/daemon.token" ] || fail "kill deleted daemon.token: adoption is what keeps doctor --fix from locking clients out"
[ "$(cat "$PM3_HOME/daemon.token")" = "$token_before" ] ||
  fail "kill changed daemon.token; measured intent is that the token belongs to the directory"

"$PM3" resurrect >/dev/null 2>&1 || fail "resurrect failed"
wait_until 10000 status_is a online || fail "a did not come back"
port_after=$(cat "$PM3_HOME/daemon.port")
token_accepted "$port_after" "$token_before" yes ||
  fail "the pre-kill token was refused by the next daemon: the measured behaviour is that it is adopted"
echo "  kill: token kept, and the pre-kill token still drives the new daemon on port $port_after"

# 2. `update` rotates it, and the old token is refused afterwards. `token_probe.py` asks with
#    the old one and with the new one and exits 0 only when the first is refused and the
#    second accepted — which is also the check that the new daemon is not refusing everyone.
"$PM3" update >"$work/out" 2>&1 || fail "update failed: $(grep -v '^[│├└┌]' "$work/out" | tail -2)"
token_after=$(cat "$PM3_HOME/daemon.token")
port_new=$(cat "$PM3_HOME/daemon.port")
[ "$token_after" != "$token_before" ] ||
  fail "update did not rotate the token: it is the one place a leaked token is invalidated"
python3 "$HERE/token_probe.py" "$port_new" "$token_before" "$token_after" ||
  fail "after update the old token is still accepted (token_probe exits 0 only when it is refused)"
echo "  update: token rotated, the pre-update token is refused and the new one works"

"$PM3" kill >/dev/null 2>&1 || true
wait_until 15000 no_daemon_left || fail "kill left a daemon at the end"
echo "OK: kill keeps the token on purpose, update is what invalidates it, and the old one is refused only after update"
