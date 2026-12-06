#!/bin/bash
# Tests for diag-start.sh: supervisor, crash detection, runtime dir.
# Runs the REAL script from a project copy under $TEST_DIR with fake collectors;
# sudo/systemctl are PATH stubs. Run: bash tests/test_diag_start.sh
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

# Run a test body in a subshell with errexit so any failed assertion fails the test.
run_body() {
    ( set -e; trap cleanup_procs EXIT; "$@" )
}

CUR_BOOT() { cat /proc/sys/kernel/random/boot_id; }

write_marker() { # id status boot pid
    mkdir -p "$FD_LOGS/sessions"
    cat > "$FD_LOGS/sessions/$1.session" <<MEOF
{
  "boot_id": "$3",
  "session_id": "$1",
  "started_at": "2024-01-01T00:00:00+00:00",
  "status": "$2",
  "pid": $4
}
MEOF
}

write_report_stub() {
    cat > "$PROJ/diag-report.sh" <<'REOF'
#!/bin/bash
echo "$*" >> "$TEST_DIR/reports.log"
REOF
}

# ── supervisor ────────────────────────────────────────────────

body_restart_on_clean_exit() {
    hermetic_setup
    make_collector heartbeat 'trap "exit 0" TERM
while :; do if [ -f "'"$TEST_DIR"'/die" ]; then rm -f "'"$TEST_DIR"'/die"; exit 0; fi; sleep 0.2; done'
    start_supervisor
    wait_for '[ -f "$FD_PID_DIR/freeze-diag-heartbeat.pid" ]'
    local first; first=$(cat "$FD_PID_DIR/freeze-diag-heartbeat.pid")
    touch "$TEST_DIR/die"
    # The collector's EXIT trap deletes its pidfile; it must be restarted anyway.
    wait_for 'grep -q "restarted heartbeat" "$FD_LOGS/diag_events.log"' 100
    wait_for '[ -f "$FD_PID_DIR/freeze-diag-heartbeat.pid" ]'
    local second; second=$(cat "$FD_PID_DIR/freeze-diag-heartbeat.pid")
    assert_ne "$first" "$second" "new pid after restart"
    pid_alive "$second"
    assert_contains "$(cat "$FD_LOGS/diag_events.log")" "heartbeat died (pid=$first), restart #1"
}
test_supervisor_restarts_collector_that_exits_cleanly() {
    test_start "supervisor restarts a collector that exited cleanly"
    run_body body_restart_on_clean_exit
    test_end
}

body_restart_limit() {
    hermetic_setup
    export FD_MAX_RESTARTS=2
    make_collector heartbeat 'exit 1'
    start_supervisor
    wait_for 'grep -q "exceeded restart limit" "$FD_LOGS/diag_events.log"' 100
    sleep 2.5      # would log again each cycle if it kept retrying
    assert_eq 1 "$(grep -c "exceeded restart limit" "$FD_LOGS/diag_events.log")" "limit message logged exactly once"
    assert_eq 2 "$(grep -c "restarted heartbeat" "$FD_LOGS/diag_events.log")" "restarted exactly MAX times"
}
test_supervisor_restart_limit_is_logged_once() {
    test_start "supervisor gives up after the restart limit and logs it once"
    run_body body_restart_limit
    test_end
}

body_sigterm() {
    hermetic_setup
    make_collector heartbeat "sleep 300 & echo \$! > \"$TEST_DIR/child_heartbeat\"
trap 'exit 0' TERM; wait"
    make_collector fast "$BODY_LOOP"
    start_supervisor
    wait_for '[ -f "$FD_PID_DIR/freeze-diag-fast.pid" ] && [ -f "$TEST_DIR/child_heartbeat" ]'
    local fastpid childpid
    fastpid=$(cat "$FD_PID_DIR/freeze-diag-fast.pid"); childpid=$(cat "$TEST_DIR/child_heartbeat")
    kill -TERM "$SUP_PID"
    local rc=0; wait "$SUP_PID" || rc=$?
    assert_eq 143 "$rc" "exit status reflects TERM"
    ! pid_alive "$fastpid"
    ! pid_alive "$childpid"          # grandchild (stands in for sudo dmesg -w)
    [ ! -f "$FD_PID_DIR/freeze-diag-main.pid" ]
    assert_contains "$(cat "$FD_LOGS"/sessions/*_*.session)" '"status": "stopped"'
}
test_supervisor_sigterm_kills_whole_collector_tree() {
    test_start "SIGTERM stops collectors, their children, and marks the session stopped"
    run_body body_sigterm
    test_end
}

body_own_group() {
    hermetic_setup
    make_collector heartbeat "$BODY_LOOP"
    start_supervisor
    wait_for '[ -f "$FD_PID_DIR/freeze-diag-heartbeat.pid" ]'
    local p g; p=$(cat "$FD_PID_DIR/freeze-diag-heartbeat.pid")
    g=$(sed 's/.*) //' "/proc/$p/stat" | cut -d' ' -f3)
    assert_eq "$p" "$g" "collector leads its own process group"
    kill -TERM "$SUP_PID"; wait "$SUP_PID" || true
}
test_collectors_run_in_own_process_group() {
    test_start "collectors are launched in their own process group"
    run_body body_own_group
    test_end
}

