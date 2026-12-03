#!/usr/bin/env bash
#
# End-to-end check on what the state directory hands out, and to whom.
#
# The credential for the daemon is the state directory: `0700`, with the token
# inside it `0600`. Neither is much of a promise on its own — permission bits
# mean nothing on a filesystem that ignores them, and a copy (`tar`, a backup,
# an image layer) carries whatever mode was baked in. What this test pins is
# the part that is in our hands: the daemon must narrow the modes itself, and
# the files it writes must not hold a secret at a mode that outlives the
# directory.
#
# `dump.json` is the case that mattered: it was written `0644` while carrying
# each app's `env` verbatim, so a copy of a state directory leaked the database
# password of every managed app — without the token being involved at all.
#
# Usage: scripts/test-state-permissions.sh [path-to-pm3]

set -euo pipefail

cd "$(dirname "$0")/.."

PM3=${1:-_build/native/release/build/cmd/pm3/pm3.exe}

work=$(mktemp -d)
export PM3_HOME="$work/home"
app="$work/app-$$.sh"
secret="pm3-test-secret-$$"
trap 'pkill -f "God Daemon ($PM3_HOME)" 2>/dev/null || true; rm -rf "$work"' EXIT

# shellcheck source=scripts/lib.sh
. "$(dirname "$0")/lib.sh"

require_pm3
write_sleep_app "$app"

fail() {
  echo "FAIL: $*" >&2
  ls -la "$PM3_HOME" >&2 || true
  exit 1
}

# `stat -c` is GNU, `stat -f` is BSD; ask each for the mode as octal.
mode_of() {
  stat -c %a "$1" 2>/dev/null || stat -f %Lp "$1" 2>/dev/null
}

echo "state permissions in $PM3_HOME"

"$PM3" start "$app" --name s1 --env "DB_PASSWORD=$secret" >/dev/null 2>&1 ||
  fail "could not start s1"
wait_for_status s1 online || fail "s1 did not come online"

[ "$(mode_of "$PM3_HOME")" = "700" ] ||
  fail "state directory is $(mode_of "$PM3_HOME"), expected 700"
[ "$(mode_of "$PM3_HOME/daemon.token")" = "600" ] ||
  fail "daemon.token is $(mode_of "$PM3_HOME/daemon.token"), expected 600"
[ "$(mode_of "$PM3_HOME/dump.json")" = "600" ] ||
  fail "dump.json is $(mode_of "$PM3_HOME/dump.json"), expected 600 (it carries app env)"

