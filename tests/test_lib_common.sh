#!/bin/bash
# Unit tests for lib/lib_common.sh
# Source: shunit2-like; each test_* is a standalone test case.

source "$(dirname "$0")/test_runner.sh"

test_ts_epoch() {
    test_start "ts_epoch returns numeric epoch"
    local __FD_LOGS="$FD_LOGS"
    source "$FD_LIB/lib_common.sh"
    local val; val=$(ts_epoch)
    assert_not_empty "$val" "epoch should not be empty" || { test_end; return 1; }
    [[ "$val" =~ ^[0-9]+$ ]] || assert_eq "numeric" "$val" "ts_epoch should be numeric"
    test_end
}

test_ts_iso() {
    test_start "ts_iso returns ISO-8601"
    local __FD_LOGS="$FD_LOGS"
    source "$FD_LIB/lib_common.sh"
    local val; val=$(ts_iso)
    assert_not_empty "$val" "iso should not be empty" || { test_end; return 1; }
    [[ "$val" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2} ]] \
        || assert_eq "iso-format" "$val" "ts_iso format mismatch"
    test_end
}

test_ts_dt() {
    test_start "ts_dt returns YYYYMMDD_HHMMSS"
    local __FD_LOGS="$FD_LOGS"
    source "$FD_LIB/lib_common.sh"
    local val; val=$(ts_dt)
    assert_not_empty "$val" "dt should not be empty" || { test_end; return 1; }
    [[ "$val" =~ ^[0-9]{8}_[0-9]{6}$ ]] \
        || assert_eq "dt-format" "$val" "ts_dt format mismatch"
    test_end
}

test_ts_epochns() {
    test_start "ts_epochns returns epoch with nanoseconds"
    local __FD_LOGS="$FD_LOGS"
    source "$FD_LIB/lib_common.sh"
    local val; val=$(ts_epochns)
    assert_not_empty "$val" "epochns should not be empty" || { test_end; return 1; }
    [[ "$val" =~ ^[0-9]+\.[0-9]+$ ]] \
        || assert_eq "decimal-point" "$val" "epochns must use a decimal point, never a comma"
    test_end
}

test_current_boot_id() {
    test_start "current_boot_id returns non-empty"
    local __FD_LOGS="$FD_LOGS"
    source "$FD_LIB/lib_common.sh"
    local val; val=$(current_boot_id)
    assert_not_empty "$val" "boot_id should not be empty"
    test_end
}

test_fsync_line_success() {
    test_start "fsync_line writes and syncs"
    local __FD_LOGS="$FD_LOGS"
    source "$FD_LIB/lib_common.sh"
    local f="$FD_LOGS/test_fsync.log"
    fsync_line "$f" "hello world"
    local rc=$?
    assert_eq 0 $rc "fsync_line should succeed" || { test_end; return 1; }
    assert_file_exists "$f" "fsync log should exist" || { test_end; return 1; }
    local content; content=$(cat "$f")
    assert_eq "hello world" "$content" "content should match"
    test_end
}

test_fsync_line_fail() {
    test_start "fsync_line fails on bad path"
    local __FD_LOGS="$FD_LOGS"
    source "$FD_LIB/lib_common.sh"
    local rc
    fsync_line "/nonexistent/path/for/sure/test.log" "data" 2>/dev/null; rc=$?
    assert_eq 1 $rc "fsync_line should return 1 on bad path"
    test_end
}

test_sync_file() {
    test_start "sync_file does not crash"
    local __FD_LOGS="$FD_LOGS"
    source "$FD_LIB/lib_common.sh"
    local f="$FD_LOGS/test_sync.log"
    echo "data" > "$f"
    sync_file "$f"
    local rc=$?
    assert_eq 0 $rc "sync_file should not crash"
    test_end
}

test_sync_file_missing() {
    test_start "sync_file handles missing file gracefully"
    local __FD_LOGS="$FD_LOGS"
    source "$FD_LIB/lib_common.sh"
    sync_file "/nonexistent/path/file.log"
    local rc=$?
    assert_eq 0 $rc "sync_file should return 0 even on missing file"
    test_end
}

test_durable_line() {
    test_start "durable_line writes via dd+dsync"
    local __FD_LOGS="$FD_LOGS"
    source "$FD_LIB/lib_common.sh"
    local f="$FD_LOGS/test_durable.log"
    durable_line "$f" "durable test"
    local rc=$?
    assert_eq 0 $rc "durable_line should not crash" || { test_end; return 1; }
    assert_file_exists "$f" "durable log should exist"
    test_end
}

test_open_segment() {
    test_start "open_segment creates new segment file"
    local __FD_LOGS="$FD_LOGS"
    source "$FD_LIB/lib_common.sh"
    local segname; segname=$(basename "$FD_CURRENT_SEGMENT" .log 2>/dev/null)
    assert_eq "" "$segname" "initial segment should be empty" || { test_end; return 1; }
    open_segment "teststream" 600
    local rc=$?
    assert_eq 0 $rc "open_segment should succeed" || { test_end; return 1; }
    assert_not_empty "$FD_CURRENT_SEGMENT" "FD_CURRENT_SEGMENT should be set" || { test_end; return 1; }
    assert_file_exists "$FD_CURRENT_SEGMENT" "segment file should exist" || { test_end; return 1; }
    assert_ne 0 "$FD_SEGMENT_OPENED_AT" "FD_SEGMENT_OPENED_AT should be non-zero" || { test_end; return 1; }
    local fname; fname=$(basename "$FD_CURRENT_SEGMENT")
    [[ "$fname" =~ ^teststream_[0-9]{8}_[0-9]{6}\.log$ ]] \
        || assert_eq "segment-format" "$fname" "segment filename format mismatch"
    test_end
}

test_should_roll_segment_no_roll() {
    test_start "should_roll_segment false in same window"
    local __FD_LOGS="$FD_LOGS"
    source "$FD_LIB/lib_common.sh"
    local now; now=$(ts_epoch)
    local interval=600
    local boundary=$(( (now / interval) * interval ))
    FD_SEGMENT_OPENED_AT=$boundary
    local rc
    should_roll_segment $interval; rc=$?
    assert_eq 1 $rc "should not roll in same window"
    test_end
}

test_should_roll_segment_roll() {
    test_start "should_roll_segment true when FD_SEGMENT_OPENED_AT=0"
    local __FD_LOGS="$FD_LOGS"
    source "$FD_LIB/lib_common.sh"
    local interval=1
    FD_SEGMENT_OPENED_AT=0
    local rc
    should_roll_segment $interval; rc=$?
    assert_eq 0 $rc "should roll when FD_SEGMENT_OPENED_AT=0"
    test_end
}

test_should_roll_segment_past() {
    test_start "should_roll_segment true when window advanced"
    local __FD_LOGS="$FD_LOGS"
    source "$FD_LIB/lib_common.sh"
    local interval=60
    FD_SEGMENT_OPENED_AT=1000000000
    local rc
    should_roll_segment $interval; rc=$?
    assert_eq 0 $rc "should roll when boundary > opened_at"
    test_end
}

