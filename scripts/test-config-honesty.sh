#!/usr/bin/env bash
#
# End-to-end check on two config keys that used to lie, and on what a broken policy file costs.
#
# 1. `compression_level` was accepted, stored, printed by `pm3 logrotate`, and read by nothing:
#    the encoder in `moonbitlang/async/gzip` is a pure-MoonBit deflate with fixed parameters.
#    `pm2-logrotate` has no such option either — measured, it compresses with
#    `zlib.Z_BEST_COMPRESSION` always. An option that cannot change anything is a defect in the
#    interface, so `pm3 set` now refuses it and the display no longer offers it back.
#
# 2. A policy file that does not parse fell back to the defaults **in silence**: measured, a
#    `config.toml` with `retain = "many"` and `max_size = 8K` left the daemon rotating with
#    `retain = 30`, logged nothing, and `pm3 config` printed the defaults under that file's own
#    name. Worse, the next `pm3 set logrotate:…` rewrote the file from those defaults, so the
#    settings the user wrote were gone with nothing said.
#
# What each half checks, and why both:
#
#    the value is refused            an option that cannot act must not be stored
#    the rest of the file still loads dropping an unknown key would reset every other setting
#    the ignore is reported          the daemon log, `pm3 logrotate`, `pm3 config`, `doctor`
#    `set` refuses to overwrite      a rewrite from the defaults is data loss, not a repair
#    a fixed file works again        the refusal has to be undoable by the documented step
#
# Usage: scripts/test-config-honesty.sh [path-to-pm3]

set -uo pipefail

cd "$(dirname "$0")/.." || exit 1

PM3=${1:-_build/native/release/build/cmd/pm3/pm3.exe}

work=$(mktemp -d)
export PM3_HOME="$work/home"
cleanup() {
  local d
  for d in $(daemon_pids); do
    kill -9 "$d" 2>/dev/null || true
  done
  pkill -9 -f "${work:?}/a.sh" 2>/dev/null || true
  rm -rf "${work:?}"
}
trap cleanup EXIT

# shellcheck source=scripts/lib.sh
. "$(dirname "$0")/lib.sh"

fail() {
  echo "FAIL: $*" >&2
  echo "--- pm3.log tail ---" >&2
  tail -8 "$PM3_HOME/pm3.log" 2>/dev/null >&2 || true
  exit 1
}

require_pm3
# Absolute, because one check below runs the binary from another directory (the config
# discovery reads the working directory). A relative `$PM3` there resolved to nothing and the
# check passed its exit-code half for the wrong reason: "no such file", not "no config file".
PM3=$(realpath "$PM3") || fail "cannot resolve $PM3"
export PM3
mkdir -p "$PM3_HOME"
printf '#!/bin/sh\nexec sleep 300\n' >"$work/a.sh"
chmod 0755 "$work/a.sh"

# 1. `compression_level` is refused, and a file carrying it still loads everything else.
"$PM3" start "$work/a.sh" --name a >/dev/null 2>&1 || fail "could not start a"
wait_until 10000 status_is a online || fail "a did not come online"

out=$("$PM3" set logrotate:compression_level 5 2>&1)
rc=$?
[ "$rc" -ne 0 ] || fail "compression_level was accepted: nothing reads it"
echo "$out" | grep -q 'not supported' ||
  fail "the refusal does not say the option is unsupported: $(echo "$out" | head -1)"
"$PM3" logrotate 2>/dev/null | grep -q 'compression_level' &&
  fail "pm3 logrotate still offers compression_level, which does nothing"
echo "  compression_level: refused with a reason, and not displayed"

"$PM3" kill >/dev/null 2>&1 || fail "kill failed"
sleep 1
printf '[logrotate]\nretain = 7\ncompression_level = 5\n' >"$PM3_HOME/config.toml"
"$PM3" start "$work/a.sh" --name a >/dev/null 2>&1 || fail "could not start a with the file"
sleep 2
retain=$("$PM3" logrotate 2>/dev/null | grep -E '^retain' | tr -s ' ' | cut -d' ' -f3)
[ "$retain" = "7" ] ||
  fail "a file carrying compression_level lost its other settings: retain is $retain, not 7"