# One rule, no exceptions: `0700` and `0600` for everything pm3 writes. The files
# were `0644` and `logs/` was `0755`; the point is not the directory they sit in
# but the copy that leaves it, which keeps their modes and not its own.
# Directories are `0700` and files are `0600`: a directory needs its execute bit
# to be traversed, so it is not one rule for both.
for path in \
  "$PM3_HOME/daemon.port:600" \
  "$PM3_HOME/daemon.pid:600" \
  "$PM3_HOME/pm3.log:600" \
  "$PM3_HOME/logs:700" \
  "$PM3_HOME/logs/s1-out.log:600" \
  "$PM3_HOME/logs/s1-err.log:600"; do
  name=${path%:*}
  want=${path##*:}
  [ -e "$name" ] || fail "missing ${name#"$PM3_HOME"/}"
  [ "$(mode_of "$name")" = "$want" ] ||
    fail "${name#"$PM3_HOME"/} is $(mode_of "$name"), expected $want"
done

# The secret has to actually be in the dump for the mode to mean anything;
# otherwise this test would pass on a dump that simply forgot the env.
grep -q "$secret" "$PM3_HOME/dump.json" ||
  fail "dump.json does not carry the app env, so the 600 assertion proves nothing"

# The token is a per-request credential: it must not be in the dump, in the
# daemon's log, or in any argv or environment a local user can read.
token=$(cat "$PM3_HOME/daemon.token")
[ "$(printf '%s' "$token" | wc -c)" -ge 32 ] || fail "token is shorter than 32 bytes"
grep -q "$token" "$PM3_HOME/dump.json" && fail "the token is in dump.json"
grep -q "$token" "$PM3_HOME/pm3.log" && fail "the token is in pm3.log"
for f in /proc/[0-9]*/cmdline /proc/[0-9]*/environ; do
  grep -qa "$token" "$f" 2>/dev/null && fail "the token is in $f"
done

# A user who is neither the owner nor root must be refused by the filesystem,
# not by luck. Only meaningful when this test runs as root.
if [ "$(id -u)" = "0" ] && id nobody >/dev/null 2>&1; then
  if runuser -u nobody -- cat "$PM3_HOME/daemon.token" >/dev/null 2>&1; then
    fail "nobody can read the token"
  fi
  if runuser -u nobody -- ls "$PM3_HOME" >/dev/null 2>&1; then
    fail "nobody can list the state directory"
  fi
fi

# The daemon has to keep working after the modes are narrowed: a `0600` dump is
# still written by every `pm3 save`, and the next boot has to read it back.
"$PM3" save >/dev/null 2>&1 || fail "pm3 save failed after narrowing the dump"
[ "$(mode_of "$PM3_HOME/dump.json")" = "600" ] ||
  fail "dump.json went back to $(mode_of "$PM3_HOME/dump.json") after a save"

"$PM3" kill >/dev/null 2>&1 || true
wait_for_no_daemon || fail "pm3 kill left a daemon behind before the resurrect"
"$PM3" resurrect >/dev/null 2>&1 || fail "could not resurrect from a 0600 dump"
wait_for_status s1 online || fail "s1 is not online after a resurrect from a 0600 dump"
# The env came back too, not just the name.
grep -q "$secret" "$PM3_HOME/dump.json" || fail "resurrect lost the app env"

"$PM3" kill >/dev/null 2>&1 || true

# `pm3 update` is the rotation, by design: folding it in means the sequence after
# finding `daemon.token` in a backup is a command the operator already runs.
before=$(cat "$PM3_HOME/daemon.token")
"$PM3" update >/dev/null 2>&1 || fail "pm3 update failed"
wait_for_status s1 online || fail "s1 is not online after pm3 update"
after=$(cat "$PM3_HOME/daemon.token")
[ "$before" != "$after" ] || fail "pm3 update kept the old token"
[ "$(mode_of "$PM3_HOME/daemon.token")" = "600" ] ||
  fail "the rotated token is $(mode_of "$PM3_HOME/daemon.token"), expected 600"

# The old token must be dead, not merely superseded on disk: a client that kept
# a copy of it has to be refused by the daemon now.
port=$(cat "$PM3_HOME/daemon.port")
python3 scripts/token_probe.py "$port" "$before" "$after" ||
  fail "a rotated-out token was still accepted"

status=$("$PM3" list 2>/dev/null | grep ' s1 ' | grep -oE 'online|stopped|stopping|errored' | head -1)
[ "$status" = "online" ] || fail "s1 is '$status' after the token rotation"
"$PM3" doctor >/dev/null 2>&1 || fail "doctor reports a problem after the rotation"
[ ! -e "$PM3_HOME/.pm3-doctor-probe" ] || fail "doctor left its probe file behind"

# `daemon.port`, `daemon.pid` and `daemon.token` are written to `<name>.tmp` and
# renamed over, so a reader never sees an empty file that reads as "no daemon".
# A temporary that survives is a rename that never happened.
for leftover in "$PM3_HOME"/*.tmp; do
  # `[ -e ] && fail` reads as a guard and is not one under `set -e`: the list's
  # status when the file is absent is 1, and an `&&` list at the end of a loop
  # body is a failure like any other. The `if` cannot be read the wrong way.
  if [ -e "$leftover" ]; then
    fail "an atomic write left $(basename "$leftover") behind"
  fi
done
"$PM3" kill >/dev/null 2>&1 || true

echo "OK: state dir 700, token 600 and unlogged, dump 600, update kills the old token"
