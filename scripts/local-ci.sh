#!/bin/sh
# Managed by standards-global: improve the source, then sync. Do not edit this copy.
# Runs the checks in scripts/local-ci.checks, one at a time, within this machine's limits.
#
# Usage: scripts/local-ci.sh [--list] [name ...]
# Limits can be set by the caller: CI_JOBS, CI_MEM_MB, CI_WAIT_SECONDS.
# Exit: 0 all green, 1 a check failed, 2 nothing could be checked.
set -u

root=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd) || exit 2
cd "$root" || exit 2
checks="scripts/local-ci.checks"
[ -f "$checks" ] || { echo "local-ci: $checks is missing" >&2; exit 2; }

if [ "${1:-}" = "--list" ]; then
  grep -Ev '^[[:space:]]*(#|$)' "$checks"
  exit 0
fi

# Git exports these inside hooks; a check that runs git elsewhere must not inherit them.
unset GIT_DIR GIT_INDEX_FILE GIT_WORK_TREE GIT_PREFIX 2>/dev/null || true

cpus=$(getconf _NPROCESSORS_ONLN 2>/dev/null || echo 2)
if [ -r /proc/meminfo ]; then
  free_mb=$(awk '/^MemAvailable:/ {print int($2/1024)}' /proc/meminfo)
elif command -v vm_stat >/dev/null 2>&1; then
  free_mb=$(vm_stat | awk '/page size of/ {p=$8} /Pages (free|inactive|speculative)/ {gsub("\\.","",$NF); n+=$NF} END {print int(n*p/1048576)}')
else
  free_mb=4096
fi
[ "${free_mb:-0}" -gt 0 ] || free_mb=4096

# Half the processors, one job per 2 GB of available memory, never fewer than one.
if [ -z "${CI_JOBS:-}" ]; then
  CI_JOBS=$((cpus / 2))
  by_mem=$((free_mb / 2048))
  [ "$by_mem" -lt "$CI_JOBS" ] && CI_JOBS=$by_mem
  [ "$CI_JOBS" -lt 1 ] && CI_JOBS=1
fi
if [ -z "${CI_MEM_MB:-}" ]; then
  CI_MEM_MB=$((free_mb * 6 / 10))
  [ "$CI_MEM_MB" -lt 1024 ] && CI_MEM_MB=1024
fi
export CI_JOBS CI_MEM_MB
export CARGO_BUILD_JOBS="${CARGO_BUILD_JOBS:-$CI_JOBS}"
export GOMAXPROCS="${GOMAXPROCS:-$CI_JOBS}"
export CMAKE_BUILD_PARALLEL_LEVEL="${CMAKE_BUILD_PARALLEL_LEVEL:-$CI_JOBS}"
export PYTEST_XDIST_AUTO_NUM_WORKERS="${PYTEST_XDIST_AUTO_NUM_WORKERS:-$CI_JOBS}"
export VITEST_MAX_WORKERS="${VITEST_MAX_WORKERS:-$CI_JOBS}"
export OMP_NUM_THREADS="${OMP_NUM_THREADS:-$CI_JOBS}"

# Stop the running check, and only that, when this script is stopped.
own_tmp=""
child=""
unit=""
finish() {
  [ -z "$unit" ] || systemctl --user stop "$unit.scope" >/dev/null 2>&1
  [ -z "$child" ] || kill "$child" 2>/dev/null
  [ -z "$own_tmp" ] || rm -rf "$own_tmp"
}
trap finish EXIT
trap 'exit 130' INT
trap 'exit 143' TERM HUP

# A memory-backed /tmp takes space from the checks themselves, so temporary files go to disk instead.
if [ -z "${TMPDIR:-}" ] && [ "$(stat -f -c %T /tmp 2>/dev/null)" = tmpfs ] && [ -n "${HOME:-}" ]; then
  if mkdir -p "$HOME/.cache/local-ci" && TMPDIR=$(mktemp -d "$HOME/.cache/local-ci/XXXXXX"); then
    export TMPDIR
    own_tmp=$TMPDIR
  else
    unset TMPDIR
  fi
