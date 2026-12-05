#!/usr/bin/env bash
#
# End-to-end check on the dump at scale: twenty apps, each with its own `env`, across
# a `kill` and a `resurrect`.
#
# `save` merges this build's fields into the raw record each app was loaded from, so it
# walks the whole table and mutates what it walks. A one-app test cannot see a merge
# that drops every other record, reuses one raw record for several apps, or loses an
# `env` it did not name — twenty can.
#
# The count is done in Python and not with `grep -c`: `dump.json` is one line, so
# `grep -c` counts *lines* containing the pattern, and the first version of this
# measurement read "env kept: 1 of 20" about twenty apps that were all fine. A number
# that cannot be wrong in the direction you are checking for is not a check.
#
# Usage: scripts/test-many-apps.sh [path-to-pm3]

set -uo pipefail

cd "$(dirname "$0")/.." || exit 1

PM3=${1:-_build/native/release/build/cmd/pm3/pm3.exe}

count=20
work=$(mktemp -d)
export PM3_HOME="$work/home"
# Kill the daemon by pid, from `ps`: `pkill -f "God Daemon ($PM3_HOME)"` does not
# work and never did — the parentheses are a regex group, so the pattern asks for
# "God Daemon " followed by the path with no bracket before it, and matches nothing.
# Measured, a suite that failed still had its daemon running afterwards and the next
# run read it as a leftover of its own and failed on that instead.
cleanup() {
  local d
  # shellcheck disable=SC2009  # `pgrep -f "God Daemon ($PM3_HOME)"` is the broken form
  for d in $(ps -eo pid=,args= | grep -F 'God Daemon (' | grep -F "$PM3_HOME" |
    grep -v grep | awk '{print $1}'); do
    kill -9 "$d" 2>/dev/null || true
  done
  pkill -9 -f "$work/a" 2>/dev/null || true
  rm -rf "$work"
}
trap cleanup EXIT

# shellcheck source=scripts/lib.sh
. "$(dirname "$0")/lib.sh"

require_pm3
mkdir -p "$PM3_HOME"

fail() {
  echo "FAIL: $*" >&2
  echo "--- pm3.log tail ---" >&2
  tail -8 "$PM3_HOME/pm3.log" >&2 || true
  exit 1
}

echo "$count apps in $PM3_HOME"

for i in $(seq 1 "$count"); do
  printf '#!/bin/sh\nexec sleep 300\n' >"$work/a$i.sh"
  chmod +x "$work/a$i.sh"
  "$PM3" start "$work/a$i.sh" --name "app$i" --env "ID=$i" >/dev/null 2>&1 ||
    fail "could not start app$i"
done
sleep 2
online=$("$PM3" list --json 2>/dev/null | python3 -c 'import json,sys; print(sum(1 for a in json.load(sys.stdin) if a["status"]=="online"))')
echo "  started online: ${online:-0}/$count"
[ "${online:-0}" -eq "$count" ] || fail "${online:-0} of $count apps came online"

# A `kill` and a `resurrect` is the path the dump exists for: every name and every env
# goes through `save` and comes back through `load`.
"$PM3" kill >/dev/null 2>&1 || true
wait_for_no_daemon || fail "pm3 kill left a daemon behind"
"$PM3" resurrect >/dev/null 2>&1 || fail "could not resurrect $count apps"
sleep 3

# The table is written to a file first: `python3 - <<PY` reads the script from stdin,
# so piping the JSON into it would feed the script itself and not the data.
"$PM3" list --json >"$work/table.json" 2>/dev/null || fail "pm3 list --json failed"
if ! python3 - "$work/table.json" "$count" <<'PY'
import json, sys
apps = json.load(open(sys.argv[1]))
count = int(sys.argv[2])
named = {a["name"]: a for a in apps if a["name"].startswith("app")}
assert len(apps) == count, f"{len(apps)} records, expected {count}"
assert len(named) == count, f"{len(named)} distinct names, expected {count}: a record was dropped or duplicated"
for i in range(1, count + 1):
    name = f"app{i}"
    app = named[name]
    assert app["status"] == "online", f"{name} is {app['status']}"
    assert app["env"].get("ID") == str(i), f"{name} has env {app['env']!r}: the dump paired it with another app's"
print(f"  resurrected: {len(apps)} records, {len(named)} names, all env intact")
PY
then
  fail "the resurrected table does not match the ${count} apps that were started"
fi

"$PM3" doctor >/dev/null 2>&1 || fail "doctor reports a problem with $count apps"

# And the dump on disk carries each app's own env, not one app's twenty times.
if ! python3 - "$PM3_HOME/dump.json" "$count" <<'PY'
import json, sys, time
# Path first, count second: the arguments to this block are the same order as the ones
# two blocks up, and the first version read them the other way round and died on
# `int("<a path>")` — a traceback that says nothing about the dump it was checking.
#
# Read once, not in a retry loop. The dump is written atomically (`write_file_atomic`,
# unique temp per writer), so a reader sees the whole old file or the whole new one —
# and a retry here would hide the day that stops being true. Measured before it was
# fixed: 36 709 of 548 000 reads got a 0-byte `dump.json` (6.7%), because `save` wrote
# in place with `O_TRUNC`; and 4 307 still did after only the temp-and-rename, because
# two savers in the same daemon shared one temp name. A silent retry is how both of
# those stay green.
path = sys.argv[1]
raw = open(path, "rb").read()
try:
    apps = json.loads(raw)
except json.JSONDecodeError as e:
    print(f"    dump.json: {len(raw)} bytes, {e}: {raw[:120]!r}")
    raise
count = int(sys.argv[2])
# `key=int`: the IDs are strings, and `sorted` on strings gives 1, 10, 11, 2 — which is
# not the order they were started in and is not a fact about the dump.
ids = sorted(
    (a.get("env", {}).get("ID") for a in apps if a["name"].startswith("app")),
    key=int,
)
assert ids == [str(i) for i in range(1, count + 1)], f"env IDs in the dump: {ids}"
print(f"  dump env: {ids[0]}..{ids[-1]}")
PY
then
  fail "dump.json does not hold one env per app"
fi

"$PM3" kill >/dev/null 2>&1 || true
wait_for_no_daemon || fail "pm3 kill left a daemon behind"

echo "OK: $count apps survive kill and resurrect with their own env, once each"