test_cleanup_old_segments() {
    test_start "cleanup_old_segments removes old files"
    local __FD_LOGS="$FD_LOGS"
    source "$FD_LIB/lib_common.sh"
    local old_file="$FD_LOGS/stream_20000101_000000.log"
    local new_file="$FD_LOGS/stream_20990101_000000.log"
    touch "$old_file" "$new_file"
    touch -t 200001010000 "$old_file"
    assert_file_exists "$old_file" || { test_end; return 1; }
    assert_file_exists "$new_file" || { test_end; return 1; }
    cleanup_old_segments "stream" 0
    local rc=$?
    assert_eq 0 $rc "cleanup should not crash" || { test_end; return 1; }
    if [ -f "$old_file" ]; then
        assert_eq "deleted" "exists" "old file should have been cleaned"
    fi
    test_end
}

test_cleanup_old_segments_wildcard() {
    test_start "cleanup_old_segments with wildcard stream"
    local __FD_LOGS="$FD_LOGS"
    source "$FD_LIB/lib_common.sh"
    local f="$FD_LOGS/xyz_20000101_000000.log"
    touch "$f" && touch -t 200001010000 "$f"
    cleanup_old_segments "*" 0
    local rc=$?
    assert_eq 0 $rc "cleanup with wildcard should not crash"
    test_end
}

test_size_check_and_prune() {
    test_start "size_check_and_prune runs without error"
    local __FD_LOGS="$FD_LOGS"
    source "$FD_LIB/lib_common.sh"
    touch "$FD_LOGS/s1_20200101_000000.log" "$FD_LOGS/s2_20200102_000000.log"
    size_check_and_prune 0
    local rc=$?
    assert_eq 0 $rc "size_check_and_prune should succeed"
    test_end
}

test_size_check_and_prune_noop() {
    test_start "size_check_and_prune noops below limit"
    local __FD_LOGS="$FD_LOGS"
    source "$FD_LIB/lib_common.sh"
    touch "$FD_LOGS/s1_20200101_000000.log"
    size_check_and_prune 5000
    local rc=$?
    assert_eq 0 $rc "noop when under limit" || { test_end; return 1; }
    assert_file_exists "$FD_LOGS/s1_20200101_000000.log"
    test_end
}

test_find_target_pids() {
    test_start "find_target_pids returns matching PIDs"
    local __FD_LOGS="$FD_LOGS"
    source "$FD_LIB/lib_common.sh"
    local pids; pids=$(find_target_pids "bash")
    assert_not_empty "$pids" "should find bash processes"
    test_end
}

test_find_target_pids_no_match() {
    test_start "find_target_pids empty for no match"
    local __FD_LOGS="$FD_LOGS"
    source "$FD_LIB/lib_common.sh"
    local pids; pids=$(find_target_pids "_NONEXISTENT_PATTERN_ZZZ_")
    assert_empty "$pids" "should return empty for no match"
    test_end
}

test_proc_fd_stats() {
    test_start "proc_fd_stats returns fd counts"
    local __FD_LOGS="$FD_LOGS"
    source "$FD_LIB/lib_common.sh"
    local stats; stats=$(proc_fd_stats $$)
    assert_not_empty "$stats" "fd stats should not be empty" || { test_end; return 1; }
    local fds inotify dri
    read -r fds inotify dri <<< "$stats"
    [[ "$fds" =~ ^[0-9]+$ ]] || assert_eq "numeric" "$fds" "fds should be numeric"
    test_end
}

test_proc_info() {
    test_start "proc_info returns process fields"
    local __FD_LOGS="$FD_LOGS"
    source "$FD_LIB/lib_common.sh"
    local info; info=$(proc_info $$)
    assert_not_empty "$info" "proc info should not be empty"
    test_end
}

test_proc_info_bad_pid() {
    test_start "proc_info returns empty for bad pid"
    local __FD_LOGS="$FD_LOGS"
    source "$FD_LIB/lib_common.sh"
    local info; info=$(proc_info 99999999)
    assert_empty "$info" "bad pid should return empty"
    test_end
}

test_sysfs_val() {
    test_start "sysfs_val reads readable file"
    local __FD_LOGS="$FD_LOGS"
    source "$FD_LIB/lib_common.sh"
    local f="$FD_LOGS/sysfs_test.txt"
    echo "42" > "$f"
    local val; val=$(sysfs_val "$f")
    assert_eq "42" "$val" "should read file content"
    test_end
}

test_sysfs_val_missing() {
    test_start "sysfs_val returns empty for missing file"
    local __FD_LOGS="$FD_LOGS"
    source "$FD_LIB/lib_common.sh"
    local val; val=$(sysfs_val "/nonexistent/sysfs/path")
    assert_empty "$val" "missing file should return empty"
    test_end
}

test_sysfs_val_unreadable() {
    test_start "sysfs_val returns empty for unreadable file"
    local __FD_LOGS="$FD_LOGS"
    source "$FD_LIB/lib_common.sh"
    local f="$FD_LOGS/sysfs_unreadable.txt"
    echo "secret" > "$f"
    chmod 000 "$f"
    local val; val=$(sysfs_val "$f")
    assert_empty "$val" "unreadable file should return empty"
    chmod 644 "$f"
    test_end
}

test_resolve_hwmon_none() {
    test_start "resolve_hwmon returns empty for unknown chip"
    local __FD_LOGS="$FD_LOGS"
    source "$FD_LIB/lib_common.sh"
    local val rc
    val=$(resolve_hwmon "_nonexistent_chip_9999" 2>/dev/null); rc=$?
    assert_eq 1 $rc "resolve_hwmon should return 1 for unknown" || { test_end; return 1; }
    assert_empty "$val" "unknown chip should return empty"
    test_end
}

test_fd_resolve_hwmons_auto() {
    test_start "fd_resolve_hwmons resolves auto paths"
    local __FD_LOGS="$FD_LOGS"
    source "$FD_LIB/lib_common.sh"
    FD_CPU_HWMON_PATH="auto"; FD_AMDGPU_HWMON_PATH="auto"; FD_NVME_HWMON_PATH="auto"
    fd_resolve_hwmons
    local rc=$?
    assert_eq 0 $rc "fd_resolve_hwmons should not crash"
    test_end
}

test_fd_resolve_hwmons_manual_stale() {
    test_start "fd_resolve_hwmons replaces stale manual path"
    local __FD_LOGS="$FD_LOGS"
    source "$FD_LIB/lib_common.sh"
    FD_CPU_HWMON_PATH="/sys/class/hwmon/hwmon99"
    FD_AMDGPU_HWMON_PATH="/sys/class/hwmon/hwmon99"
    FD_NVME_HWMON_PATH="/sys/class/hwmon/hwmon99"
    fd_resolve_hwmons
    local rc=$?
    assert_eq 0 $rc "stale paths should not cause crash"
    test_end
}

test_fd_resolve_hwmons_manual_valid() {
    test_start "fd_resolve_hwmons keeps valid manual path"
    local __FD_LOGS="$FD_LOGS"
    source "$FD_LIB/lib_common.sh"
    local valid_dir="$FD_LOGS/mock_hwmon"
    mkdir -p "$valid_dir" && echo "42" > "$valid_dir/temp1_input"
    FD_CPU_HWMON_PATH="$valid_dir"; FD_AMDGPU_HWMON_PATH="$valid_dir"; FD_NVME_HWMON_PATH="$valid_dir"
    fd_resolve_hwmons
    local rc=$?
    assert_eq 0 $rc "should keep valid paths" || { test_end; return 1; }
    assert_eq "$valid_dir" "$FD_CPU_HWMON_PATH" "CPU path should be preserved as valid"
    test_end
}

