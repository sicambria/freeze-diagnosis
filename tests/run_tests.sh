#!/bin/bash
# run_tests.sh — master test runner for freeze-diag
# Usage: tests/run_tests.sh [--filter <pattern>] [--unit | --integration | --all]
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_DIR="$(dirname "$SCRIPT_DIR")"

FILTER=""
MODE="unit"

while [ $# -gt 0 ]; do
    case "$1" in
        --filter) FILTER="$2"; shift 2 ;;
        --unit) MODE="unit"; shift ;;
        --integration) MODE="integration"; shift ;;
        --all) MODE="all"; shift ;;
        --help|-h)
            echo "Usage: $0 [--filter <pattern>] [--unit | --integration | --all]"
            exit 0
            ;;
        *) echo "Unknown option: $1"; exit 1 ;;
    esac
done

cd "$PROJECT_DIR"

TMPFILES=()
trap 'rm -f "${TMPFILES[@]}" 2>/dev/null || true' EXIT

PASS_ALL=0
FAIL_ALL=0
SKIP_ALL=0

run_suite() {
    local label="$1" script="$2"
    echo ""
    echo "╔══════════════════════════════════════════════════╗"
    echo "║  $label"
    echo "╚══════════════════════════════════════════════════╝"

    # Run the suite with a timeout guard, capturing output to a temp file
    # (capturing into a variable can hang on open FDs).
    local tmpout rc=0
    tmpout=$(mktemp)
    TMPFILES+=("$tmpout")
    timeout 120 bash "$script" > "$tmpout" 2>&1 || rc=$?
    cat "$tmpout"

    # Parse the machine-readable line printed by run_tests (no ANSI codes)
    local result pass=0 fail=0 skip=0
    result=$(grep -E '^RESULT pass=[0-9]+ fail=[0-9]+ skip=[0-9]+' "$tmpout" | tail -1 || true)
    if [ -n "$result" ]; then
        [[ "$result" =~ pass=([0-9]+) ]] && pass="${BASH_REMATCH[1]}"
        [[ "$result" =~ fail=([0-9]+) ]] && fail="${BASH_REMATCH[1]}"
        [[ "$result" =~ skip=([0-9]+) ]] && skip="${BASH_REMATCH[1]}"
    else
        # Suite died before reporting: count it as a failure
        fail=1
    fi

    PASS_ALL=$((PASS_ALL + pass))
    FAIL_ALL=$((FAIL_ALL + fail))
    SKIP_ALL=$((SKIP_ALL + skip))

    rm -f "$tmpout" 2>/dev/null || true

    if [ "$rc" -ne 0 ]; then
        echo "  [FAIL] $script timed out or exited with code $rc" >&2
        # Non-zero exit with no failed test counted (crash, timeout): still a failure
        if [ -n "$result" ] && [ "$fail" -eq 0 ]; then
            FAIL_ALL=$((FAIL_ALL + 1))
        fi
    fi
}

# Discover suites by glob so none is forgotten. test_integration.sh runs only
# in integration/all mode; test_runner.sh is the harness, not a suite.
UNIT_TESTS=()
for f in "$SCRIPT_DIR"/test_*.sh; do
    name="$(basename "$f")"
    case "$name" in
        test_runner.sh|test_integration.sh) continue ;;
    esac
    UNIT_TESTS+=("$name")
done

INTEGRATION_TESTS=(
    "test_integration.sh"
)

if [ "$MODE" = "unit" ] || [ "$MODE" = "all" ]; then
    for tf in "${UNIT_TESTS[@]}"; do
        [ -n "$FILTER" ] && [[ "$tf" != *"$FILTER"* ]] && continue
        run_suite "Unit: $tf" "tests/$tf"
    done
fi

if [ "$MODE" = "integration" ] || [ "$MODE" = "all" ]; then
    for tf in "${INTEGRATION_TESTS[@]}"; do
        [ -n "$FILTER" ] && [[ "$tf" != *"$FILTER"* ]] && continue
        if [ -f "tests/$tf" ]; then
            run_suite "Integration: $tf" "tests/$tf"
        fi
    done
fi

echo ""
echo "╔══════════════════════════════════════════════════╗"
echo "║                     FINAL                        ║"
echo "╠══════════════════════════════════════════════════╣"
echo "║  Pass:  $PASS_ALL"
echo "║  Fail:  $FAIL_ALL"
echo "║  Skip:  $SKIP_ALL"
echo "║  Total: $((PASS_ALL + FAIL_ALL + SKIP_ALL))"
echo "╚══════════════════════════════════════════════════╝"
echo ""

[ "$FAIL_ALL" -eq 0 ] || exit 1
exit 0