fi

# One check run per machine. Nested calls already hold the lock.
if [ -z "${LOCAL_CI_LOCKED:-}" ] && command -v flock >/dev/null 2>&1; then
  lock="${XDG_RUNTIME_DIR:-/tmp}/local-ci-$(id -u).lock"
  exec 9>"$lock"
  if ! flock -n 9; then
    echo "local-ci: another check is running; waiting up to ${CI_WAIT_SECONDS:-1800}s"
    flock -w "${CI_WAIT_SECONDS:-1800}" 9 || { echo "local-ci: gave up waiting" >&2; exit 2; }
  fi
  export LOCAL_CI_LOCKED=1
fi

# Lowered priority everywhere; hard memory and processor ceilings where systemd user scopes work.
# A nested run stays inside the ceiling of the run that started it.
scope=""
if [ -n "${LOCAL_CI_SCOPED:-}" ]; then
  :
elif command -v systemd-run >/dev/null 2>&1 &&
   systemd-run --user --scope --quiet -p MemoryMax=64M true >/dev/null 2>&1; then
  scope="systemd-run --user --scope --quiet --collect -p MemoryMax=${CI_MEM_MB}M -p MemorySwapMax=512M -p CPUQuota=$((CI_JOBS * 100))%"
  export LOCAL_CI_SCOPED=1
fi
polite="nice -n 10"
command -v ionice >/dev/null 2>&1 && ionice -c 3 true 2>/dev/null && polite="$polite ionice -c 3"
# A shell starts background commands with interrupts ignored; tests of signal handling need the default.
env --default-signal=INT,QUIT true 2>/dev/null && polite="env --default-signal=INT,QUIT $polite"

echo "local-ci: jobs=$CI_JOBS memory=${CI_MEM_MB}MB ceiling=$([ -n "${LOCAL_CI_SCOPED:-}" ] && echo enforced || echo advisory)"

# Every line must name a real command, and every requested name must exist.
trimmed=$(sed 's/^[[:space:]]*//; s/[[:space:]]*$//' "$checks" | grep -Ev '^(#|$)')
bad=$(printf '%s\n' "$trimmed" | grep -Ev '^[A-Za-z0-9_.-]+:[[:space:]]*[^[:space:]]')
[ -z "$bad" ] || { echo "local-ci: not in the form name: command: $bad" >&2; exit 2; }
for n in "$@"; do
  printf '%s\n' "$trimmed" | cut -d: -f1 | grep -Fqx -- "$n" || { echo "local-ci: no check named $n" >&2; exit 2; }
done

ran=0
failed=""
while IFS= read -r line || [ -n "$line" ]; do
  [ -n "$line" ] || continue
  name=${line%%:*}
  cmd=${line#*:}
  if [ "$#" -gt 0 ]; then
    wanted=0
    for n in "$@"; do [ "$n" = "$name" ] && wanted=1; done
    [ "$wanted" = 1 ] || continue
  fi
  ran=$((ran + 1))
  echo "==> $name:$cmd"
  # shellcheck disable=SC2086 # both are deliberate word lists
  [ -z "$scope" ] || unit="local-ci-$$-$ran"
  $scope ${unit:+--unit="$unit"} $polite sh -c "$cmd" </dev/null 9>&- &
  child=$!
  wait "$child"
  code=$?
  child=""
  unit=""
  if [ "$code" -eq 0 ]; then
    echo "ok  $name"
  else
    echo "FAIL $name (exit $code)"
    failed="$failed $name"
  fi
done <<CHECKS
$trimmed
CHECKS

[ "$ran" -gt 0 ] || { echo "local-ci: no matching checks ran" >&2; exit 2; }
[ -z "$failed" ] || { echo "local-ci: failed:$failed" >&2; exit 1; }
echo "local-ci: all $ran check(s) green"