grep -q 'compression_level = 5' "$PM3_HOME/pm3.log" ||
  fail "the ignored compression_level was not named on the daemon log"
echo "  a file carrying it: the rest still loads (retain 7), and the ignored value is named"

# 2. A file that does not parse: reported, not silently replaced.
"$PM3" kill >/dev/null 2>&1 || fail "kill failed"
sleep 1
printf '[logrotate]\nretain = "many"\nmax_size = 8K\n' >"$PM3_HOME/config.toml"
before=$(cat "$PM3_HOME/config.toml")
"$PM3" start "$work/a.sh" --name a >/dev/null 2>&1 || fail "could not start a with a broken file"
sleep 2
grep -q 'ignoring .*config.toml' "$PM3_HOME/pm3.log" ||
  fail "the daemon accepted a broken policy file without a word"
"$PM3" logrotate 2>&1 >/dev/null | grep -q 'does not parse' ||
  fail "pm3 logrotate did not warn that the file did not parse"
"$PM3" config 2>&1 >/dev/null | grep -q 'does not parse' ||
  fail "pm3 config printed the defaults under the file's name without a warning"
"$PM3" doctor >/dev/null 2>&1 && fail "doctor exited 0 with a policy file that does not parse"
echo "  broken file: named on the daemon log, by logrotate, by config, and by doctor"

out=$("$PM3" set logrotate:retain 5 2>&1)
rc=$?
[ "$rc" -ne 0 ] || fail "set rewrote a file it could not parse: $(echo "$out" | head -1)"
echo "$out" | grep -q 'refusing to rewrite' ||
  fail "the refusal does not say what it is protecting: $(echo "$out" | head -1)"
[ "$(cat "$PM3_HOME/config.toml")" = "$before" ] ||
  fail "the broken file was rewritten anyway: the user's settings are gone"
echo "  pm3 set: refuses to overwrite it, and the file is byte for byte unchanged"

# 2b. `--json` means JSON. Measured, `pm3 config apps --json` with no config file printed a
# prose sentence on **stdout** and exited 0, so `pm3 config apps --json | jq` failed to parse
# something pm3 had called success — and a script could not tell "no config file" from "a config
# with no apps".
"$PM3" kill >/dev/null 2>&1 || true
sleep 0.5
rm -f "$PM3_HOME/config.toml"
out=$(cd "$work" && "$PM3" config apps --json 2>"$work/json.err")
rc=$?
[ "$rc" -ne 0 ] || fail "config apps --json with no config file exited 0"
[ -z "$out" ] || fail "config apps --json with no config file wrote to stdout: $out"
grep -q 'no config file' "$work/json.err" ||
  fail "config apps --json did not say why on stderr"
echo "$out" | grep -q 'no config file' && fail "config apps --json put the reason on stdout"
# And a real file still prints JSON a parser accepts.
printf '{"apps": [{"name": "x", "script": "/bin/true"}]}\n' >"$work/pm3.json"
"$PM3" config apps --json --config "$work/pm3.json" |
  python3 -c 'import json,sys; d=json.load(sys.stdin); assert d[0]["name"] == "x"' ||
  fail "config apps --json for a real config is not JSON"
echo "  config apps --json: no config is exit 1 with an empty stdout; a real one is JSON"

# 3. The documented fix works: repair the file and the same commands succeed.
printf '[logrotate]\nretain = 7\n' >"$PM3_HOME/config.toml"
"$PM3" kill >/dev/null 2>&1 || fail "kill failed"
sleep 1
"$PM3" start "$work/a.sh" --name a >/dev/null 2>&1 || fail "could not restart with the fixed file"
sleep 2
"$PM3" set logrotate:retain 5 >/dev/null 2>&1 || fail "set failed on a valid file"
grep -qE '^retain = 5' "$PM3_HOME/config.toml" || fail "set did not write retain = 5"
"$PM3" doctor >/dev/null 2>&1 || fail "doctor still fails after the file was fixed"
echo "  fixed file: set works, doctor clean"

"$PM3" kill >/dev/null 2>&1 || true
sleep 1
echo "OK: an option that cannot act is refused, and a policy file that does not parse is reported and never overwritten"
