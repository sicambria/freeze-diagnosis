#!/bin/bash
# Tests for the diag-start.sh installer/uninstaller and the systemd unit.
# Runs the REAL script from a project copy; sudo/systemctl are PATH stubs that
# only log their arguments, HOME/XDG_* point into $TEST_DIR. Nothing real is touched.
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

install_run() { # extra args to diag-start.sh --install; env FD_SETPRIV_BIN default true-ish
    FD_SETPRIV_BIN="${FD_SETPRIV_BIN:-/bin/true}" bash "$PROJ/diag-start.sh" --install < /dev/null > "$TEST_DIR/inst.out" 2>&1
}
uninstall_run() {
    bash "$PROJ/diag-start.sh" --uninstall "$@" < /dev/null > "$TEST_DIR/uninst.out" 2>&1
}
calls() { cat "$CALLS"; }
line_of() { grep -n -m1 -- "$1" "$CALLS" | cut -d: -f1; }

body_install_happy() {
    hermetic_setup
    install_run
    local c; c=$(calls)
    assert_not_contains "$c" "sudo -n true" "no bare-command probe"
    assert_contains "$c" "sudo visudo -cf /etc/sudoers.d/.freeze-diag.new"
    assert_contains "$c" "sudo mv -f /etc/sudoers.d/.freeze-diag.new /etc/sudoers.d/freeze-diag"
    assert_contains "$c$(cat "$TEST_DIR/inst.out")" "/usr/local/bin/fd-pstore-dump"   # installed, or already up to date on this host
    assert_contains "$c" "systemctl --user daemon-reload"
    assert_contains "$c" "systemctl --user enable freeze-diag.service"
    # sudo -k (credential drop) comes after the last privileged install step
    [ "$(line_of "sudo -k")" -gt "$(line_of "freeze-diag$")" ]
    # sudoers content: user substituted, no placeholder left
    local staged; staged=$(cat "$TEST_DIR/staged_sudoers")
    assert_not_contains "$staged" "<USERNAME>"
    assert_contains "$staged" "$(id -un)"
    [ -f "$XDG_CONFIG_HOME/systemd/user/freeze-diag.service" ]
}
test_install_happy_path() {
    test_start "install: pinned-sudoers flow, helper path, unit and systemctl calls"
    run_body body_install_happy
    test_end
}

body_install_needs_setpriv() {
    hermetic_setup
    local rc=0
    FD_SETPRIV_BIN=/nonexistent/setpriv bash "$PROJ/diag-start.sh" --install < /dev/null > "$TEST_DIR/inst.out" 2>&1 || rc=$?
    assert_eq 1 "$rc"
    assert_contains "$(cat "$TEST_DIR/inst.out")" "setpriv"
    assert_eq "" "$(calls)" "nothing privileged attempted"
}
test_install_requires_setpriv() {
    test_start "install: fails clearly when setpriv is missing"
    run_body body_install_needs_setpriv
    test_end
}

body_install_no_sudo() {
    hermetic_setup
    export STUB_SUDO_V_RC=1
    install_run
    assert_not_contains "$(calls)" "sudo install"
    assert_contains "$(cat "$TEST_DIR/inst.out")" "sudo required but not available"
    [ -f "$XDG_CONFIG_HOME/systemd/user/freeze-diag.service" ]
}
test_install_without_sudo_degrades_gracefully() {
    test_start "install: without sudo it prints guidance and still installs the unit"
    run_body body_install_no_sudo
    test_end
}

body_install_no_bus() {
    hermetic_setup
    export STUB_RELOAD_RC=1
    local rc=0
    FD_SETPRIV_BIN=/bin/true bash "$PROJ/diag-start.sh" --install < /dev/null > "$TEST_DIR/inst.out" 2>&1 || rc=$?
    assert_eq 1 "$rc"
    assert_contains "$(cat "$TEST_DIR/inst.out")" "systemd user manager"
}
test_install_reports_missing_user_bus() {
    test_start "install: a missing systemd user bus gives a clear message"
    run_body body_install_no_bus
    test_end
}