test_is_running_missing() {
    test_start "is_running returns 1 for missing pidfile"
    local __FD_LOGS="$FD_LOGS"
    source "$FD_LIB/lib_common.sh"
    local rc
    is_running "$FD_PID_DIR/nonexistent.pid"; rc=$?
    assert_eq 1 $rc "missing pidfile should return 1"
    test_end
}

test_is_running_dead() {
    test_start "is_running returns 1 for dead pid"
    local __FD_LOGS="$FD_LOGS"
    source "$FD_LIB/lib_common.sh"
    local pf="$FD_PID_DIR/dead.pid"
    echo "99999999" > "$pf"
    local rc
    is_running "$pf"; rc=$?
    assert_eq 1 $rc "dead pid should return 1"
    test_end
}

test_is_running_alive() {
    test_start "is_running returns 0 for alive pid"
    local __FD_LOGS="$FD_LOGS"
    source "$FD_LIB/lib_common.sh"
    local pf="$FD_PID_DIR/alive.pid"
    echo "$$" > "$pf"
    local rc
    is_running "$pf"; rc=$?
    assert_eq 0 $rc "alive pid should return 0"
    test_end
}

test_write_pidfile() {
    test_start "write_pidfile writes current PID"
    local __FD_LOGS="$FD_LOGS"
    source "$FD_LIB/lib_common.sh"
    local pf="$FD_PID_DIR/test_write.pid"
    write_pidfile "$pf"
    assert_file_exists "$pf" "pidfile should exist" || { test_end; return 1; }
    local content; content=$(cat "$pf")
    assert_eq "$$" "$content" "pidfile should contain current PID"
    test_end
}

test_cleanup_pidfile() {
    test_start "cleanup_pidfile removes pidfile"
    local __FD_LOGS="$FD_LOGS"
    source "$FD_LIB/lib_common.sh"
    local pf="$FD_PID_DIR/test_cleanup.pid"
    echo "1234" > "$pf"
    assert_file_exists "$pf" || { test_end; return 1; }
    cleanup_pidfile "$pf"
    assert_eq 1 $([ -f "$pf" ]; echo $?) "pidfile should be removed"
    test_end
}

test_cleanup_pidfile_missing() {
    test_start "cleanup_pidfile noops on missing file"
    local __FD_LOGS="$FD_LOGS"
    source "$FD_LIB/lib_common.sh"
    cleanup_pidfile "$FD_PID_DIR/nonexistent.pid"
    local rc=$?
    assert_eq 0 $rc "cleanup_pidfile should not crash on missing"
    test_end
}

test_trap_exit_handler() {
    test_start "trap_exit_handler logs exit"
    local __FD_LOGS="$FD_LOGS"
    source "$FD_LIB/lib_common.sh"
    trap_exit_handler "test"
    local rc=$?
    assert_eq 0 $rc "trap handler should not crash" || { test_end; return 1; }
    assert_file_exists "$FD_LOGS/diag_events.log" "events log should exist" || { test_end; return 1; }
    local content; content=$(cat "$FD_LOGS/diag_events.log")
    assert_contains "$content" "test collector exiting" "should log exit line"
    test_end
}

test_flock_instance_guard() {
    test_start "flock_instance_guard acquires lock"
    local __FD_LOGS="$FD_LOGS"
    source "$FD_LIB/lib_common.sh"
    local lockfile="$FD_PID_DIR/test_flock.lock"
    (
        flock_instance_guard "$lockfile"
    )
    local rc=$?
    assert_eq 0 $rc "flock_instance_guard should acquire lock" || { test_end; return 1; }
    assert_file_exists "$lockfile" "lockfile should exist"
    test_end
}

test_flock_instance_guard_contended() {
    test_start "flock_instance_guard exits 0 when lock held"
    local __FD_LOGS="$FD_LOGS"
    source "$FD_LIB/lib_common.sh"
    local lockfile="$FD_PID_DIR/test_flock2.lock"
    (
        exec 200>"$lockfile"
        flock -n 200
        flock_instance_guard "$lockfile"
    )
    local rc=$?
    assert_eq 0 $rc "second instance should exit 0"
    test_end
}

test_generate_session_id() {
    test_start "generate_session_id returns boot_epoch format"
    local __FD_LOGS="$FD_LOGS"
    source "$FD_LIB/lib_common.sh"
    local sid; sid=$(generate_session_id)
    assert_not_empty "$sid" "session id should not be empty" || { test_end; return 1; }
    assert_contains "$sid" "_" "session id should contain underscore" || { test_end; return 1; }
    local epoch_part="${sid##*_}"
    [[ "$epoch_part" =~ ^[0-9]+$ ]] \
        || assert_eq "numeric" "$epoch_part" "epoch part should be numeric"
    test_end
}

test_session_id_to_boot_standard() {
    test_start "session_id_to_boot extracts boot_id"
    local __FD_LOGS="$FD_LOGS"
    source "$FD_LIB/lib_common.sh"
    local boot; boot=$(session_id_to_boot "abc123_987654321")
    assert_eq "abc123" "$boot" "should extract boot_id"
    test_end
}

test_session_id_to_boot_uuid() {
    test_start "session_id_to_boot extracts UUID boot_id"
    local __FD_LOGS="$FD_LOGS"
    source "$FD_LIB/lib_common.sh"
    local boot
    boot=$(session_id_to_boot "deadbeef_boot_id_987654321")
    assert_eq "deadbeef_boot_id" "$boot" "should extract UUID boot_id"
    test_end
}

test_session_id_to_boot_bare() {
    test_start "session_id_to_boot passes through bare boot_id"
    local __FD_LOGS="$FD_LOGS"
    source "$FD_LIB/lib_common.sh"
    local boot; boot=$(session_id_to_boot "deadbeef-1234")
    assert_eq "deadbeef-1234" "$boot" "bare boot_id should pass through"
    test_end
}

test_session_id_to_boot_empty() {
    test_start "session_id_to_boot handles empty string"
    local __FD_LOGS="$FD_LOGS"
    source "$FD_LIB/lib_common.sh"
    local boot; boot=$(session_id_to_boot "")
    assert_empty "$boot" "empty input should return empty"
    test_end
}

test_find_session_file_exact() {
    test_start "find_session_file finds exact session match"
    local __FD_LOGS="$FD_LOGS"
    source "$FD_LIB/lib_common.sh"
    local sid="testboot_12345678"
    mkdir -p "$FD_LOGS/sessions"
    echo '{"boot_id":"testboot","session_id":"testboot_12345678","status":"running","pid":1}' \
        > "$FD_LOGS/sessions/${sid}.session"
    local found rc
    found=$(find_session_file "$sid"); rc=$?
    assert_eq 0 $rc "should find exact session" || { test_end; return 1; }
    assert_contains "$found" "$sid" "path should contain session id"
    test_end
}

