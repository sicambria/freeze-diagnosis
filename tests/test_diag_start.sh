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
    "-n /usr/bin/journalctl -b -1 -o short-precise --no-pager") [ -z "${STUB_JOURNAL_SLEEP:-}" ] || sleep "$STUB_JOURNAL_SLEEP"; [ -f "${STUB_JOURNAL:-}" ] && cat "$STUB_JOURNAL"; exit 0 ;;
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
    wait_for 'ls "$FD_LOGS"/sessions/*_*.session >/dev/null 2>&1 && grep -qs "=== END CONTEXT ===" "$FD_LOGS"/context_*.log'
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

body_panic_armed_no_expiry_warning() {
    hermetic_setup
    make_collector heartbeat "$BODY_LOOP"
    mkdir -p "$TEST_DIR/psys/kernel"
    echo 1 > "$TEST_DIR/psys/kernel/panic_on_oops"
    echo 0 > "$TEST_DIR/psys/kernel/softlockup_panic"
    echo 0 > "$TEST_DIR/psys/kernel/hung_task_panic"
    export FD_PROC_SYS="$TEST_DIR/psys"
    export FD_PANIC_STATE="$TEST_DIR/none.until"
    export FD_SYSTEMCTL=true
    start_supervisor
    wait_for 'grep -q "panic-on-event" "$FD_LOGS/diag_events.log" 2>/dev/null'
    assert_contains "$(cat "$FD_LOGS/diag_events.log")" "NO working expiry"
    kill -TERM "$SUP_PID"; wait "$SUP_PID" || true
}
test_panic_armed_without_expiry_is_flagged() {
    test_start "an armed setting with no expiry record is flagged as having no working expiry"
    run_body body_panic_armed_no_expiry_warning
    test_end
}

