#!/usr/bin/env bash
#
# Run every end-to-end script against one build.
#
# The scripts each take a binary path, so running them through this keeps them
# individually usable (`scripts/test-doctor-orphan.sh` while working on the
# doctor) while CI and a release check get one command and one build.
#
# Not `set -e`: a failing script must not hide the ones after it. Each one gets
# its own temp state directory, so they cannot see each other's daemons, but a
# failure is still reported with its output and the rest keep running — "which
# of the five broke" is the question, not "did the first one break".
#
# Usage: scripts/e2e.sh [path-to-pm3] [--build]
#
#   --build   run `moon build --release` first, even if the binary exists

set -uo pipefail

cd "$(dirname "$0")/.." || exit 1

PM3=""
build=0
for arg in "$@"; do
  case "$arg" in
    --build) build=1 ;;
    -h | --help)
      sed -n '3,16p' "$0" | sed 's/^# \{0,1\}//'
      exit 0
      ;;
    -*)
      echo "unknown option: $arg" >&2
      exit 2
      ;;
    *) PM3=$arg ;;
  esac
done

PM3=${PM3:-_build/native/release/build/cmd/pm3/pm3.exe}

if [ "$build" -eq 1 ] || [ ! -x "$PM3" ]; then
  echo "building $PM3"
  # A stale tree is the usual cause of "the test passes locally": the release
  # binary is what CI runs, so it is rebuilt here rather than assumed.
  moon build --target native --release || {
    echo "FAIL: moon build --target native --release" >&2
    exit 1
  }
  PM3=_build/native/release/build/cmd/pm3/pm3.exe
fi

if [ ! -x "$PM3" ]; then
  echo "not executable: $PM3" >&2
  exit 1
fi

# Read from the directory rather than listed here: a suite added next to the
# others has to run without anyone remembering to edit this file, which is how
# a suite ends up green in a PR and never run in CI.
suites=()
for path in scripts/test-*.sh; do
  name=$(basename "$path" .sh)
  suites+=("$name")
done

if [ "${#suites[@]}" -eq 0 ]; then
  echo "no suites found in scripts/test-*.sh" >&2
  exit 1
fi

passed=()
failed=()
started=$(date +%s)

for suite in "${suites[@]}"; do
  printf '%-28s ' "$suite"
  log=$(mktemp)
  suite_started=$(date +%s%3N)
  if "./scripts/$suite.sh" "$PM3" >"$log" 2>&1; then
    printf 'ok   %6d ms\n' $(($(date +%s%3N) - suite_started))
    passed+=("$suite")
    rm -f "$log"
  else
    printf 'FAIL %6d ms\n' $(($(date +%s%3N) - suite_started))
    failed+=("$suite")
    # Printed here, not thrown away: the log is the only thing that says which
    # assertion failed, and a runner that discards it on failure leaves the next
    # person re-running the suite by hand to find out what it already knew.
    sed 's/^/    /' "$log" >&2
    rm -f "$log"
  fi
done

elapsed=$(($(date +%s) - started))

# A daemon left behind by a failing suite would keep serving requests and make
# the next run lie about which build it is testing.
leftovers=$(
  for pid in $(pgrep -f 'God Daemon \(' || true); do
    kill -9 "$pid" 2>/dev/null
  done
  sleep 1
  pgrep -f -c 'God Daemon \(' || true
)

if [ "${#failed[@]}" -eq 0 ] && [ "${leftovers:-0}" -eq 0 ]; then
  echo "OK: ${#passed[@]} suites in ${elapsed}s"
  exit 0
fi

if [ "${#failed[@]}" -gt 0 ]; then
  echo "FAIL: ${failed[*]} (${#passed[@]} of ${#suites[@]} passed, ${elapsed}s)" >&2
fi
if [ "${leftovers:-0}" -ne 0 ]; then
  echo "FAIL: $leftovers daemon(s) left running after the suites" >&2
fi
exit 1