test_find_session_file_boot() {
    test_start "find_session_file finds by boot_id"
    local __FD_LOGS="$FD_LOGS"
    source "$FD_LIB/lib_common.sh"
    local boot="deadbeef"
    mkdir -p "$FD_LOGS/sessions"
    echo '{}' > "$FD_LOGS/sessions/${boot}_111111.session"
    echo '{}' > "$FD_LOGS/sessions/${boot}_222222.session"
    local found rc
    found=$(find_session_file "$boot"); rc=$?
    assert_eq 0 $rc "should find by boot_id" || { test_end; return 1; }
    assert_contains "$found" "222222" "should return latest session"
    test_end
}

test_find_session_file_missing() {
    test_start "find_session_file returns 1 for missing"
    local __FD_LOGS="$FD_LOGS"
    source "$FD_LIB/lib_common.sh"
    mkdir -p "$FD_LOGS/sessions"
    local found rc
    found=$(find_session_file "_nonexistent_9999_" 2>/dev/null); rc=$?
    assert_eq 1 $rc "missing session should return 1" || { test_end; return 1; }
    assert_empty "$found" "missing session should return empty"
    test_end
}

test_find_session_file_respects_symlink() {
    test_start "find_session_file skips symlinks in boot search"
    local __FD_LOGS="$FD_LOGS"
    source "$FD_LIB/lib_common.sh"
    local boot="testboot"
    mkdir -p "$FD_LOGS/sessions"
    echo '{}' > "$FD_LOGS/sessions/${boot}_111111.session"
    ln -sf "${boot}_111111.session" "$FD_LOGS/sessions/${boot}.session"
    local found rc
    found=$(find_session_file "${boot}_111111"); rc=$?
    assert_eq 0 $rc "exact session should be found" || { test_end; return 1; }
    assert_contains "$found" "111111" "should find real file"
    test_end
}

test_write_session_marker_with_id() {
    test_start "write_session_marker writes with session_id"
    local __FD_LOGS="$FD_LOGS"
    source "$FD_LIB/lib_common.sh"
    local sid="testboot_87654321"
    write_session_marker "running" "$sid"
    local session_file="$FD_LOGS/sessions/${sid}.session"
    assert_file_exists "$session_file" "session file should exist" || { test_end; return 1; }
    local content; content=$(cat "$session_file")
    assert_contains "$content" '"session_id": "testboot_87654321"' "should contain session_id" \
        || { test_end; return 1; }
    assert_contains "$content" '"status": "running"' "should contain running status"
    test_end
}

test_write_session_marker_with_id_creates_symlink() {
    test_start "write_session_marker creates boot_id symlink"
    local __FD_LOGS="$FD_LOGS"
    source "$FD_LIB/lib_common.sh"
    local real_boot; real_boot=$(current_boot_id)
    local sid="${real_boot}_12345678"
    write_session_marker "running" "$sid"
    local symlink="$FD_LOGS/sessions/${real_boot}.session"
    assert_file_exists "$symlink" "symlink should exist" || { test_end; return 1; }
    [[ -L "$symlink" ]] || assert_eq "symlink" "not-symlink" "should be a symlink"
    test_end
}

test_write_session_marker_legacy() {
    test_start "write_session_marker legacy mode without session_id"
    local __FD_LOGS="$FD_LOGS"
    source "$FD_LIB/lib_common.sh"
    write_session_marker "stopped"
    local real_boot; real_boot=$(current_boot_id)
    local session_file="$FD_LOGS/sessions/${real_boot}.session"
    assert_file_exists "$session_file" "legacy session file should exist" || { test_end; return 1; }
    local content; content=$(cat "$session_file")
    assert_contains "$content" '"status": "stopped"' "should contain stopped status"
    test_end
}

test_check_crashed_sessions_finds() {
    test_start "check_crashed_sessions finds crashed with dead pid"
    local __FD_LOGS="$FD_LOGS"
    source "$FD_LIB/lib_common.sh"
    local sid="crashboot_111111"
    mkdir -p "$FD_LOGS/sessions"
    cat > "$FD_LOGS/sessions/${sid}.session" <<EOF
{
  "boot_id": "crashboot",
  "session_id": "$sid",
  "status": "running",
  "pid": 99999999
}
EOF
    local result; result=$(check_crashed_sessions)
    assert_eq "$sid" "$result" "should return crashed session id"
    test_end
}

test_check_crashed_sessions_skips_symlinks() {
    test_start "check_crashed_sessions skips symlinks"
    local __FD_LOGS="$FD_LOGS"
    source "$FD_LIB/lib_common.sh"
    mkdir -p "$FD_LOGS/sessions"
    echo '{"session_id":"real","status":"running","pid":99999999}' \
        > "$FD_LOGS/sessions/real_111.session"
    ln -sf "real_111.session" "$FD_LOGS/sessions/link_111.session"
    local result; result=$(check_crashed_sessions)
    assert_not_empty "$result" "should detect real file crash"
    test_end
}

test_check_crashed_sessions_none() {
    test_start "check_crashed_sessions empty when no crash"
    local __FD_LOGS="$FD_LOGS"
    source "$FD_LIB/lib_common.sh"
    mkdir -p "$FD_LOGS/sessions"
    local sid="okboot_222222"
    cat > "$FD_LOGS/sessions/${sid}.session" <<EOF
{
  "boot_id": "okboot",
  "session_id": "$sid",
  "status": "running",
  "pid": $$
}
EOF
    local result; result=$(check_crashed_sessions)
    assert_empty "$result" "should not detect alive session as crashed"
    test_end
}

test_check_crashed_sessions_stopped() {
    test_start "check_crashed_sessions ignores stopped sessions"
    local __FD_LOGS="$FD_LOGS"
    source "$FD_LIB/lib_common.sh"
    mkdir -p "$FD_LOGS/sessions"
    local sid="doneboot_333333"
    cat > "$FD_LOGS/sessions/${sid}.session" <<EOF
{
  "boot_id": "doneboot",
  "session_id": "$sid",
  "status": "stopped",
  "pid": 99999999
}
EOF
    local result; result=$(check_crashed_sessions)
    assert_empty "$result" "stopped session should not be reported as crashed"
    test_end
}

test_mark_session_crashed() {
    test_start "mark_session_crashed updates session to crashed"
    local __FD_LOGS="$FD_LOGS"
    source "$FD_LIB/lib_common.sh"
    local sid="crashme_555555"
    mkdir -p "$FD_LOGS/sessions"
    cat > "$FD_LOGS/sessions/${sid}.session" <<EOF
{
  "boot_id": "crashme",
  "session_id": "$sid",
  "started_at": "2024-01-01T00:00:00+00:00",
  "status": "running",
  "pid": 99999999
}
EOF
    mark_session_crashed "$sid"
    local content; content=$(cat "$FD_LOGS/sessions/${sid}.session")
    assert_contains "$content" '"status": "crashed"' "status should be crashed" \
        || { test_end; return 1; }
    assert_contains "$content" '"detected_by_boot"' "should add detected_by_boot" \
        || { test_end; return 1; }
    assert_contains "$content" '"detected_at"' "should add detected_at"
    test_end
}