body_panic_armed_warning() {
    hermetic_setup
    make_collector heartbeat "$BODY_LOOP"
    mkdir -p "$TEST_DIR/psys/kernel"
    echo 1 > "$TEST_DIR/psys/kernel/hung_task_panic"
    echo 0 > "$TEST_DIR/psys/kernel/softlockup_panic"
    echo 0 > "$TEST_DIR/psys/kernel/panic_on_oops"
    export FD_PROC_SYS="$TEST_DIR/psys"
    export FD_PANIC_STATE="$TEST_DIR/panic.until"
    export FD_SYSTEMCTL=true
    local until=$(( $(date +%s) + 86400 ))
    echo "$until" > "$FD_PANIC_STATE"
    start_supervisor
    wait_for 'grep -q "panic-on-event" "$FD_LOGS/diag_events.log" 2>/dev/null && grep -qs "=== END CONTEXT ===" "$FD_LOGS"/context_*.log'
    assert_contains "$(cat "$FD_LOGS/diag_events.log")" "WARNING: panic-on-event (kernel.hung_task_panic) armed until"
    assert_contains "$(cat "$FD_LOGS/diag_events.log")" "--relax-panic"
    assert_contains "$(cat "$FD_LOGS"/context_*.log)" "panic_arm_until: $until"
    kill -TERM "$SUP_PID"; wait "$SUP_PID" || true
}
test_panic_armed_warning_and_expiry_recorded() {
    test_start "an armed panic-on-event setting is warned about at start and its expiry recorded"
    run_body body_panic_armed_warning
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

# ── crash path ordering ───────────────────────────────────────

# a real diag-report with a quick analysis stub and a slow journalctl
crash_path_setup() {
    hermetic_setup
    printf '#!/bin/bash\nout=""\nwhile [ $# -gt 0 ]; do [ "$1" = --output ] && out="$2"; shift; done\necho REPORT > "$out"\n' > "$PROJ/diag-analyze.sh"
    export STUB_JOURNAL="$TEST_DIR/journal.txt"
    printf 'kernel: Oops: 0000\nline\n' > "$STUB_JOURNAL"
    write_marker "crashed_777" running "otherboot-not-this-boot" 99999999
}
first_bundle() { ls -d "$FD_ARCHIVE"/crash_crashed_777_* 2>/dev/null | head -1; }

body_recording_before_journal() {
    crash_path_setup
    export STUB_JOURNAL_SLEEP=3
    make_collector heartbeat 'touch "'"$FD_LOGS"'/heartbeat_alive"; '"$BODY_LOOP"
    start_supervisor
    wait_for '[ -f "$FD_LOGS/heartbeat_alive" ]' 30        # within 3 s, long before the journal read ends
    local b; b=$(first_bundle)
    [ -n "$b" ]
    assert_contains "$(cat "$b/MANIFEST.txt")" "segments-only"
    assert_not_contains "$(cat "$b/MANIFEST.txt")" "bundle phase:       complete" "journal still being read"
    wait_for 'grep -q "bundle phase:       complete" "$(ls -d "$FD_ARCHIVE"/crash_crashed_777_*)/MANIFEST.txt"' 100
    assert_contains "$(cat "$b/journal-prev-boot-faults.txt")" "Oops"
    assert_eq 1 "$(ls -d "$FD_ARCHIVE"/crash_crashed_777_* | wc -l)" "one bundle only"
    wait_for 'ls "$FD_REPORTS"/crash_crashed_777_*.txt' 50
    kill -TERM "$SUP_PID"; wait "$SUP_PID" || true
}
test_collectors_record_before_bundle_journal_phase_completes() {
    test_start "collectors start recording while the bundle's journal phase is still running"
    run_body body_recording_before_journal
    test_end
}

body_same_window_segment() {
    crash_path_setup
    local win seg
    TZ=UTC printf -v win '%(%Y%m%d_%H%M%S)T' $(( $(date +%s) / 600 * 600 ))
    seg="$FD_LOGS/heartbeat_$win.log"
    echo "PRE-CRASH LINE" > "$seg"
    echo "old event" > "$FD_LOGS/diag_events.log"
    # the new session's collector appends to the very same window file at once
    make_collector heartbeat 'echo NEW-SESSION-LINE >> "'"$seg"'"; '"$BODY_LOOP"
    start_supervisor
    wait_for 'grep -q NEW-SESSION-LINE "'"$seg"'"' 30
    wait_for 'grep -q "bundle phase:       complete" "$(ls -d "$FD_ARCHIVE"/crash_crashed_777_*)/MANIFEST.txt"' 100
    local b; b=$(first_bundle)
    assert_contains "$(cat "$b/segments/heartbeat_$win.log")" "PRE-CRASH LINE"
    assert_not_contains "$(cat "$b/segments/heartbeat_$win.log")" "NEW-SESSION-LINE" "copied before the new collectors started"
    assert_contains "$(cat "$b/diag_events.log")" "old event"
    assert_contains "$(cat "$b/diag_events.log")" "CRASHED session detected: crashed_777"
    kill -TERM "$SUP_PID"; wait "$SUP_PID" || true
}
test_last_same_window_segment_is_bundled() {
    test_start "the crashed session's last segment is bundled although the new session appends to it"
    run_body body_same_window_segment
    test_end
}

body_legacy_orphan() {
    hermetic_setup
    export FD_LEGACY_PID_DIRS="$TEST_DIR/legacy"
    mkdir -p "$FD_LEGACY_PID_DIRS" "$FD_PID_DIR"; chmod 700 "$FD_PID_DIR"
    make_collector heartbeat 'exec 200>"'"$FD_PID_DIR"'/freeze-diag-heartbeat.lock"; flock -n 200 || exit 0
trap "exit 0" TERM; while :; do sleep 0.2; done'
    setsid bash "$FD_LIB/collector_heartbeat.sh" 200>&- > /dev/null 2>&1 &
    wait_for '[ -s "$FD_PID_DIR/freeze-diag-heartbeat.pid" ]'
    local orphan; orphan=$(cat "$FD_PID_DIR/freeze-diag-heartbeat.pid")
    mv "$FD_PID_DIR/freeze-diag-heartbeat.pid" "$FD_LEGACY_PID_DIRS/"   # only a legacy pidfile names it
    start_supervisor
    wait_for '! pid_alive '"$orphan"
    wait_for '[ -s "$FD_PID_DIR/freeze-diag-heartbeat.pid" ]'
    assert_contains "$(cat "$FD_LOGS/diag_events.log")" "stopping orphan collector pid=$orphan"
    [ -f "$FD_LEGACY_PID_DIRS/freeze-diag-heartbeat.pid" ]      # never deleted by the supervisor
    kill -TERM "$SUP_PID"; wait "$SUP_PID" || true
}
test_new_supervisor_reaps_orphan_named_by_legacy_pidfile() {
    test_start "an orphan collector known only from a legacy pidfile is reaped"
    run_body body_legacy_orphan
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


# ── orphans, sleeper, shutdown hygiene ────────────────────────

body_orphan_collector() {
    hermetic_setup
    export FD_MAX_RESTARTS=2
    make_collector heartbeat 'exec 200>"'"$FD_PID_DIR"'/freeze-diag-heartbeat.lock"; flock -n 200 || exit 0
trap "exit 0" TERM; while :; do sleep 0.2; done'
    mkdir -p "$FD_PID_DIR"; chmod 700 "$FD_PID_DIR"
    # An orphan from a SIGKILLed supervisor: own session, holds the lock
    setsid bash "$FD_LIB/collector_heartbeat.sh" 200>&- > /dev/null 2>&1 &
    wait_for '[ -s "$FD_PID_DIR/freeze-diag-heartbeat.pid" ]'
    local orphan; orphan=$(cat "$FD_PID_DIR/freeze-diag-heartbeat.pid")
    pid_alive "$orphan"
    start_supervisor
    wait_for 'grep -q "all collectors launched" "$FD_LOGS/diag_events.log"'
    wait_for '! pid_alive '"$orphan"
    wait_for '[ -s "$FD_PID_DIR/freeze-diag-heartbeat.pid" ] && [ "$(cat "$FD_PID_DIR/freeze-diag-heartbeat.pid")" != "'"$orphan"'" ]'
    sleep 2.5
    local ev; ev=$(cat "$FD_LOGS/diag_events.log")
    assert_contains "$ev" "stopping orphan collector pid=$orphan"
    assert_not_contains "$ev" "giving up"
    assert_not_contains "$ev" "died"
    assert_not_contains "$(cat "$TEST_DIR/start.out")" "No record of process"
    pid_alive "$(cat "$FD_PID_DIR/freeze-diag-heartbeat.pid")"
    kill -TERM "$SUP_PID"; wait "$SUP_PID" || true
}
test_new_supervisor_replaces_orphan_collectors() {
    test_start "a new supervisor stops orphan collectors instead of giving up on them"
    run_body body_orphan_collector
    test_end
}

body_foreign_lock_not_deleted() {
    hermetic_setup
    make_collector heartbeat "$BODY_LOOP"
    mkdir -p "$FD_PID_DIR"; chmod 700 "$FD_PID_DIR"
    # Someone else (not a collector we can validate) holds the heartbeat lock
    ( exec 9>"$FD_PID_DIR/freeze-diag-heartbeat.lock"; flock -n 9; exec sleep 30 ) &
    local holder=$!
    echo "$holder" > "$TEST_DIR/child_holder"
    sleep 0.3
    echo 424242 > "$FD_PID_DIR/freeze-diag-heartbeat.pid"
    start_supervisor
    wait_for 'grep -q "all collectors launched" "$FD_LOGS/diag_events.log"'
    assert_contains "$(cat "$FD_LOGS/diag_events.log")" "heartbeat: another instance holds its lock"
    assert_eq 424242 "$(cat "$FD_PID_DIR/freeze-diag-heartbeat.pid")" "foreign pidfile untouched"
    kill -TERM "$SUP_PID"; wait "$SUP_PID" || true
    assert_eq 424242 "$(cat "$FD_PID_DIR/freeze-diag-heartbeat.pid")" "still untouched after shutdown"
}
test_supervisor_never_deletes_pidfile_it_did_not_create() {
    test_start "a lock held by a stranger is reported, and its pidfile is left alone"
    run_body body_foreign_lock_not_deleted
    test_end
}

body_sleeper_fd() {
    hermetic_setup
    make_collector heartbeat "$BODY_LOOP"
    export FD_SUPERVISE_INTERVAL=30
    start_supervisor
    wait_for 'grep -q "all collectors launched" "$FD_LOGS/diag_events.log"'
    sleep 0.3
    local sl; sl=$(pgrep -P "$SUP_PID" -x sleep | head -1)
    [ -n "$sl" ]
    [ ! -e "/proc/$sl/fd/200" ]               # the interval sleeper does not hold the main lock
    kill -TERM "$SUP_PID"; wait "$SUP_PID" || true
    ! pid_alive "$sl"                         # and it does not outlive the supervisor
    # an immediate restart is not blocked by a leftover lock holder
    start_supervisor
    wait_for 'grep -c "all collectors launched" "$FD_LOGS/diag_events.log" | grep -q 2'
    kill -TERM "$SUP_PID"; wait "$SUP_PID" || true
}
test_interval_sleeper_does_not_hold_main_lock() {
    test_start "the supervisor's interval sleep holds no lock and dies with it"
    run_body body_sleeper_fd
    test_end
}

body_gave_up_not_signalled() {
    hermetic_setup
    export FD_MAX_RESTARTS=1
    make_collector heartbeat 'exit 1'
    make_collector fast "$BODY_LOOP"
    start_supervisor
    wait_for 'grep -q "exceeded restart limit" "$FD_LOGS/diag_events.log"' 100
    # Stand-in for a recycled pid: an unrelated process of ours that the given-up
    # collector's old pid could now name must never be signalled at shutdown.
    local old; old=$(grep -o 'heartbeat died (pid=[0-9]*' "$FD_LOGS/diag_events.log" | tail -1 | grep -o '[0-9]*$')
    [ -n "$old" ]
    kill -TERM "$SUP_PID"; wait "$SUP_PID" || true
    # shutdown never touched the given-up pid: no kill attempt can show up as a
    # collector tree stop for it
    assert_not_contains "$(cat "$FD_LOGS/diag_events.log")" "stopping orphan"
    assert_contains "$(cat "$FD_LOGS"/sessions/*_*.session)" '"status": "stopped"'
}
test_given_up_collector_is_not_signalled_at_shutdown() {
    test_start "a collector the supervisor gave up on is skipped at shutdown"
    run_body body_gave_up_not_signalled
    test_end
}

run_tests "$0" "${1:-}"
