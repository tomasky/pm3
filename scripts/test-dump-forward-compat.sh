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
# The fields are now kept: a save writes this build's fields back into the record
# it loaded, which is what makes a newer build's settings survive a rollback. The
# load still names them, because the user should know what this build is carrying
# without understanding.
#
# The test holds both ends: a field this build does not know survives a save, a
# known field still takes the *current* value (the merge must not freeze `env` at
# what was loaded), and an app deleted after the load does not leave its record
# behind for a later app that reuses the `pm_id`.
#
# Usage: scripts/test-dump-forward-compat.sh [path-to-pm3]

set -euo pipefail

cd "$(dirname "$0")/.."

PM3=${1:-_build/native/release/build/cmd/pm3/pm3.exe}

work=$(mktemp -d)
export PM3_HOME="$work/home"
app="$work/app-$$.sh"
trap 'cleanup_work "$work"' EXIT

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
sleep 1
grep -q future_field "$PM3_HOME/dump.json" ||
  fail "the save dropped future_field: a rollback must not lose a newer build's settings"

# A known field has to take the current value, not the loaded one: preserving the
# record is not the same as never writing to it. `env` is the field most likely to
# be edited between load and save.
"$PM3" restart s1 >/dev/null 2>&1 || true
"$PM3" set logrotate:retain 7 >/dev/null 2>&1 || true
"$PM3" save >/dev/null 2>&1 || fail "second save failed"
sleep 1
grep -q future_field "$PM3_HOME/dump.json" || fail "the second save dropped future_field"
# The restart counter moved, so the known fields are being written, not kept.
python3 - "$PM3_HOME/dump.json" <<'PY' || fail "the merge kept stale known fields"
import json, sys
apps = json.load(open(sys.argv[1]))
assert apps[0]["restarts"] >= 1, apps[0]["restarts"]
assert apps[0]["future_field"] == {"keep": "me"}, apps[0]["future_field"]
PY

# The app itself is unharmed by the downgrade, and `env` — the field the dump
# exists to remember, since that is where the password is — round-tripped with the
# rest. Checked before the delete below, which is the point the app stops existing.
grep -q "DB_PASSWORD" "$PM3_HOME/dump.json" || fail "the env did not round-trip"

# A deleted app must not leave its record behind: `next_id` restarts at 0 for an
# empty dump, so a new app can land on the same `pm_id` — and a stale record there
# would give it a stranger's unknown fields.
"$PM3" delete s1 >/dev/null 2>&1 || true
"$PM3" save >/dev/null 2>&1 || fail "third save failed"
sleep 1
grep -q future_field "$PM3_HOME/dump.json" &&
  fail "a deleted app's unknown fields came back for a later app with the same pm_id"

# And a dump that is not a process list at all is something the diagnostic says out loud.
# Measured, doctor reported `ok  writable, 9 B` for a file containing `not json`, while the
# daemon's own log said `does not hold a pm3 process list; ignoring it` and `resurrect` would
# have restored nothing.
"$PM3" save >/dev/null 2>&1 || fail "could not save a dump to corrupt"
cp "$PM3_HOME/dump.json" "$work/dump.good"
printf 'not json' >"$PM3_HOME/dump.json"
# `rc=0` first: this script runs under `set -e`, so a bare `out=$(doctor)` that exits 1 would end
# the suite at that line and the check would never run.
rc=0
out=$("$PM3" doctor 2>&1) || rc=$?
[ "$rc" -eq 1 ] || fail "doctor exited $rc for a dump that is not a process list"
echo "$out" | grep -q "does not hold a pm3 process list" ||
  fail "doctor did not name the corrupt dump: $(echo "$out" | grep dump.json | head -1)"
echo "  a corrupt dump.json: doctor exits 1 and names it"
cp "$work/dump.good" "$PM3_HOME/dump.json"
"$PM3" doctor >/dev/null 2>&1 || fail "doctor still reports a problem after the dump was restored"
echo "  and after it is restored: doctor is clean again"

"$PM3" kill >/dev/null 2>&1 || true
wait_for_no_daemon || fail "pm3 kill left a daemon behind"

echo "OK: unknown fields survive the save, known fields still update, a delete clears the record," \
  "and a dump that is not a process list is reported"