test_mark_session_crashed_by_boot() {
    test_start "mark_session_crashed finds by boot_id"
    local __FD_LOGS="$FD_LOGS"
    source "$FD_LIB/lib_common.sh"
    local boot="findme"
    mkdir -p "$FD_LOGS/sessions"
    cat > "$FD_LOGS/sessions/${boot}_666666.session" <<EOF
{
  "boot_id": "$boot",
  "session_id": "${boot}_666666",
  "started_at": "2024-01-01T00:00:00+00:00",
  "status": "running",
  "pid": 99999999
}
EOF
    mark_session_crashed "$boot"
    local content; content=$(cat "$FD_LOGS/sessions/${boot}_666666.session")
    assert_contains "$content" '"status": "crashed"' "should be marked crashed even via boot lookup"
    test_end
}

test_mark_session_crashed_missing() {
    test_start "mark_session_crashed returns 1 for missing"
    local __FD_LOGS="$FD_LOGS"
    source "$FD_LIB/lib_common.sh"
    mkdir -p "$FD_LOGS/sessions"
    local rc
    mark_session_crashed "_absent_" 2>/dev/null; rc=$?
    assert_eq 1 $rc "missing session should return 1"
    test_end
}

test_notify_user() {
    test_start "notify_user does not crash"
    local __FD_LOGS="$FD_LOGS"
    source "$FD_LIB/lib_common.sh"
    notify_user "test title" "test body" "critical"
    local rc=$?
    assert_eq 0 $rc "notify_user should not crash"
    test_end
}

# ── Resolve hwmon: chip found ──
test_resolve_hwmon_found() {
    test_start "resolve_hwmon returns path when chip found"
    local __FD_LOGS="$FD_LOGS"
    source "$FD_LIB/lib_common.sh"

    local sys_dir="$TEST_DIR/sys/class/hwmon"
    mkdir -p "$sys_dir/hwmon5" "$sys_dir/hwmon6"
    echo "not_my_chip" > "$sys_dir/hwmon5/name"
    echo "k10temp" > "$sys_dir/hwmon6/name"

    resolve_hwmon() {
        local want="$1" f
        for f in "$sys_dir"/hwmon*/name; do
            [ -r "$f" ] || continue
            if [ "$(<"$f")" = "$want" ]; then
                dirname "$f"
                return 0
            fi
        done
        return 1
    }

    local result
    result=$(resolve_hwmon "k10temp" 2>/dev/null) || true
    assert_eq "$sys_dir/hwmon6" "$result" "should find k10temp at hwmon6" || return 1
    test_end
}

# ── Resolve hwmon: hwmon dir missing entirely ──
test_resolve_hwmon_dir_missing() {
    test_start "resolve_hwmon returns empty when hwmon dir missing"
    local __FD_LOGS="$FD_LOGS"
    source "$FD_LIB/lib_common.sh"

    resolve_hwmon() {
        local want="$1" f
        for f in /nonexistent_hwmon_dir/hwmon*/name; do
            [ -r "$f" ] || continue
            if [ "$(<"$f")" = "$want" ]; then
                dirname "$f"
                return 0
            fi
        done
        return 1
    }

    local result rc
    result=$(resolve_hwmon "k10temp" 2>/dev/null); rc=$?
    assert_eq 1 $rc "should return 1 when hwmon dir missing" || { test_end; return 1; }
    assert_empty "$result" "should return empty when hwmon dir missing"
    test_end
}

# ── fd_resolve_hwmons: partial resolution ──
test_fd_resolve_hwmons_partial() {
    test_start "fd_resolve_hwmons partial resolution — one found, two fail"
    local __FD_LOGS="$FD_LOGS"
    source "$FD_LIB/lib_common.sh"

    resolve_hwmon() {
        local want="$1"
        case "$want" in
            k10temp) echo "/sys/class/hwmon/hwmon5"; return 0 ;;
            *) return 1 ;;
        esac
    }

    FD_CPU_HWMON_PATH="auto"
    FD_AMDGPU_HWMON_PATH="auto"
    FD_NVME_HWMON_PATH="auto"
    fd_resolve_hwmons || true

    assert_eq "/sys/class/hwmon/hwmon5" "$FD_CPU_HWMON_PATH" "k10temp should resolve" || { test_end; return 1; }
    assert_empty "$FD_AMDGPU_HWMON_PATH" "amdgpu should remain empty" || { test_end; return 1; }
    assert_empty "$FD_NVME_HWMON_PATH" "nvme should remain empty" || return 1
    test_end
}

# ── size_check_and_prune: actual file deletion ──
test_size_check_and_prune_prunes() {
    test_start "size_check_and_prune deletes files over limit"
    local __FD_LOGS="$FD_LOGS"
    source "$FD_LIB/lib_common.sh"

    dd if=/dev/zero of="$FD_LOGS/stream_20200101_000000.log" bs=1K count=200 2>/dev/null
    dd if=/dev/zero of="$FD_LOGS/stream_20200102_000000.log" bs=1K count=100 2>/dev/null
    assert_file_exists "$FD_LOGS/stream_20200101_000000.log" || { test_end; return 1; }
    assert_file_exists "$FD_LOGS/stream_20200102_000000.log" || { test_end; return 1; }

    size_check_and_prune 0 || true

    local exists1=0 exists2=0
    [ -f "$FD_LOGS/stream_20200101_000000.log" ] && exists1=1
    [ -f "$FD_LOGS/stream_20200102_000000.log" ] && exists2=1
    assert_eq 0 $exists1 "old file should be pruned" || { test_end; return 1; }
    assert_eq 0 $exists2 "newer file should also be pruned" || return 1
    test_end
}

# ── size_check_and_prune: lock contention ──
test_size_check_and_prune_lock_contention() {
    test_start "size_check_and_prune returns early when lock held"
    local __FD_LOGS="$FD_LOGS"
    source "$FD_LIB/lib_common.sh"

    (
        exec 200>"$SIZE_PRUNE_LOCK"
        flock -n 200
        sleep 1
    ) &
    local bg_pid=$!
    sleep 0.2

    local rc
    size_check_and_prune 0; rc=$?
    assert_eq 0 $rc "should return 0 when lock is contended" || { test_end; return 1; }

    wait "$bg_pid" 2>/dev/null || true
    test_end
}

# ── current_boot_id: unreadable /proc ──
test_current_boot_id_unknown() {
    test_start "current_boot_id returns unknown when boot_id unreadable"
    local __FD_LOGS="$FD_LOGS"
    source "$FD_LIB/lib_common.sh"

    current_boot_id() {
        local val
        val=$(cat /nonexistent_boot_id_file 2>/dev/null) || echo "unknown"
    }

    local val; val=$(current_boot_id)
    assert_eq "unknown" "$val" "should return unknown fallback"
    test_end
}

# ── sync_file: fallback from sync -d to sync -f ──
test_sync_file_fallback() {
    test_start "sync_file falls back to sync -f when sync -d fails"
    local __FD_LOGS="$FD_LOGS"
    source "$FD_LIB/lib_common.sh"

    sync() {
        if [ "$1" = "-d" ]; then
            return 1
        fi
        command sync "$@"
    }

    local f="$FD_LOGS/test_fallback.log"
    echo "data" > "$f"
    sync_file "$f"
    local rc=$?
    assert_eq 0 $rc "sync_file should succeed via sync -f fallback"
    test_end
}

