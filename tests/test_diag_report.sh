#!/bin/bash
# Tests for diag-report.sh. Runs the REAL script from a project copy under
# $TEST_DIR; diag-analyze.sh is a stub; sudo (journalctl) and notify-send are
# PATH stubs that record their arguments.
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
    "-n /usr/bin/journalctl -k -b 0 -o short-iso --no-pager") [ -f "${STUB_KLOG:-}" ] && cat "$STUB_KLOG"; exit "${STUB_KLOG_RC:-0}" ;;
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
OLD_BOOT="$(printf "%s-%s-%s-%s-%s" aaaaaaaa bbbb cccc dddd eeeeeeeeeeee)"

write_marker() { # id boot [status]
    mkdir -p "$FD_LOGS/sessions"
    cat > "$FD_LOGS/sessions/$1.session" <<MEOF
{
  "boot_id": "$2",
  "session_id": "$1",
  "started_at": "2024-01-01T00:00:00+00:00",
  "status": "${3:-running}",
  "pid": 99999999
}
MEOF
}

# diag-analyze stub: records the marker status at the moment analysis starts
write_analyze_stub() {
    cat > "$PROJ/diag-analyze.sh" <<'AEOF'
#!/bin/bash
sf=$(ls "$FD_LOGS"/sessions/*.session | head -1)
grep -o '"status": *"[^"]*"' "$sf" > "$TEST_DIR/status_during_analysis"
out=""
while [ $# -gt 0 ]; do [ "$1" = --output ] && out="$2"; shift; done
printf 'REPORT\nHIGH  GPU hang\n  evidence line\n' > "$out"
AEOF
}

setup_report() {
    hermetic_setup
    write_analyze_stub
    write_marker "${1:-sess_1}" "${2:-$OLD_BOOT}"
    export STUB_JOURNAL="$TEST_DIR/journal.txt" STUB_BOOTS="$TEST_DIR/boots.txt"
    { for i in $(seq 1 1000); do echo "line $i"; done; echo "kernel: BUG: unable to handle"; echo "kernel: Oops: 0000"; } > "$STUB_JOURNAL"
    printf -- '-1 %s Mon 2024 — Mon 2024\n 0 %s Tue 2024 — Tue 2024\n' "${OLD_BOOT//-/}" "$(CUR_BOOT | tr -d -)" > "$STUB_BOOTS"
}
bundle_dir() { ls -d "$FD_ARCHIVE"/crash_* | head -1; }

body_bundle_contents() {
    setup_report sess_1
    # > 800 matching files: the old `sort | head` pipeline died of SIGPIPE here
    touch "$FD_LOGS/context_sess_1.log"
    local i ts; for i in $(seq 1 1200); do
        TZ=UTC printf -v ts '%(%Y%m%d_%H%M%S)T' $((1704067200 + i * 600)); : > "$FD_LOGS/fast_$ts.log"
    done
    bash "$PROJ/diag-report.sh" --session sess_1 > "$TEST_DIR/rep.out" 2>&1
    local b; b=$(bundle_dir)
    assert_eq 300 "$(ls "$b/segments" | wc -l)" "newest 300 segments kept"
    [ -f "$b/MANIFEST.txt" ] && [ -f "$b/context_sess_1.log" ] && [ -f "$b/boots.txt" ]
    assert_eq 800 "$(wc -l < "$b/journal-prev-boot-tail.txt")" "tail -n 800 done in the pipeline"
    assert_contains "$(cat "$b/journal-prev-boot-faults.txt")" "Oops"
    assert_contains "$(cat "$b/MANIFEST.txt")" "crashed boot_id:    $OLD_BOOT"
    assert_contains "$(cat "$FD_LOGS/diag_events.log")" "crash summary generated"
    [ -f "$b/sess_1.session" ]
}
test_bundle_survives_many_segments_and_has_all_parts() {
    test_start "crash bundle is complete even with >800 segment files"
    run_body body_bundle_contents
    test_end
}

body_reset_reason() {
    setup_report sess_1
    export STUB_KLOG="$TEST_DIR/klog.txt"
    printf '%s\n' "host kernel: Linux version x" \
        "host kernel: x86/amd: Previous system reset reason [0x00800800]: internal CPU shutdown event occurred" > "$STUB_KLOG"
    bash "$PROJ/diag-report.sh" --session sess_1 > /dev/null 2>&1
    assert_contains "$(cat "$(bundle_dir)/reset-reason.txt")" "internal CPU shutdown event"
}
test_bundle_saves_hardware_reset_reason() {
    test_start "crash bundle saves the reset reason the next boot reported"
    run_body body_reset_reason
    test_end
}

body_no_reset_reason_file_when_absent() {
    setup_report sess_1
    bash "$PROJ/diag-report.sh" --session sess_1 > /dev/null 2>&1
    [ ! -e "$(bundle_dir)/reset-reason.txt" ]
}
test_bundle_has_no_reset_reason_file_when_none_reported() {
    test_start "no reset-reason file when the kernel reported none"
    run_body body_no_reset_reason_file_when_absent
    test_end
}

body_mce_lines() {
    setup_report sess_1
    export STUB_KLOG="$TEST_DIR/klog.txt"
    printf '%s\n' "host kernel: EDAC MC: Ver: 3.0.0" "host kernel: MCE: In-kernel MCE decoding enabled." \
        "host kernel: RAS: Correctable Errors collector initialized." \
        "host kernel: mce: [Hardware Error]: CPU 3: Machine Check: 0 Bank 5: bea0000000000108" > "$STUB_KLOG"
    bash "$PROJ/diag-report.sh" --session sess_1 > /dev/null 2>&1
    local f; f="$(bundle_dir)/mce-next-boot.txt"
    assert_eq 1 "$(wc -l < "$f")" "only the real machine-check line kept" &&
    assert_contains "$(cat "$f")" "Bank 5"
}
test_bundle_saves_machine_check_lines() {
    test_start "crash bundle keeps machine-check lines, not routine boot lines"
    run_body body_mce_lines
    test_end
}

body_mce_empty_when_clean() {
    setup_report sess_1
    export STUB_KLOG="$TEST_DIR/klog.txt"
    printf '%s\n' "host kernel: EDAC MC: Ver: 3.0.0" "host kernel: MCE: In-kernel MCE decoding enabled." > "$STUB_KLOG"
    bash "$PROJ/diag-report.sh" --session sess_1 > /dev/null 2>&1
    [ -e "$(bundle_dir)/mce-next-boot.txt" ] && [ ! -s "$(bundle_dir)/mce-next-boot.txt" ]
}
test_bundle_mce_file_empty_means_checked_clean() {
    test_start "empty mce-next-boot.txt = checked, none found"
    run_body body_mce_empty_when_clean
    test_end
}

body_mce_absent_when_unreadable() {
    setup_report sess_1
    export STUB_KLOG_RC=1
    bash "$PROJ/diag-report.sh" --session sess_1 > /dev/null 2>&1
    assert_contains "$(cat "$FD_LOGS/diag_events.log")" "crash summary generated" &&
    [ ! -e "$(bundle_dir)/mce-next-boot.txt" ] && [ ! -e "$(bundle_dir)/reset-reason.txt" ]
}
test_bundle_mce_file_absent_when_journal_unreadable() {
    test_start "no mce file (not checked) when the kernel log read fails; report still completes"
    run_body body_mce_absent_when_unreadable
    test_end
}

body_pinned_sudo() {
    setup_report sess_1
    bash "$PROJ/diag-report.sh" --session sess_1 > /dev/null 2>&1
    local c; c=$(cat "$CALLS")
    assert_not_contains "$c" "sudo -n true" "no unpinned probe"
    assert_contains "$c" "sudo -n /usr/bin/journalctl --list-boots --no-pager"
    assert_contains "$c" "sudo -n /usr/bin/journalctl -b -1 -o short-precise --no-pager"
    # every sudo call is one of the pinned forms
    local line
    while IFS= read -r line; do
        case "$line" in
            "sudo -n /usr/bin/journalctl --list-boots --no-pager"|\
            "sudo -n /usr/bin/journalctl -b -1 -o short-precise --no-pager"|\
            "sudo -n /usr/bin/journalctl -k -b 0 -o short-iso --no-pager"|\
            "sudo -n /usr/local/bin/fd-pstore-dump "*) ;;
            *) echo "unexpected sudo call: $line" >&2; return 1 ;;
        esac
    done <<< "$c"
}
test_only_pinned_sudo_commands_are_used() {
    test_start "only the pinned sudoers commands are invoked"
    run_body body_pinned_sudo
    test_end
}

body_marked_before_analysis() {
    setup_report sess_1
    bash "$PROJ/diag-report.sh" --session sess_1 --mark-crashed > /dev/null 2>&1
    assert_contains "$(cat "$TEST_DIR/status_during_analysis")" '"status": "crashed"'
    assert_contains "$(cat "$FD_LOGS/sessions/sess_1.session")" '"status": "crashed"'
    assert_contains "$(cat "$FD_LOGS/sessions/sess_1.session")" "\"boot_id\": \"$OLD_BOOT\""
}
test_session_marked_crashed_before_analysis() {
    test_start "session is marked crashed before the slow analysis starts"
    run_body body_marked_before_analysis
    test_end
}

body_other_boot_offset() {
    setup_report sess_1
    printf -- '-2 %s Mon 2024 — Mon 2024\n-1 %s Tue 2024 — Tue 2024\n 0 %s x — y\n' \
        "${OLD_BOOT//-/}" "ffffffffffffffffffffffffffffffff" "$(CUR_BOOT | tr -d -)" > "$STUB_BOOTS"
    bash "$PROJ/diag-report.sh" --session sess_1 > /dev/null 2>&1
    local b; b=$(bundle_dir)
    [ ! -f "$b/journal-prev-boot-tail.txt" ]       # would be the wrong boot's journal
    assert_contains "$(cat "$b/MANIFEST.txt")" "journal offset -2"
}
test_journal_of_wrong_boot_is_not_captured() {
    test_start "a crash from boot -2 does not label boot -1's journal as evidence"
    run_body body_other_boot_offset
    test_end
}

body_same_boot() {
    setup_report sess_1 "$(CUR_BOOT)"
    bash "$PROJ/diag-report.sh" --session sess_1 > /dev/null 2>&1
    local b; b=$(bundle_dir)
    [ ! -f "$b/journal-prev-boot-tail.txt" ]
    assert_contains "$(cat "$b/MANIFEST.txt")" "current boot"
}
test_same_boot_crash_skips_previous_boot_journal() {
    test_start "a same-boot crash skips the previous-boot journal"
    run_body body_same_boot
    test_end
}

body_unknown_boot_fallback() {
    setup_report sess_1
    rm -f "$STUB_BOOTS"
    bash "$PROJ/diag-report.sh" --session sess_1 > /dev/null 2>&1
    local b; b=$(bundle_dir)
    [ -f "$b/journal-prev-boot-tail.txt" ]          # no listing at all: falls back to -b -1
}
test_unmatched_boot_falls_back_to_previous_boot() {
    test_start "without any boot listing, falls back to -b -1"
    run_body body_unknown_boot_fallback
    test_end
}

body_no_sudo_at_all() {
    setup_report sess_1
    export STUB_SUDO_RC=1 STUB_BOOTS=/nonexistent STUB_BOOTS_RC=1
    : > "$FD_LOGS/heartbeat_20990101_000000.log"
    bash "$PROJ/diag-report.sh" --session sess_1 > /dev/null 2>&1
    local b; b=$(bundle_dir)
    [ -f "$b/MANIFEST.txt" ] && [ -f "$b/segments/heartbeat_20990101_000000.log" ]
}
test_bundle_still_written_without_privileges() {
    test_start "bundle and manifest are still produced when sudo is unavailable"
    run_body body_no_sudo_at_all
    test_end
}

body_notify() {
    setup_report sess_1
    bash "$PROJ/diag-report.sh" --session sess_1 > /dev/null 2>&1
    local n; n=$(cat "$NOTIFY_LOG")
    assert_contains "$n" "System freeze detected"
    assert_contains "$n" "Top finding: HIGH  GPU hang"
    assert_not_contains "$n" '\n' "no literal backslash-n"
}
test_notification_has_real_newlines_and_top_finding() {
    test_start "notification body has real newlines and the top finding"
    run_body body_notify
    test_end
}

body_notify_fails() {
    setup_report sess_1
    export STUB_NOTIFY_RC=1
    bash "$PROJ/diag-report.sh" --session sess_1 > /dev/null 2>&1
    [ -n "$(ls "$FD_ARCHIVE")" ]
}
test_failing_notify_send_does_not_abort_report() {
    test_start "notify-send failing (no session bus) does not abort the bundle"
    run_body body_notify_fails
    test_end
}

body_analysis_failure() {
    setup_report sess_1
    printf '#!/bin/bash\nexit 1\n' > "$PROJ/diag-analyze.sh"
    bash "$PROJ/diag-report.sh" --session sess_1 > /dev/null 2>&1
    assert_contains "$(cat "$FD_REPORTS"/crash_*.txt)" "CRASH DETECTED"
    [ -n "$(ls "$FD_ARCHIVE")" ]
}
test_analysis_failure_yields_minimal_report() {
    test_start "analysis failure still produces a minimal report and bundle"
    run_body body_analysis_failure
    test_end
}

body_boot_mode() {
    setup_report sess_1
    local bootmarker="$OLD_BOOT"
    bash "$PROJ/diag-report.sh" --boot "$bootmarker" > /dev/null 2>&1
    [ -n "$(ls "$FD_ARCHIVE")" ]
}
test_boot_argument_accepted() {
    test_start "--boot <id> resolves the latest session of that boot"
    run_body body_boot_mode
    test_end
}

body_usage() {
    hermetic_setup
    local rc=0
    bash "$PROJ/diag-report.sh" > /dev/null 2>&1 || rc=$?
    assert_eq 1 "$rc"
    rc=0; bash "$PROJ/diag-report.sh" --bogus > /dev/null 2>&1 || rc=$?
    assert_eq 1 "$rc"
}
test_usage_errors() {
    test_start "missing or unknown arguments exit 1"
    run_body body_usage
    test_end
}


body_boot_not_listed() {
    setup_report sess_1
    printf -- '-1 %s Tue 2024 — Tue 2024\n 0 %s x — y\n' "ffffffffffffffffffffffffffffffff" "$(CUR_BOOT | tr -d -)" > "$STUB_BOOTS"
    bash "$PROJ/diag-report.sh" --session sess_1 > /dev/null 2>&1
    local b; b=$(bundle_dir)
    [ ! -f "$b/journal-prev-boot-tail.txt" ]        # -1 is another boot's journal
    [ ! -f "$b/journal-prev-boot-faults.txt" ]
    assert_contains "$(cat "$b/MANIFEST.txt")" "not found in the journal"
}
test_listed_journal_without_crashed_boot_saves_nothing() {
    test_start "a listing that lacks the crashed boot records a note, not -b -1"
    run_body body_boot_not_listed
    test_end
}

body_faults_capped() {
    setup_report sess_1
    { for i in $(seq 1 5000); do echo "kernel: BUG: fault $i"; done; } > "$STUB_JOURNAL"
    bash "$PROJ/diag-report.sh" --session sess_1 > /dev/null 2>&1
    assert_eq 2000 "$(wc -l < "$(bundle_dir)/journal-prev-boot-faults.txt")"
}
test_fault_lines_are_capped() {
    test_start "journal-prev-boot-faults.txt is capped at 2000 lines"
    run_body body_faults_capped
    test_end
}

body_post_reboot_excluded() {
    setup_report sess_1
    local s="$FD_LOGS/sessions/sess_1.session"
    sed -i 's/"started_at": "[^"]*"/"started_at": "2024-01-01T00:00:00+00:00"/' "$s"
    sed -i 's/"pid": 99999999/"status_x": "",\n  "detected_at": "2024-06-01T12:00:00+00:00"/' "$s"
    sed -i 's/"status": "running"/"status": "crashed"/' "$s"
    : > "$FD_LOGS/heartbeat_20240601_115000.log"
    : > "$FD_LOGS/heartbeat_20240601_123000.log"
    : > "$FD_LOGS/context_other_sess_20240601_115930.log"
    bash "$PROJ/diag-report.sh" --session sess_1 > /dev/null 2>&1
    local b; b=$(bundle_dir)
    [ -f "$b/segments/heartbeat_20240601_115000.log" ]
    [ ! -f "$b/segments/heartbeat_20240601_123000.log" ]
    [ ! -f "$b/segments/context_other_sess_20240601_115930.log" ]
}
test_bundle_excludes_post_reboot_segments() {
    test_start "bundle segments are bounded by the crash detection time"
    run_body body_post_reboot_excluded
    test_end
}

body_bundle_before_analysis() {
    setup_report sess_1
    cat > "$PROJ/diag-analyze.sh" <<'AEOF'
#!/bin/bash
ls -d "$FD_ARCHIVE"/crash_* > "$TEST_DIR/bundle_at_analysis" 2>&1
out=""
while [ $# -gt 0 ]; do [ "$1" = --output ] && out="$2"; shift; done
printf 'REPORT\nHIGH  GPU hang\n' > "$out"
AEOF
    bash "$PROJ/diag-report.sh" --session sess_1 > /dev/null 2>&1
    assert_contains "$(cat "$TEST_DIR/bundle_at_analysis")" "crash_sess_1_"
    local b; b=$(bundle_dir)
    [ -f "$b/MANIFEST.txt" ]
    ls "$b"/crash_sess_1_*.txt > /dev/null        # report attached afterwards
}
test_bundle_is_built_before_analysis() {
    test_start "the crash bundle exists before the analysis starts"
    run_body body_bundle_before_analysis
    test_end
}

body_bundle_only_then_skip() {
    setup_report sess_1
    bash "$PROJ/diag-report.sh" --session sess_1 --bundle-only > /dev/null 2>&1
    assert_eq 1 "$(ls -d "$FD_ARCHIVE"/crash_* | wc -l)"
    [ ! -e "$TEST_DIR/status_during_analysis" ]
    [ -z "$(ls "$FD_REPORTS" 2>/dev/null)" ]
    bash "$PROJ/diag-report.sh" --session sess_1 --skip-bundle > /dev/null 2>&1
    assert_eq 1 "$(ls -d "$FD_ARCHIVE"/crash_* | wc -l)" "skip-bundle reuses the bundle"
    ls "$(bundle_dir)"/crash_sess_1_*.txt > /dev/null
}
test_bundle_only_and_skip_bundle_modes() {
    test_start "--bundle-only builds just the bundle; --skip-bundle reuses it"
    run_body body_bundle_only_then_skip
    test_end
}

body_window_selection() {
    setup_report sess_1
    local s="$FD_LOGS/sessions/sess_1.session"
    sed -i -e 's/"started_at": "[^"]*"/"started_at": "2024-06-01T11:00:00+00:00"/' \
        -e 's/"status": "running"/"status": "crashed"/' \
        -e 's/"pid": 99999999/"detected_at": "2024-06-01T12:05:00+00:00"/' "$s"
    local n
    # window 12:00-12:10 holds the death: newest mtime (appended after detection)
    for n in 100000 105000 120000 121000; do echo "x $n" > "$FD_LOGS/heartbeat_20240601_$n.log"; done
    touch -d '2024-06-01 10:00:00' "$FD_LOGS/heartbeat_20240601_100000.log"
    echo "supervisor line" > "$FD_LOGS/diag_events.log"      # mtime = now, after detection
    bash "$PROJ/diag-report.sh" --session sess_1 --segments-only > "$TEST_DIR/rep.out" 2>&1
    local b; b=$(bundle_dir)
    [ -f "$b/segments/heartbeat_20240601_120000.log" ]       # last window kept despite its mtime
    [ -f "$b/segments/heartbeat_20240601_105000.log" ]       # window ends exactly at session start
    [ ! -e "$b/segments/heartbeat_20240601_100000.log" ]     # window ended before the session
    [ ! -e "$b/segments/heartbeat_20240601_121000.log" ]     # window started after detection
    assert_contains "$(cat "$b/diag_events.log")" "supervisor line"
}
test_segments_selected_by_window_not_mtime() {
    test_start "segments are chosen by the window in their name; diag_events.log is always bundled"
    run_body body_window_selection
    test_end
}

body_two_phase_one_bundle() {
    setup_report sess_1
    echo "heartbeat line" > "$FD_LOGS/heartbeat_20990101_000000.log"
    bash "$PROJ/diag-report.sh" --session sess_1 --segments-only > /dev/null 2>&1
    assert_eq 1 "$(ls -d "$FD_ARCHIVE"/crash_* | wc -l)"
    ! grep -q sudo "$CALLS"                                  # phase 1 never needs privileges
    local b; b=$(bundle_dir)
    assert_contains "$(cat "$b/MANIFEST.txt")" "segments-only"
    [ ! -e "$b/journal-prev-boot-tail.txt" ]
    # the new session appends later: phase 2 must not re-select segments
    echo "new session" >> "$FD_LOGS/heartbeat_20990101_000000.log"
    echo "late" > "$FD_LOGS/fast_20990101_000000.log"
    bash "$PROJ/diag-report.sh" --session sess_1 --bundle-only > /dev/null 2>&1
    assert_eq 1 "$(ls -d "$FD_ARCHIVE"/crash_* | wc -l)" "no duplicate bundle"
    assert_not_contains "$(cat "$b/segments/heartbeat_20990101_000000.log")" "new session"
    [ ! -e "$b/segments/fast_20990101_000000.log" ]
    assert_contains "$(cat "$b/journal-prev-boot-faults.txt")" "Oops"
    assert_contains "$(cat "$b/MANIFEST.txt")" "bundle phase:       complete"
    assert_eq 1 "$(grep -c 'journalctl -b -1' "$CALLS")" "the journal is read in a single pass"
    bash "$PROJ/diag-report.sh" --session sess_1 --skip-bundle > /dev/null 2>&1
    assert_eq 1 "$(ls -d "$FD_ARCHIVE"/crash_* | wc -l)" "skip-bundle reuses it"
}
test_segments_only_then_bundle_only_make_one_bundle() {
    test_start "--segments-only then --bundle-only complete a single bundle"
    run_body body_two_phase_one_bundle
    test_end
}

body_unique_report_names() {
    setup_report sess_1
    write_marker sess_2 "$OLD_BOOT"
    bash "$PROJ/diag-report.sh" --session sess_1 > /dev/null 2>&1
    bash "$PROJ/diag-report.sh" --session sess_2 > /dev/null 2>&1
    bash "$PROJ/diag-report.sh" --session sess_1 > /dev/null 2>&1
    assert_eq 3 "$(ls "$FD_REPORTS" | wc -l)" "no report overwritten"
    ls "$FD_REPORTS" | grep -q 'crash_sess_2_'
}
test_report_filenames_are_unique() {
    test_start "report files carry the session id and never overwrite each other"
    run_body body_unique_report_names
    test_end
}

body_no_relabel() {
    setup_report sess_1
    bash "$PROJ/diag-report.sh" --session sess_1 > /dev/null 2>&1
    assert_contains "$(cat "$FD_LOGS/sessions/sess_1.session")" '"status": "running"'
    write_marker sess_3 "$OLD_BOOT" stopped
    bash "$PROJ/diag-report.sh" --session sess_3 --mark-crashed > /dev/null 2>&1
    assert_contains "$(cat "$FD_LOGS/sessions/sess_3.session")" '"status": "stopped"'
}
test_manual_report_does_not_relabel_live_session() {
    test_start "a manual report never marks a running or stopped session crashed"
    run_body body_no_relabel
    test_end
}

run_tests "$0" "${1:-}"