body_unit_escaping() {
    local special="$TEST_DIR/My Proj%x&y|z"
    hermetic_setup "$special"
    FD_SETPRIV_BIN=/bin/true bash "$special/diag-start.sh" --install < /dev/null > "$TEST_DIR/inst.out" 2>&1
    local unit="$XDG_CONFIG_HOME/systemd/user/freeze-diag.service"
    local want_dir="$TEST_DIR/My Proj%%x&y|z"
    assert_contains "$(cat "$unit")" "ExecStart=\"$want_dir/diag-start.sh\""
    assert_contains "$(cat "$unit")" "ExecStop=\"$want_dir/diag-stop.sh\""
    assert_not_contains "$(cat "$unit")" "%h/.local"
}
test_unit_path_is_quoted_and_escaped() {
    test_start "unit: install path with space, %, & and | is quoted/escaped for systemd"
    run_body body_unit_escaping
    test_end
}

body_unit_static() {
    local u; u=$(cat "$REPO_DIR/freeze-diag.service")
    assert_contains "$u" 'ExecStart="'
    assert_contains "$u" "WantedBy=default.target"
    assert_not_contains "$u" "graphical-session.target"
    assert_contains "$u" "Restart=no"
}
test_unit_template() {
    test_start "unit template: quoted ExecStart, default.target, no graphical dependency"
    run_body body_unit_static
    test_end
}

body_uninstall_attempts_removal() {
    hermetic_setup
    mkdir -p "$XDG_CONFIG_HOME/systemd/user"; : > "$XDG_CONFIG_HOME/systemd/user/freeze-diag.service"
    uninstall_run
    # Not gated on a user-side "[ -f /etc/sudoers.d/... ]" (invisible when that dir is 0750)
    assert_contains "$(calls)" "sudo rm -f /etc/sudoers.d/freeze-diag"
    assert_contains "$(calls)" "/usr/local/bin/fd-pstore-dump"
    assert_not_contains "$(calls)" "sudo -n true"
    [ ! -f "$XDG_CONFIG_HOME/systemd/user/freeze-diag.service" ]
}
test_uninstall_removes_sudoers_and_helper_unconditionally() {
    test_start "uninstall: always attempts sudoers + root helper removal"
    run_body body_uninstall_attempts_removal
    test_end
}

body_uninstall_no_sudo() {
    hermetic_setup
    export STUB_SUDO_V_RC=1
    uninstall_run
    local o; o=$(cat "$TEST_DIR/uninst.out")
    assert_contains "$o" "rm -f /etc/sudoers.d/freeze-diag"
    assert_contains "$o" "fd-pstore-dump"
}
test_uninstall_without_sudo_prints_manual_steps_including_helper() {
    test_start "uninstall: without sudo, manual steps list sudoers and helper"
    run_body body_uninstall_no_sudo
    test_end
}

body_purge() {
    hermetic_setup
    mkdir -p "$FD_LOGS/sessions" "$FD_ARCHIVE/crash_x" "$FD_REPORTS" "$FD_ROOT/keepme"
    : > "$FD_LOGS/a.log"; : > "$FD_ROOT/keepme/file"
    : > "$FD_PID_DIR/freeze-diag-session.id"; : > "$FD_PID_DIR/freeze-diag-main.lock"
    : > "$FD_PID_DIR/freeze-diag-restart-x.count"
    uninstall_run --purge
    [ ! -e "$FD_LOGS" ] && [ ! -e "$FD_ARCHIVE" ] && [ ! -e "$FD_REPORTS" ]   # and not recreated
    [ -f "$FD_ROOT/keepme/file" ]                                             # foreign data untouched
    [ ! -e "$FD_PID_DIR/freeze-diag-session.id" ] && [ ! -e "$FD_PID_DIR/freeze-diag-main.lock" ]
    [ ! -e "$FD_PID_DIR/freeze-diag-restart-x.count" ]
}
test_purge_removes_only_own_dirs() {
    test_start "uninstall --purge: removes own dirs, runtime files, nothing else"
    run_body body_purge
    test_end
}