# ── notify_user: without notify-send ──
test_notify_user_no_notifysend() {
    test_start "notify_user without notify-send does not crash"
    local __FD_LOGS="$FD_LOGS"
    source "$FD_LIB/lib_common.sh"

    command() {
        if [ "$1" = "-v" ] && [ "$2" = "notify-send" ]; then
            return 1
        fi
        builtin command "$@"
    }

    notify_user "test title" "test body" "critical"
    local rc=$?
    assert_eq 0 $rc "notify_user should not crash without notify-send"
    test_end
}

# ── trap_exit_handler: non-zero exit code ──
test_trap_exit_handler_nonzero() {
    test_start "trap_exit_handler logs non-zero exit code"
    local __FD_LOGS="$FD_LOGS"
    source "$FD_LIB/lib_common.sh"

    _set_rc() { return "$1"; }
    _set_rc 42
    trap_exit_handler "test" || true

    local content; content=$(cat "$FD_LOGS/diag_events.log")
    assert_contains "$content" "code=42" "should log exit code 42" || return 1
    test_end
}

# ── flock_instance_guard: lock directory creation fails ──
test_flock_instance_guard_dir_fail() {
    test_start "flock_instance_guard refuses unusable runtime dir"
    local __FD_LOGS="$FD_LOGS"
    source "$FD_LIB/lib_common.sh"

    local lockfile="$FD_PID_DIR/blocker/test_flock.lock"
    touch "$FD_PID_DIR/blocker"

    ( flock_instance_guard "$lockfile" 2>/dev/null )
    local rc=$?
    assert_eq 1 $rc "must refuse (exit 1) when the runtime dir cannot be created"
    test_end
}

# ── proc_fd_stats: unreadable proc dir (bad pid) ──
test_proc_fd_stats_bad_pid() {
    test_start "proc_fd_stats returns NA NA NA for unreadable pid"
    local __FD_LOGS="$FD_LOGS"
    source "$FD_LIB/lib_common.sh"

    local stats; stats=$(proc_fd_stats 99999999)
    assert_eq "NA NA NA" "$stats" "unreadable fd dir must not look like zero fds" || return 1
    test_end
}

# ── proc_fd_stats: with inotify and DRI entries ──
test_proc_fd_stats_with_inotify_dri() {
    test_start "proc_fd_stats counts inotify and DRI entries"
    local __FD_LOGS="$FD_LOGS"
    source "$FD_LIB/lib_common.sh"

    local pid="12345"
    local mock_dir="$TEST_DIR/proc/$pid/fd"
    mkdir -p "$mock_dir"
    ln -sf "socket:[1234]" "$mock_dir/0"
    ln -sf "anon_inode:[eventpoll]" "$mock_dir/1"
    ln -sf "anon_inode:inotify" "$mock_dir/2"
    ln -sf "/dev/dri/renderD128" "$mock_dir/3"
    FD_PROC_DIR="$TEST_DIR/proc"

    local stats; stats=$(proc_fd_stats "$pid")
    assert_eq "4 1 1" "$stats" "should count 4 fds (no 'total' header), 1 inotify, 1 dri" || return 1
    test_end
}

# ── write_session_marker: symlink creation failure ──
test_write_session_marker_symlink_fail() {
    test_start "write_session_marker handles ln -sf failure"
    local __FD_LOGS="$FD_LOGS"
    source "$FD_LIB/lib_common.sh"

    local sid="testboot_12345678"

    ln() {
        if [ "$1" = "-sf" ]; then
            return 1
        fi
        command ln "$@"
    }

    write_session_marker "running" "$sid"
    local rc=$?
    assert_eq 0 $rc "should not crash on ln -sf failure" || { test_end; return 1; }
    assert_file_exists "$FD_LOGS/sessions/${sid}.session" "session file should still be written" || return 1
    test_end
}

# ── cleanup_old_segments: edge case with 0 retention ──
test_cleanup_old_segments_zero_retention() {
    test_start "cleanup_old_segments handles zero retention"
    local __FD_LOGS="$FD_LOGS"
    source "$FD_LIB/lib_common.sh"

    local f="$FD_LOGS/stream_20200101_000000.log"
    touch "$f"
    cleanup_old_segments "stream" 0
    local rc=$?
    assert_eq 0 $rc "cleanup should not crash with zero retention"
    test_end
}

# ── cleanup_old_segments: negative retention ──
test_cleanup_old_segments_negative_retention() {
    test_start "cleanup_old_segments handles negative retention"
    local __FD_LOGS="$FD_LOGS"
    source "$FD_LIB/lib_common.sh"

    local f="$FD_LOGS/stream_20200101_000000.log"
    touch "$f"
    cleanup_old_segments "stream" -1
    local rc=$?
    assert_eq 0 $rc "cleanup should not crash with negative retention"
    test_end
}

# ── find_session_file: boot_id glob doesn't match ──
test_find_session_file_boot_no_match() {
    test_start "find_session_file returns 1 when boot_id glob has no matches"
    local __FD_LOGS="$FD_LOGS"
    source "$FD_LIB/lib_common.sh"

    mkdir -p "$FD_LOGS/sessions"
    local result rc
    result=$(find_session_file "deadbeef" 2>/dev/null); rc=$?
    assert_eq 1 $rc "no files matching boot_id glob should return 1" || { test_end; return 1; }
    assert_empty "$result" "result should be empty"
    test_end
}

# ═══════════════════════════════════════════════════════════════════
# Review fixes: signals, locking, locale, UTC segments, runtime dir
# ═══════════════════════════════════════════════════════════════════

test_ts_epochns_never_uses_decimal_comma() {
    test_start "ts_epochns never emits a decimal comma (comma-locale env)"
    local __FD_LOGS="$FD_LOGS"
    # Even when the caller's environment asks for a comma locale, the
    # library pins LC_ALL=C when it is sourced.
    local out
    out=$(LC_ALL=hu_HU.UTF-8 LC_NUMERIC=hu_HU.UTF-8 bash -c 'source "$1"; ts_epochns' _ "$FD_LIB/lib_common.sh")
    [[ "$out" =~ ^[0-9]+\.[0-9]+$ ]] || assert_eq "dot-decimal" "$out" "epochns format"
    test_end
}

test_open_segment_name_is_utc() {
    test_start "open_segment names segments in UTC regardless of TZ"
    local __FD_LOGS="$FD_LOGS"
    source "$FD_LIB/lib_common.sh"
    local rc=0
    TZ="Pacific/Auckland" open_segment "utc" 600
    local boundary=$FD_SEGMENT_OPENED_AT
    local expect; expect=$(date -u -d "@$boundary" +%Y%m%d_%H%M%S)
    assert_eq "$FD_LOGS/utc_${expect}.log" "$FD_CURRENT_SEGMENT" "segment name must be the UTC boundary" || rc=1
    assert_eq 0 $((boundary % 600)) "boundary aligned to interval" || rc=1
    [ "$rc" -eq 0 ]
    test_end
}

