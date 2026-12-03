#!/usr/bin/env bash
#
# End-to-end check on what a downgrade does to `dump.json`.
#
# A dump written by a newer pm3 carries fields this build does not know. Loading
# it and saving it back keeps only the known ones — the same bookkeeping
# `with_app_defaults` does in the other direction, except that a missing field is
# filled in and an unknown one is dropped. The drop is the one nobody can undo:
# a user who upgrades, rolls back, and runs any command that saves has lost the
# newer build's settings, and before this the load said nothing at all.
#
# So this test pins both halves: the load names the fields it will drop, and the
# save really drops them. The second assertion is a test of a documented
# limitation rather than of desired behaviour — it is here so the day the drop is
# fixed (by preserving unknown fields), this test fails and the documentation
# changes with it, instead of the limitation quietly outliving its own note.
#
# Usage: scripts/test-dump-forward-compat.sh [path-to-pm3]

set -euo pipefail

cd "$(dirname "$0")/.."

PM3=${1:-_build/native/release/build/cmd/pm3/pm3.exe}

work=$(mktemp -d)
export PM3_HOME="$work/home"
app="$work/app-$$.sh"
trap 'pkill -f "God Daemon ($PM3_HOME)" 2>/dev/null || true; rm -rf "$work"' EXIT

# shellcheck source=scripts/lib.sh
. "$(dirname "$0")/lib.sh"

require_pm3
write_sleep_app "$app"

fail() {
  echo "FAIL: $*" >&2
  echo "daemons: $(daemon_count)  state: $(status_of s1)" >&2
  ls -la "$PM3_HOME" >&2 || true
  exit 1
}

echo "forward compatibility in $PM3_HOME"

"$PM3" start "$app" --name s1 --env DB_PASSWORD=secret >/dev/null 2>&1 ||
  fail "could not start s1"
wait_for_status s1 online || fail "s1 did not come online"
"$PM3" kill >/dev/null 2>&1 || true
wait_for_no_daemon || fail "pm3 kill left a daemon behind"

# Rewrite the dump the way a newer pm3 would have: an app record carrying fields
# this build has never heard of.
python3 - "$PM3_HOME/dump.json" <<'PY' || fail "could not add unknown fields to the dump"
import json, sys

path = sys.argv[1]
apps = json.load(open(path))
apps[0]["future_field"] = {"keep": "me"}
apps[0]["future_flag"] = True
json.dump(apps, open(path, "w"))
PY
grep -q future_field "$PM3_HOME/dump.json" || fail "the unknown field did not go in"

mark=$(wc -l <"$PM3_HOME/pm3.log" 2>/dev/null || echo 0)

# Loading is where the information still exists: after the next save the fields
# are gone and nothing can name them any more.
"$PM3" list >/dev/null 2>&1 || fail "list failed after loading a newer dump"
sleep 1
if ! tail -n +"$((mark + 1))" "$PM3_HOME/pm3.log" | grep -q "future_field"; then
  echo "--- pm3.log tail ---" >&2
  tail -20 "$PM3_HOME/pm3.log" >&2 || true
  fail "loading a newer dump said nothing about the fields it will drop"
fi

# A load is not a save: the fields must survive until something actually saves.
grep -q future_field "$PM3_HOME/dump.json" || fail "a load dropped the fields without saving"

"$PM3" save >/dev/null 2>&1 || fail "save failed"
if grep -q future_field "$PM3_HOME/dump.json"; then
  fail "the dump still has future_field; if unknown fields are now preserved, update this test and the README"
fi

# The app itself is unharmed by the downgrade: known fields round-trip.
"$PM3" resurrect >/dev/null 2>&1 || fail "could not resurrect after the downgrade"
wait_for_status s1 online || fail "s1 is not online after a resurrect from a newer dump"
grep -q "DB_PASSWORD" "$PM3_HOME/dump.json" || fail "resurrect lost the app env"

"$PM3" kill >/dev/null 2>&1 || true
wait_for_no_daemon || fail "pm3 kill left a daemon behind"

echo "OK: a newer dump is reported on load, dropped on save, and the app still runs"
