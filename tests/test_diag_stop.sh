#!/bin/bash
# Tests for diag-stop.sh. Runs the REAL script from a project copy under
# $TEST_DIR; collectors are fake scripts; sudo/systemctl are PATH stubs.
source "$(dirname "$0")/test_runner.sh"
# ── Hermetic environment helpers (shared by the diag-start/stop/report suites) ──
# Everything lives under $TEST_DIR (created per test by run_tests/mock_setup):
# HOME, XDG_*, the project copy, and PATH stubs for sudo/systemctl/notify-send.
# Nothing here ever reaches the real sudo, systemctl, /etc or the user's config.
REPO_DIR="$(cd "$(dirname "$0")/.." && pwd)"

hermetic_setup() {
    export HOME="$TEST_DIR/home" XDG_CONFIG_HOME="$TEST_DIR/cfg" XDG_RUNTIME_DIR="$TEST_DIR/run"
    mkdir -p "$HOME" "$XDG_CONFIG_HOME" "$XDG_RUNTIME_DIR" "$TEST_DIR/bin"
    unset DBUS_SESSION_BUS_ADDRESS
    PROJ="${1:-$TEST_DIR/proj}"
    mkdir -p "$PROJ/lib" "$PROJ/bin"
    cp "$REPO_DIR"/diag-*.sh "$REPO_DIR/diag.conf" "$REPO_DIR/freeze-diag.service" \
       "$REPO_DIR/sudoers-freeze-diag" "$PROJ/"
    cp "$REPO_DIR/lib/lib_common.sh" "$PROJ/lib/"
    cp "$REPO_DIR"/bin/* "$PROJ/bin/" 2>/dev/null || true
    export FD_LIB="$PROJ/lib" CALLS="$TEST_DIR/calls.log" NOTIFY_LOG="$TEST_DIR/notify.log"
    export FD_SUPERVISE_INTERVAL=1 FD_RESTART_DELAY=0 FD_STOP_GRACE=2 FD_NOTIFY_WAIT=0 FD_INSTALL_VERIFY_WAIT=0
    : > "$CALLS"
    cat > "$TEST_DIR/bin/sudo" <<'STUB'
#!/bin/sh
echo "sudo $*" >> "$CALLS"
case "$*" in
    "-n -v"|"-v") exit "${STUB_SUDO_V_RC:-0}" ;;
    "-k") exit 0 ;;
    "cmp "*) exit 1 ;;
    "-n /usr/bin/journalctl --list-boots --no-pager") [ -f "${STUB_BOOTS:-}" ] && cat "$STUB_BOOTS"; exit "${STUB_BOOTS_RC:-0}" ;;
    "-n /usr/bin/journalctl -b -1 -o short-precise --no-pager") [ -f "${STUB_JOURNAL:-}" ] && cat "$STUB_JOURNAL"; exit 0 ;;
esac
if [ "$1" = install ] && [ "$#" = 9 ]; then
    case "$9" in *.freeze-diag.new) cp "$8" "$TEST_DIR/staged_sudoers" ;; esac
fi
exit "${STUB_SUDO_RC:-0}"
STUB
    cat > "$TEST_DIR/bin/systemctl" <<'STUB'
#!/bin/sh
echo "systemctl $*" >> "$CALLS"
case "$*" in
    *is-enabled*) exit "${STUB_ENABLED_RC:-1}" ;;
    *is-active*) exit "${STUB_ACTIVE_RC:-0}" ;;
    *daemon-reload*) exit "${STUB_RELOAD_RC:-0}" ;;
esac
exit 0
STUB
    cat > "$TEST_DIR/bin/notify-send" <<'STUB'
#!/bin/sh
printf '%s\n' "$@" >> "$NOTIFY_LOG"
exit "${STUB_NOTIFY_RC:-0}"
STUB
    chmod +x "$TEST_DIR/bin/sudo" "$TEST_DIR/bin/systemctl" "$TEST_DIR/bin/notify-send"
    export PATH="$TEST_DIR/bin:$PATH"
    export TEST_DIR
}

# wait_for '<shell condition>' [tenths-of-seconds]
wait_for() {
    local i n="${2:-60}"
    for ((i = 0; i < n; i++)); do
        eval "$1" 2>/dev/null && return 0
        sleep 0.1
    done
    return 1
}

pid_alive() { [ -r "/proc/$1/stat" ] && [ "$(sed 's/.*) //' "/proc/$1/stat" | cut -c1)" != Z ]; }

# Fake collector: writes a pidfile like the real ones and removes it on EXIT.
# make_collector <name> <body>
make_collector() {
    cat > "$FD_LIB/collector_$1.sh" <<EOF
#!/bin/bash
echo \$\$ > "$FD_PID_DIR/freeze-diag-$1.pid"
trap 'rm -f "$FD_PID_DIR/freeze-diag-$1.pid"' EXIT
$2
EOF
}
BODY_LOOP='trap "exit 0" TERM; while :; do sleep 0.2; done'

cleanup_procs() {
    [ -z "${DEBUG_TESTS:-}" ] || { cat "$TEST_DIR/start.out" "$FD_LOGS/diag_events.log"; } >&2 2>/dev/null || true
    local f
    for f in "$TEST_DIR"/child_*; do [ -f "$f" ] && kill -9 "$(cat "$f")" 2>/dev/null || true; done
    pkill -9 -f "$TEST_DIR/" 2>/dev/null || true
    return 0
}

# Run the real supervisor in the background; sets SUP_PID.
start_supervisor() {
    bash "$PROJ/diag-start.sh" > "$TEST_DIR/start.out" 2>&1 &
    SUP_PID=$!
}

# Run a test body in a subshell. The runner calls tests in an `||` context (errexit is
# off there), and asserts record failures in a variable the subshell cannot export, so
# the subshell ends by turning a recorded assertion failure into its exit status.
run_body() {
    ( set -e; trap cleanup_procs EXIT; "$@"; [ "${_ASSERT_FAILED:-0}" -eq 0 ] )
}

write_marker() { # id status [boot]
    mkdir -p "$FD_LOGS/sessions"
    cat > "$FD_LOGS/sessions/$1.session" <<MEOF
{
  "boot_id": "${3:-bootX}",
  "session_id": "$1",
  "started_at": "2024-01-01T00:00:00+00:00",
  "status": "$2",
  "pid": 99999999
}
MEOF
}

# Launch a fake collector the way the supervisor does (own session).
spawn_collector() { # name
    setsid bash "$FD_LIB/collector_$1.sh" > /dev/null 2>&1 < /dev/null &
    disown
    wait_for "[ -f '$FD_PID_DIR/freeze-diag-$1.pid' ]"
}

run_stop() { bash "$PROJ/diag-stop.sh" > "$TEST_DIR/stop.out" 2>&1; }

body_kills_tree() {
    hermetic_setup
    make_collector dmesg "sleep 300 & echo \$! > \"$TEST_DIR/child_dmesg\"
trap 'exit 0' TERM; wait"
    spawn_collector dmesg
    wait_for "[ -f '$TEST_DIR/child_dmesg' ]"
    local pid child; pid=$(cat "$FD_PID_DIR/freeze-diag-dmesg.pid"); child=$(cat "$TEST_DIR/child_dmesg")
    run_stop
    ! pid_alive "$pid"
    ! pid_alive "$child"       # stands in for sudo dmesg -w / journalctl -f
    [ ! -f "$FD_PID_DIR/freeze-diag-dmesg.pid" ]
}
test_stop_kills_collector_and_its_children() {
    test_start "stop terminates collectors together with their child processes"
    run_body body_kills_tree
    test_end
}

body_legacy_pidfile() {
    hermetic_setup
    export FD_LEGACY_PID_DIRS="$TEST_DIR/legacy"
    mkdir -p "$FD_LEGACY_PID_DIRS"
    make_collector heartbeat "$BODY_LOOP"
    spawn_collector heartbeat
    local pid; pid=$(cat "$FD_PID_DIR/freeze-diag-heartbeat.pid")
    # As left by an older release: the pidfile lives in the legacy directory
    mv "$FD_PID_DIR/freeze-diag-heartbeat.pid" "$FD_LEGACY_PID_DIRS/"
    # A legacy pidfile naming an unrelated live process is left alone
    sleep 300 & local other=$!
    echo "$other" > "$FD_LEGACY_PID_DIRS/freeze-diag-fast.pid"
    run_stop
    ! pid_alive "$pid"
    pid_alive "$other"
    [ ! -f "$FD_LEGACY_PID_DIRS/freeze-diag-heartbeat.pid" ]
    [ -f "$FD_LEGACY_PID_DIRS/freeze-diag-fast.pid" ]
    kill "$other" 2>/dev/null || true
}
test_stop_handles_legacy_pidfiles() {
    test_start "stop also stops collectors named by legacy pidfiles (own, validated ones only)"
    run_body body_legacy_pidfile
    test_end
}

body_sigkill_fallback() {
    hermetic_setup
    # Old failure mode: TERM handler deletes the pidfile but keeps running
    make_collector heartbeat "trap 'rm -f \"$FD_PID_DIR/freeze-diag-heartbeat.pid\"' TERM
while :; do sleep 0.2; done"
    spawn_collector heartbeat
    local pid; pid=$(cat "$FD_PID_DIR/freeze-diag-heartbeat.pid")
    run_stop
    ! pid_alive "$pid"
}
test_stop_force_kills_collector_that_ignores_term() {
    test_start "stop SIGKILLs a collector that survives TERM (pid list saved up front)"
    run_body body_sigkill_fallback
    test_end
}

body_unrelated_pid() {
    hermetic_setup
    sleep 300 & local other=$!
    echo "$other" > "$FD_PID_DIR/freeze-diag-fast.pid"       # stale file, recycled pid
    echo "garbage" > "$FD_PID_DIR/freeze-diag-gpu.pid"
    : > "$FD_PID_DIR/freeze-diag-cpu.pid"
    run_stop
    pid_alive "$other"
    kill "$other"
    [ ! -f "$FD_PID_DIR/freeze-diag-fast.pid" ]
    [ ! -f "$FD_PID_DIR/freeze-diag-gpu.pid" ]
    [ ! -f "$FD_PID_DIR/freeze-diag-cpu.pid" ]
}
test_stop_never_kills_unrelated_or_invalid_pids() {
    test_start "stop leaves unrelated pids alone and tolerates garbage pidfiles"
    run_body body_unrelated_pid
    test_end
}

body_empty_dir() {
    hermetic_setup
    run_stop
    assert_contains "$(cat "$FD_LOGS/diag_events.log")" "diag-stop: done"
}
test_stop_with_nothing_running() {
    test_start "stop completes cleanly when nothing is running"
    run_body body_empty_dir
    test_end
}

body_marker_stopped() {
    hermetic_setup
    local cur sid=bootX_123456; cur=bootX
    write_marker "$sid" running
    echo "$sid" > "$FD_PID_DIR/freeze-diag-session.id"
    run_stop
    local c; c=$(cat "$FD_LOGS/sessions/$sid.session")
    assert_contains "$c" '"status": "stopped"'
    assert_contains "$c" '"boot_id": "bootX"'
    assert_contains "$c" "\"session_id\": \"$sid\""
    assert_contains "$c" '"started_at": "2024-01-01T00:00:00+00:00"'
    assert_contains "$c" '"stopped_at": "'
    [ ! -f "$FD_PID_DIR/freeze-diag-session.id" ]
    [ ! -e "$FD_LOGS/sessions/$sid.session.tmp.$$" ]
}
test_stop_marks_session_stopped_preserving_fields() {
    test_start "stop rewrites the marker as stopped and keeps its fields"
    run_body body_marker_stopped
    test_end
}

body_crashed_not_downgraded() {
    hermetic_setup
    write_marker "bootX_1" crashed
    echo "bootX_1" > "$FD_PID_DIR/freeze-diag-session.id"
    run_stop
    assert_contains "$(cat "$FD_LOGS/sessions/bootX_1.session")" '"status": "crashed"'
}
test_stop_does_not_overwrite_crash_record() {
    test_start "stop never turns a crashed marker into stopped"
    run_body body_crashed_not_downgraded
    test_end
}

body_no_symlink_fallback() {
    hermetic_setup
    # No session.id: the boot symlink points at an older (crashed) session.
    write_marker "bootX_1" crashed
    ln -sf "bootX_1.session" "$FD_LOGS/sessions/bootX.session"
    run_stop
    assert_contains "$(cat "$FD_LOGS/sessions/bootX_1.session")" '"status": "crashed"'
}
test_stop_without_session_id_touches_no_marker() {
    test_start "stop without session.id does not fall back to the boot symlink"
    run_body body_no_symlink_fallback
    test_end
}

body_end_to_end() {
    hermetic_setup
    make_collector heartbeat "$BODY_LOOP"
    make_collector fast "trap '' TERM; while :; do sleep 0.2; done"
    start_supervisor
    wait_for "[ -f '$FD_PID_DIR/freeze-diag-fast.pid' ] && [ -f '$FD_PID_DIR/freeze-diag-heartbeat.pid' ]"
    local f h; f=$(cat "$FD_PID_DIR/freeze-diag-fast.pid"); h=$(cat "$FD_PID_DIR/freeze-diag-heartbeat.pid")
    run_stop
    wait_for "! kill -0 $SUP_PID"
    ! pid_alive "$SUP_PID"
    ! pid_alive "$f"
    ! pid_alive "$h"
    assert_not_contains "$(cat "$FD_LOGS/diag_events.log")" "restarted"
    assert_contains "$(cat "$FD_LOGS"/sessions/*_*.session)" '"status": "stopped"'
    ls "$FD_PID_DIR"/freeze-diag-*.pid > /dev/null 2>&1 && return 1
    return 0
}
test_stop_end_to_end_with_real_supervisor() {
    test_start "stop shuts down a real supervisor and collectors without restarts"
    run_body body_end_to_end
    test_end
}

run_tests "$0" "${1:-}"