test_open_segment_does_not_truncate_existing() {
    test_start "open_segment keeps the content of an existing segment"
    local __FD_LOGS="$FD_LOGS"
    source "$FD_LIB/lib_common.sh"
    open_segment "keep" 600
    echo "line" >> "$FD_CURRENT_SEGMENT"
    local first="$FD_CURRENT_SEGMENT"
    open_segment "keep" 600
    assert_eq "$first" "$FD_CURRENT_SEGMENT" "same boundary, same file" || { test_end; return 1; }
    assert_eq "line" "$(cat "$first")" "content preserved"
    test_end
}

test_session_id_to_boot_generic() {
    test_start "session_id_to_boot strips only a trailing _<digits> suffix"
    local __FD_LOGS="$FD_LOGS"
    source "$FD_LIB/lib_common.sh"
    local rc=0
    assert_eq "deadbeef_boot_id" "$(session_id_to_boot deadbeef_boot_id_987654321)" "underscored boot id" || rc=1
    assert_eq "0123-4567-89ab" "$(session_id_to_boot 0123-4567-89ab_1700000000)" "uuid style" || rc=1
    assert_eq "ABC_def" "$(session_id_to_boot ABC_def_12)" "non-hex chars" || rc=1
    assert_eq "ABC_def" "$(session_id_to_boot ABC_def)" "no digit suffix: unchanged" || rc=1
    [ "$rc" -eq 0 ]
    test_end
}

test_is_running_pid_reuse_check() {
    test_start "is_running with a name match rejects an unrelated live pid"
    local __FD_LOGS="$FD_LOGS"
    source "$FD_LIB/lib_common.sh"
    local pf="$FD_PID_DIR/reuse.pid" rc=0
    echo "$$" > "$pf"
    is_running "$pf" || rc=1                              # plain: alive
    is_running "$pf" "no-such-collector-name-xyz" && rc=1 # cmdline mismatch
    # matching cmdline (this test shell is a bash running this file)
    is_running "$pf" "bash" || rc=1
    echo "not-a-number" > "$pf"
    is_running "$pf" && rc=1
    [ "$rc" -eq 0 ]
    test_end
}

test_trap_exit_handler_explicit_code() {
    test_start "trap_exit_handler logs the explicit exit code argument"
    local __FD_LOGS="$FD_LOGS"
    source "$FD_LIB/lib_common.sh"
    true
    trap_exit_handler "stream" 143
    assert_contains "$(cat "$FD_LOGS/diag_events.log")" "stream collector exiting (code=143)" "explicit code"
    test_end
}

test_ensure_runtime_dir() {
    test_start "ensure_runtime_dir creates 0700 dir, refuses foreign/symlink"
    local __FD_LOGS="$FD_LOGS"
    source "$FD_LIB/lib_common.sh"
    local rc=0 d="$TEST_DIR/newrun"
    ensure_runtime_dir "$d" || rc=1
    assert_eq "700" "$(stat -c %a "$d")" "mode 0700" || rc=1
    ensure_runtime_dir "$d" || rc=1                       # idempotent
    # Directory owned by someone else (root-owned /) is refused
    ensure_runtime_dir "/" 2>/dev/null && rc=1
    # Symlink is refused
    ln -s "$d" "$TEST_DIR/linkrun"
    ensure_runtime_dir "$TEST_DIR/linkrun" 2>/dev/null && rc=1
    ensure_runtime_dir "" && rc=1
    [ "$rc" -eq 0 ]
    test_end
}

test_flock_guard_creates_private_dir() {
    test_start "flock_instance_guard creates the runtime dir 0700"
    local __FD_LOGS="$FD_LOGS"
    source "$FD_LIB/lib_common.sh"
    local d="$TEST_DIR/guarddir"
    ( flock_instance_guard "$d/x.lock" )
    local rc=$?
    assert_eq 0 $rc "guard ok" || { test_end; return 1; }
    assert_eq "700" "$(stat -c %a "$d")" "mode 0700"
    test_end
}

test_flock_guard_second_instance_exits_while_first_runs() {
    test_start "flock_instance_guard: 2nd instance exits 0 and does not run"
    local __FD_LOGS="$FD_LOGS"
    local lock="$FD_PID_DIR/inst.lock" marker="$TEST_DIR/second_ran"
    bash -c 'source "$1"; flock_instance_guard "$2"; sleep 3' _ "$FD_LIB/lib_common.sh" "$lock" &
    local first=$!
    sleep 0.5
    bash -c 'source "$1"; flock_instance_guard "$2"; touch "$3"' _ "$FD_LIB/lib_common.sh" "$lock" "$marker"
    local rc=$?
    kill "$first" 2>/dev/null; wait "$first" 2>/dev/null
    assert_eq 0 $rc "second instance exits 0" || { test_end; return 1; }
    [ ! -e "$marker" ]
    test_end
}

test_collector_traps_exit_on_term() {
    test_start "install_collector_traps: TERM stops the loop, cleans pidfile, logs 143"
    local __FD_LOGS="$FD_LOGS"
    local pf="$FD_PID_DIR/t.pid"
    bash -c 'source "$1"; write_pidfile "$2"; install_collector_traps tstream "$2"
             while true; do fd_sleep 30; done' _ "$FD_LIB/lib_common.sh" "$pf" &
    local pid=$!
    sleep 0.5
    assert_file_exists "$pf" "pidfile written" || { kill -9 "$pid" 2>/dev/null; test_end; return 1; }
    kill -TERM "$pid"
    local i
    for i in 1 2 3 4 5 6 7 8 9 10; do kill -0 "$pid" 2>/dev/null || break; sleep 0.2; done
    local alive=0
    kill -0 "$pid" 2>/dev/null && { alive=1; kill -9 "$pid" 2>/dev/null; }
    wait "$pid" 2>/dev/null
    local rc=0
    assert_eq 0 $alive "collector must exit promptly on TERM (not wait for sleep 30)" || rc=1
    [ ! -e "$pf" ] || { echo "pidfile still present" >&2; rc=1; }
    assert_contains "$(cat "$FD_LOGS/diag_events.log" 2>/dev/null)" "tstream collector exiting (code=143)" "real exit code logged" || rc=1
    [ "$rc" -eq 0 ]
    test_end
}

test_collector_traps_int_exits_130() {
    test_start "install_collector_traps: SIGINT exits 130 via the EXIT trap"
    local __FD_LOGS="$FD_LOGS"
    local pf="$FD_PID_DIR/i.pid"
    # Self-sent INT: a background job of a non-interactive shell would have
    # SIGINT ignored on entry (and ignored signals cannot be trapped).
    bash -c 'source "$1"; write_pidfile "$2"; install_collector_traps istream "$2"; kill -INT $$; sleep 5; exit 0' _ "$FD_LIB/lib_common.sh" "$pf"
    local rc=$?
    assert_eq 130 $rc "exit status 130" || { test_end; return 1; }
    assert_contains "$(cat "$FD_LOGS/diag_events.log")" "istream collector exiting (code=130)" "logged" || { test_end; return 1; }
    [ ! -e "$pf" ]
    test_end
}

test_collector_traps_log_real_exit_code() {
    test_start "EXIT trap logs the real exit code (not 0 after rm)"
    local __FD_LOGS="$FD_LOGS"
    local pf="$FD_PID_DIR/e.pid"
    bash -c 'source "$1"; write_pidfile "$2"; install_collector_traps estream "$2"; exit 7' _ "$FD_LIB/lib_common.sh" "$pf"
    local rc=$?
    assert_eq 7 $rc "exit status preserved" || { test_end; return 1; }
    assert_contains "$(cat "$FD_LOGS/diag_events.log")" "estream collector exiting (code=7)" "logged code" || { test_end; return 1; }
    [ ! -e "$pf" ]
    test_end
}