body_no_purge_keeps_logs() {
    hermetic_setup
    mkdir -p "$FD_LOGS"; : > "$FD_LOGS/a.log"
    uninstall_run
    [ -f "$FD_LOGS/a.log" ]
    assert_contains "$(cat "$TEST_DIR/uninst.out")" "Logs preserved"
}
test_uninstall_without_purge_keeps_logs() {
    test_start "uninstall without --purge keeps logs"
    run_body body_no_purge_keeps_logs
    test_end
}

body_uninstall_stops_manual_collectors() {
    hermetic_setup
    make_collector heartbeat "$BODY_LOOP"
    setsid bash "$FD_LIB/collector_heartbeat.sh" > /dev/null 2>&1 < /dev/null &
    disown
    wait_for "[ -f '$FD_PID_DIR/freeze-diag-heartbeat.pid' ]"
    local p; p=$(cat "$FD_PID_DIR/freeze-diag-heartbeat.pid")
    uninstall_run
    ! pid_alive "$p"
}
test_uninstall_stops_hand_started_collectors() {
    test_start "uninstall stops collectors that were started by hand"
    run_body body_uninstall_stops_manual_collectors
    test_end
}

body_refuse_root_like() {
    hermetic_setup
    # unsupported user names must be rejected before any privileged step
    local rc=0 out
    out=$(FD_SETPRIV_BIN=/bin/true bash -c 'id() { if [ "$1" = -un ]; then echo "Bad User"; else command id "$@"; fi; }; export -f id; bash "$0" --install' "$PROJ/diag-start.sh" < /dev/null 2>&1) || rc=$?
    assert_eq 1 "$rc"
    assert_contains "$out" "Unsupported user name"
    assert_eq "" "$(calls)"
}
test_install_rejects_unsafe_user_name() {
    test_start "install rejects user names that cannot go into sudoers"
    run_body body_refuse_root_like
    test_end
}


body_unit_refuses_special_chars() {
    local c bad rc
    for c in '$' '"' '\'; do
        bad="$TEST_DIR/p${c}q"
        hermetic_setup "$bad"
        rc=0
        FD_SETPRIV_BIN=/bin/true bash "$bad/diag-start.sh" --install < /dev/null > "$TEST_DIR/inst.out" 2>&1 || rc=$?
        assert_eq 1 "$rc" "install refuses a path containing $c"
        assert_contains "$(cat "$TEST_DIR/inst.out")" "cannot hold"
        [ ! -f "$XDG_CONFIG_HOME/systemd/user/freeze-diag.service" ]
        assert_not_contains "$(cat "$CALLS")" "visudo" "refused before any privileged step"
    done
}
test_install_refuses_unit_hostile_paths() {
    test_start "install: a path with \$, \" or backslash is refused with a clear message"
    run_body body_unit_refuses_special_chars
    test_end
}

body_unit_success_exit() {
    local u; u=$(cat "$REPO_DIR/freeze-diag.service")
    assert_contains "$u" "SuccessExitStatus=143"
    assert_contains "$u" "KillMode=mixed"
}
test_unit_treats_term_exit_as_success() {
    test_start "unit: exit 143 after TERM counts as a clean stop"
    run_body body_unit_success_exit
    test_end
}

body_unit_verifies() {
    command -v systemd-analyze > /dev/null 2>&1 || return 77
    local special="$TEST_DIR/My Proj%x&y|z"
    hermetic_setup "$special"
    FD_SETPRIV_BIN=/bin/true bash "$special/diag-start.sh" --install < /dev/null > "$TEST_DIR/inst.out" 2>&1
    local out
    out=$(systemd-analyze --user verify "$XDG_CONFIG_HOME/systemd/user/freeze-diag.service" 2>&1 || true)
    assert_not_contains "$out" "special characters"
    assert_not_contains "$out" "SuccessExitStatus"
}
test_unit_passes_systemd_verify() {
    test_start "unit: systemd-analyze finds no syntax problem (spaces and % in the path)"
    run_body body_unit_verifies
    test_end
}

run_tests "$0" "${1:-}"