body_marker_context() {
    hermetic_setup
    make_collector heartbeat "$BODY_LOOP"
    start_supervisor
    wait_for 'ls "$FD_LOGS"/sessions/*_*.session >/dev/null 2>&1 && ls "$FD_LOGS"/context_*.log >/dev/null 2>&1'
    local sf; sf=$(ls "$FD_LOGS"/sessions/*_*.session | head -1)
    assert_contains "$(cat "$sf")" '"status": "running"'
    assert_contains "$(cat "$sf")" "\"pid\": $SUP_PID"
    assert_contains "$(cat "$FD_LOGS"/context_*.log)" "=== END CONTEXT ==="
    assert_eq "$SUP_PID" "$(cat "$FD_PID_DIR/freeze-diag-main.pid")"
    assert_eq "$(basename "$sf" .session)" "$(cat "$FD_PID_DIR/freeze-diag-session.id")"
    kill -TERM "$SUP_PID"; wait "$SUP_PID" || true
}
test_session_marker_context_and_session_id() {
    test_start "session marker, context snapshot and session.id are written"
    run_body body_marker_context
    test_end
}

# ── crash detection ───────────────────────────────────────────

body_crash_detection() {
    hermetic_setup
    write_report_stub
    make_collector heartbeat "$BODY_LOOP"
    sleep 300 & local unrelated=$!       # live pid that is NOT a diag-start process
    local cur; cur=$(CUR_BOOT)
    write_marker "otherboot_111" running "otherboot-not-this-boot" "$unrelated"
    write_marker "sameboot_dead_222" running "$cur" 99999999
    write_marker "sameboot_unrelated_333" running "$cur" "$unrelated"
    write_marker "stopped_444" stopped "$cur" 99999999
    write_marker "crashed_555" crashed "$cur" 99999999
    start_supervisor
    wait_for '[ "$(wc -l < "$TEST_DIR/reports.log" 2>/dev/null || echo 0)" -ge 3 ]'
    sleep 0.5
    local r; r=$(cat "$TEST_DIR/reports.log")
    assert_contains "$r" "--session otherboot_111" "pid reuse across boots is a crash"
    assert_contains "$r" "--session sameboot_dead_222"
    assert_contains "$r" "--session sameboot_unrelated_333" "live but unrelated pid is a crash"
    assert_not_contains "$r" "stopped_444"
    assert_not_contains "$r" "crashed_555"
    # Marked before the (slow) report ran, so a quick restart cannot re-report
    assert_contains "$(cat "$FD_LOGS/sessions/otherboot_111.session")" '"status": "crashed"'
    assert_contains "$(cat "$FD_LOGS/sessions/stopped_444.session")" '"status": "stopped"'
    kill -TERM "$SUP_PID"; wait "$SUP_PID" || true
    kill "$unrelated" 2>/dev/null || true
}
test_crash_detection_checks_boot_and_process_identity() {
    test_start "crash detection verifies boot id and that the pid is diag-start"
    run_body body_crash_detection
    test_end
}

body_live_supervisor_not_crashed() {
    hermetic_setup
    write_report_stub
    local cur; cur=$(CUR_BOOT)
    ( exec -a "bash /x/diag-start.sh" sleep 300 ) & local fake=$!
    wait_for 'tr "\0" " " < /proc/'"$fake"'/cmdline | grep -q diag-start'
    write_marker "alive_666" running "$cur" "$fake"
    start_supervisor
    wait_for '[ -f "$FD_PID_DIR/freeze-diag-main.pid" ]'
    sleep 1
    [ ! -f "$TEST_DIR/reports.log" ]
    assert_contains "$(cat "$FD_LOGS/sessions/alive_666.session")" '"status": "running"'
    kill -TERM "$SUP_PID"; wait "$SUP_PID" || true
    kill "$fake" 2>/dev/null || true
}
test_live_diag_start_session_is_not_reported() {
    test_start "a same-boot session whose diag-start is alive is left alone"
    run_body body_live_supervisor_not_crashed
    test_end
}

# ── runtime directory ─────────────────────────────────────────

body_pid_dir_created_private() {
    hermetic_setup
    export FD_PID_DIR="$TEST_DIR/new-run-dir"
    make_collector heartbeat "$BODY_LOOP"
    start_supervisor
    wait_for '[ -f "$FD_PID_DIR/freeze-diag-main.pid" ]'
    assert_eq 700 "$(stat -c %a "$FD_PID_DIR")"
    kill -TERM "$SUP_PID"; wait "$SUP_PID" || true
}
test_runtime_dir_created_with_mode_0700() {
    test_start "a missing FD_PID_DIR is created with mode 0700"
    run_body body_pid_dir_created_private
    test_end
}

body_refuse_foreign_dir() {
    hermetic_setup
    local rc=0 out
    out=$(FD_PID_DIR=/usr bash "$PROJ/diag-start.sh" 2>&1) || rc=$?
    assert_eq 1 "$rc"
    assert_contains "$out" "owned by another user"
}
test_refuses_runtime_dir_owned_by_someone_else() {
    test_start "refuses a runtime dir owned by another user"
    run_body body_refuse_foreign_dir
    test_end
}

body_help() {
    hermetic_setup
    local out; out=$(bash "$PROJ/diag-start.sh" --help)
    assert_contains "$out" "--uninstall --purge"
}
test_help_text() {
    test_start "--help prints usage without starting anything"
    run_body body_help
    test_end
}

run_tests "$0" "${1:-}"