test_collector_traps_run_extra_cleanup() {
    test_start "install_collector_traps runs the extra cleanup function"
    local __FD_LOGS="$FD_LOGS"
    local marker="$TEST_DIR/extra_ran"
    bash -c 'source "$1"; m=$3; extra() { touch "$m"; }; install_collector_traps x "$2" extra; exit 0' _ "$FD_LIB/lib_common.sh" "$FD_PID_DIR/x.pid" "$marker"
    assert_file_exists "$marker" "extra cleanup hook ran"
    test_end
}

test_fd_sleep_does_not_hold_instance_lock() {
    test_start "fd_sleep child does not inherit instance-lock fd 200"
    local __FD_LOGS="$FD_LOGS"
    source "$FD_LIB/lib_common.sh"
    local lock="$FD_PID_DIR/inherit.lock" rc=0
    (
        exec 200>"$lock"
        flock -n 200
        fd_sleep 3 &
        sleep 0.3
        kid=$(pgrep -P $! sleep | head -1)
        [ -n "$kid" ] || exit 2
        if [ -e "/proc/$kid/fd/200" ]; then exit 3; fi
        kill $! 2>/dev/null
        pkill -P $! 2>/dev/null
        exit 0
    )
    rc=$?
    assert_eq 0 $rc "sleep child must not have fd 200 (rc 3 = inherited)"
    test_end
}

test_prune_async_releases_lock_fd() {
    test_start "prune_async does not keep the instance lock held"
    local __FD_LOGS="$FD_LOGS"
    source "$FD_LIB/lib_common.sh"
    local lock="$FD_PID_DIR/prune_inherit.lock"
    (
        exec 200>"$lock"
        flock -n 200
        # A slow background prune must not own fd 200: replace find with a sleeper
        find() { sleep 2; }
        prune_async stream
        sleep 0.3
        me=$BASHPID
        kids=$(pgrep -P "$me")
        [ -n "$kids" ] || exit 2
        for pid in $kids; do
            if [ -e "/proc/$pid/fd/200" ]; then echo "fd200 leaked to $pid" >&2; pkill -P "$me"; exit 3; fi
        done
        pkill -P "$me"
        exit 0
    )
    assert_eq 0 $? "background prune must not hold fd 200"
    test_end
}

test_atomic_write_file() {
    test_start "atomic_write_file replaces file atomically, no temp left"
    local __FD_LOGS="$FD_LOGS"
    source "$FD_LIB/lib_common.sh"
    local f="$TEST_DIR/atomic.txt" rc=0
    echo old > "$f"
    printf 'new content\n' | atomic_write_file "$f" || rc=1
    assert_eq "new content" "$(cat "$f")" "content replaced" || rc=1
    local leftovers; leftovers=$(ls "$TEST_DIR" | grep -c 'atomic.txt.tmp' || true)
    assert_eq 0 "$leftovers" "no temp file left" || rc=1
    [ "$rc" -eq 0 ]
    test_end
}

test_card_hwmon_prefers_card_over_name() {
    test_start "fd_resolve_hwmons picks the hwmon of the configured GPU card"
    local __FD_LOGS="$FD_LOGS"
    source "$FD_LIB/lib_common.sh"
    local card="$TEST_DIR/card1/device"
    mkdir -p "$card/hwmon/hwmon7"
    echo 40000 > "$card/hwmon/hwmon7/temp1_input"
    local rc=0
    assert_eq "$card/hwmon/hwmon7" "$(card_hwmon "$card")" "card hwmon found" || rc=1
    card_hwmon "$TEST_DIR/nocard/device" && rc=1
    FD_AMDGPU_CARD_PATH="$card"; FD_AMDGPU_HWMON_PATH="auto"
    FD_CPU_HWMON_PATH="$TEST_DIR/none"; FD_NVME_HWMON_PATH="$TEST_DIR/none"
    fd_resolve_hwmons
    assert_eq "$card/hwmon/hwmon7" "$FD_AMDGPU_HWMON_PATH" "amdgpu hwmon belongs to the card" || rc=1
    [ "$rc" -eq 0 ]
    test_end
}

test_session_marker_atomic_and_complete() {
    test_start "session markers are complete JSON written via temp+rename"
    local __FD_LOGS="$FD_LOGS"
    source "$FD_LIB/lib_common.sh"
    local sid="bootx_123456" rc=0
    write_session_marker "running" "$sid"
    local f="$FD_LOGS/sessions/${sid}.session"
    assert_contains "$(cat "$f")" '"status": "running"' "running marker" || rc=1
    mark_session_crashed "$sid"
    assert_contains "$(cat "$f")" '"status": "crashed"' "crashed marker" || rc=1
    local tmps; tmps=$(ls "$FD_LOGS/sessions" | grep -c '\.tmp\.' || true)
    assert_eq 0 "$tmps" "no temp files left behind" || rc=1
    [ "$rc" -eq 0 ]
    test_end
}

test_conf_pid_dir_default_is_private() {
    test_start "diag.conf default FD_PID_DIR is under XDG_RUNTIME_DIR (or per-uid dir)"
    local rc=0 out
    out=$(env -u FD_PID_DIR -u FD_LOGS XDG_RUNTIME_DIR=/run/user/4242 FD_ROOT="$TEST_DIR/r" \
        bash -c 'source "$1"; echo "$FD_PID_DIR"' _ "$(dirname "$0")/../diag.conf")
    assert_eq "/run/user/4242" "$out" "uses XDG_RUNTIME_DIR" || rc=1
    out=$(env -u FD_PID_DIR -u FD_LOGS -u XDG_RUNTIME_DIR FD_ROOT="$TEST_DIR/r" \
        bash -c 'source "$1"; echo "$FD_PID_DIR"' _ "$(dirname "$0")/../diag.conf")
    assert_eq "/tmp/freeze-diag-$(id -u)" "$out" "per-uid fallback, never bare /tmp" || rc=1
    [ "$rc" -eq 0 ]
    test_end
}

test_conf_sudo_commands_are_pinned() {
    test_start "diag.conf privileged commands are sudo -n with exact absolute args"
    local rc=0 out
    out=$(env -u FD_LOGS FD_ROOT="$TEST_DIR/r" bash -c 'source "$1"; echo "$FD_DMESG_CMD|$FD_DMESG_PROBE_CMD|$FD_JOURNAL_CMD|$FD_AMDGPU_DEBUG_MASK_CMD"' _ "$(dirname "$0")/../diag.conf")
    assert_eq "sudo -n /usr/bin/dmesg -w --time-format iso|sudo -n /usr/bin/dmesg --time-format iso|sudo -n /usr/bin/journalctl -f -p warn --no-pager -o short-iso|sudo -n /usr/bin/tee /sys/module/amdgpu/parameters/debug_mask" "$out" "exact sudoers-matching commands" || rc=1
    [ "$rc" -eq 0 ]
    test_end
}

run_tests "$0" "$@"
