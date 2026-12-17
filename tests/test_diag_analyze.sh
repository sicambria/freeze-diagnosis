#!/bin/bash
# Unit tests for diag-analyze.sh
# Tests severity_label, severity_blocks, find_freeze_time, grep_logs, grep_dmesg,
# recent_stream_files, journalctl_since_window, check_same_boot_crashes,
# argument parsing, and all analyze_* functions.

source "$(dirname "$0")/test_runner.sh"

# ── Dependency loader ────────────────────────────────────────────
# Sources the REAL diag-analyze.sh (it only runs main when executed directly),
# so every test exercises production code, not a copy.
ANALYZE_SCRIPT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/diag-analyze.sh"
source_deps() {
    source "$ANALYZE_SCRIPT"
    CURRENT_BOOT="${CURRENT_BOOT:-test-boot-id}"
    ANALYZE_SESSION=""
    ANALYZE_BOOT=""
    ANALYZE_CURRENT=false
    reset_analysis_state
}

# ── Mock log helpers ─────────────────────────────────────────────
create_segment() {
    local stream="$1" suffix="$2"
    mkdir -p "$FD_LOGS"
    touch "$FD_LOGS/${stream}_${suffix}.log"
}

write_to_segment() {
    local stream="$1" suffix="$2" content="$3"
    mkdir -p "$FD_LOGS"
    echo "$content" >> "$FD_LOGS/${stream}_${suffix}.log"
}

touch_segment_mtime() {
    local stream="$1" suffix="$2" epoch="$3"
    touch -d "@$epoch" "$FD_LOGS/${stream}_${suffix}.log" 2>/dev/null || true
}

create_session_file() {
    local sid="$1" boot_id="$2" status="$3" started_at="$4" pid="${5:-$$}"
    mkdir -p "$FD_LOGS/sessions"
    cat > "$FD_LOGS/sessions/${sid}.session" <<EOF
{
  "boot_id": "$boot_id",
  "session_id": "$sid",
  "started_at": "$started_at",
  "status": "$status",
  "pid": $pid
}
EOF
    if [ -n "${detected_at:-}" ]; then
        sed -i "s/\"status\": \"$status\"/\"status\": \"$status\",\n  \"detected_at\": \"$detected_at\"/" "$FD_LOGS/sessions/${sid}.session"
    fi
}

create_crashed_session_file() {
    local sid="$1" boot_id="$2" started_at="$3" detected_at="$4"
    mkdir -p "$FD_LOGS/sessions"
    cat > "$FD_LOGS/sessions/${sid}.session" <<EOF
{
  "boot_id": "$boot_id",
  "session_id": "$sid",
  "started_at": "$started_at",
  "status": "crashed",
  "detected_by_boot": "testboot",
  "detected_at": "$detected_at"
}
EOF
}

create_context_file() {
    local id="$1"
    mkdir -p "$FD_LOGS"
    cat > "$FD_LOGS/context_${id}.log" <<EOF
Linux version 6.2.0-arch
cmdline BOOT_IMAGE=/vmlinuz-linux
bios_version F7
bios_date 01/01/2024
microcode 0x12345
boost enabled
governor performance
tainted P
amd_pstate active
EOF
}

# ── Reset globals ────────────────────────────────────────────────
reset_scores() {
    SCORE_GPU=0; SCORE_OOM=0; SCORE_NVME=0; SCORE_MEM=0
    SCORE_THERMAL=0; SCORE_LEAK=0; SCORE_KERNEL=0
    GPU_POWER_ANOMALY=0; PROCESS_TRIGGER=""
    GPU_EVIDENCE=""; OOM_EVIDENCE=""; NVME_EVIDENCE=""
    KERNEL_EVIDENCE=""; PSTORE_INFO=""; CPU_FREQ_INFO=""; CONTEXT_INFO=""
}

# ═══════════════════════════════════════════════════════════════════
#  SEVERITY LABEL
# ═══════════════════════════════════════════════════════════════════
test_severity_label_high() {
    test_start "severity_label 4 returns HIGH"
    source_deps
    assert_eq "HIGH" "$(severity_label 4)"
    test_end
}

test_severity_label_medium() {
    test_start "severity_label 3 returns MEDIUM"
    source_deps
    assert_eq "MEDIUM" "$(severity_label 3)"
    test_end
}

test_severity_label_low() {
    test_start "severity_label 2 returns LOW"
    source_deps
    assert_eq "LOW" "$(severity_label 2)"
    test_end
}

test_severity_label_none() {
    test_start "severity_label 0/1/else returns NONE"
    source_deps
    assert_eq "NONE" "$(severity_label 0)" || { test_end; return 1; }
    assert_eq "NONE" "$(severity_label 1)" || { test_end; return 1; }
    assert_eq "NONE" "$(severity_label 5)" || { test_end; return 1; }
    assert_eq "NONE" "$(severity_label -1)" || { test_end; return 1; }
    assert_eq "NONE" "$(severity_label abc)"
    test_end
}

# ═══════════════════════════════════════════════════════════════════
#  SEVERITY BLOCKS
# ═══════════════════════════════════════════════════════════════════
test_severity_blocks_high() {
    test_start "severity_blocks 4 returns red blocks"
    source_deps
    local expected expected_raw
    expected=$(echo -e "\e[31m████\e[0m")
    assert_eq "$expected" "$(severity_blocks 4)"
    test_end
}

test_severity_blocks_medium() {
    test_start "severity_blocks 3 returns yellow blocks"
    source_deps
    local expected
    expected=$(echo -e "\e[33m███ \e[0m")
    assert_eq "$expected" "$(severity_blocks 3)"
    test_end
}

test_severity_blocks_low() {
    test_start "severity_blocks 2 returns green blocks"
    source_deps
    local expected
    expected=$(echo -e "\e[32m██  \e[0m")
    assert_eq "$expected" "$(severity_blocks 2)"
    test_end
}

test_severity_blocks_none() {
    test_start "severity_blocks else returns gray block"
    source_deps
    assert_eq "█   " "$(severity_blocks 0)" || { test_end; return 1; }
    assert_eq "█   " "$(severity_blocks 1)" || { test_end; return 1; }
    assert_eq "█   " "$(severity_blocks 5)"
    test_end
}

# ═══════════════════════════════════════════════════════════════════
#  SESSION_ID_TO_BOOT (via lib_common)
# ═══════════════════════════════════════════════════════════════════
test_session_id_to_boot_standard() {
    test_start "session_id_to_boot extracts prefix"
    source_deps
    assert_eq "abc123" "$(session_id_to_boot "abc123_987654321")"
    test_end
}

test_session_id_to_boot_uuid() {
    test_start "session_id_to_boot extracts UUID boot_id"
    source_deps
    local boot
    boot=$(session_id_to_boot "deadbeef_boot_id_987654321")
    assert_eq "deadbeef_boot_id" "$boot"
    test_end
}

test_session_id_to_boot_bare() {
    test_start "session_id_to_boot passes through plain boot_id"
    source_deps
    assert_eq "myboot" "$(session_id_to_boot "myboot")"
    test_end
}

test_session_id_to_boot_empty() {
    test_start "session_id_to_boot handles empty"
    source_deps
    assert_empty "$(session_id_to_boot "")"
    test_end
}

# ═══════════════════════════════════════════════════════════════════
#  JOURNALCTL_SINCE_WINDOW
# ═══════════════════════════════════════════════════════════════════
test_journalctl_since_window_default_margin() {
    test_start "journalctl_since_window with default 300s margin"
    source_deps
    local result
    result=$(journalctl_since_window 1000000)
    assert_not_empty "$result" "should return a date string" || { test_end; return 1; }
    [[ "$result" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}\ [0-9]{2}:[0-9]{2}$ ]] \
        || assert_eq "YYYY-MM-DD HH:MM format" "$result" "wrong format"
    test_end
}

test_journalctl_since_window_custom_margin() {
    test_start "journalctl_since_window with custom 600s margin"
    source_deps
    local freeze_ts=1000000
    local expected_epoch=$((freeze_ts - 600))
    local expected
    expected=$(date -d "@$expected_epoch" '+%Y-%m-%d %H:%M')
    local result
    result=$(journalctl_since_window "$freeze_ts" 600)
    assert_eq "$expected" "$result"
    test_end
}

test_journalctl_since_window_large_margin() {
    test_start "journalctl_since_window with large margin"
    source_deps
    local result
    result=$(journalctl_since_window 1000000 86400)
    assert_not_empty "$result" "should handle 24h margin"
    test_end
}

# ═══════════════════════════════════════════════════════════════════
#  FIND_FREEZE_TIME
# ═══════════════════════════════════════════════════════════════════
test_find_freeze_time_no_session_gap() {
    test_start "find_freeze_time uses last heartbeat despite an earlier stall"
    source_deps
    local session_start=1000000 boot="testboot"
    local sid="${boot}_${session_start}"

    # A >3s stall mid-segment (I/O pressure) must NOT hide the later beats
    create_segment "heartbeat" "19700101_120000"
    write_to_segment "heartbeat" "19700101_120000" "1000000.5 HEARTBEAT 1"
    write_to_segment "heartbeat" "19700101_120000" "1000001.5 HEARTBEAT 2"
    write_to_segment "heartbeat" "19700101_120000" "1000010.5 HEARTBEAT 3"  # 9s stall
    write_to_segment "heartbeat" "19700101_120000" "1000011.5 HEARTBEAT 4"
    touch_segment_mtime "heartbeat" "19700101_120000" "$((session_start + 11))"
    create_session_file "$sid" "$boot" "running" "2024-01-01T00:00:00+00:00" 99999999

    local result
    result=$(find_freeze_time "$sid")
    assert_eq "1000011" "$result" "freeze time is the last heartbeat of the session"
    test_end
}

test_find_freeze_time_excludes_recovery_session() {
    test_start "find_freeze_time ignores heartbeats of the next session"
    source_deps
    local boot="testboot" start=1000000 next=1000500
    local sid="${boot}_${start}"
    create_segment "heartbeat" "19700101_120000"
    write_to_segment "heartbeat" "19700101_120000" "1000100.1 HEARTBEAT 1"
    write_to_segment "heartbeat" "19700101_120000" "1000200.1 HEARTBEAT 2"
    # post-reboot beats written by the recovery session (same segment file)
    write_to_segment "heartbeat" "19700101_120000" "1000510.1 HEARTBEAT 1"
    write_to_segment "heartbeat" "19700101_120000" "1000511.1 HEARTBEAT 2"
    touch_segment_mtime "heartbeat" "19700101_120000" "1000511"
    create_session_file "$sid" "$boot" "running" "2024-01-01T00:00:00+00:00" 99999999
    create_session_file "${boot}_${next}" "$boot" "running" "2024-01-01T00:08:00+00:00" $$

    local result
    result=$(find_freeze_time "$sid")
    assert_eq "1000200" "$result" "post-reboot heartbeats must not count"
    test_end
}

test_find_freeze_time_detected_at_bounds() {
    test_start "find_freeze_time bounds by detected_at"
    source_deps
    local boot="testboot" start=1000000
    local sid="${boot}_${start}"
    local detected_epoch=1000300
    create_segment "heartbeat" "19700101_120000"
    write_to_segment "heartbeat" "19700101_120000" "1000100 HEARTBEAT 1"
    write_to_segment "heartbeat" "19700101_120000" "1000250 HEARTBEAT 2"
    write_to_segment "heartbeat" "19700101_120000" "1000400 HEARTBEAT 3"
    touch_segment_mtime "heartbeat" "19700101_120000" "1000400"
    create_crashed_session_file "$sid" "$boot" "2024-01-01T00:00:00+00:00" "$(date -d "@$detected_epoch" --iso-8601=seconds)"

    local result
    result=$(find_freeze_time "$sid")
    assert_eq "1000250" "$result"
    test_end
}

test_find_freeze_time_no_session_no_gap() {
    test_start "find_freeze_time last ts when no gap in range"
    source_deps
    local session_start=1000000 boot="testboot"
    local sid="${boot}_${session_start}"

    create_segment "heartbeat" "19700101_120000"
    write_to_segment "heartbeat" "19700101_120000" "1000001 beat 1"
    write_to_segment "heartbeat" "19700101_120000" "1000002 beat 2"
    write_to_segment "heartbeat" "19700101_120000" "1000003 beat 3"
    touch_segment_mtime "heartbeat" "19700101_120000" "$((session_start + 3))"
    create_session_file "$sid" "$boot" "running" "2024-01-01T00:00:00+00:00" 99999999

    local result
    result=$(find_freeze_time "$sid")
    assert_eq "1000003" "$result"
    test_end
}

test_find_freeze_time_no_detected_at_long_session() {
    test_start "find_freeze_time works for a long session without detected_at"
    source_deps
    local session_start=1000000000 boot="testboot"
    local sid="${boot}_${session_start}"

    mkdir -p "$FD_LOGS/sessions"
    cat > "$FD_LOGS/sessions/${sid}.session" <<SESSEOF
{
  "boot_id": "$boot",
  "session_id": "$sid",
  "started_at": "2001-09-09T02:46:40+00:00",
  "status": "running",
  "pid": 99999999
}
SESSEOF
    # Session ran for 5 hours; the last heartbeat is far past start+600
    local last_ts=$((session_start + 18000))
    create_segment "heartbeat" "19700101_120000"
    write_to_segment "heartbeat" "19700101_120000" "${last_ts}.2 HEARTBEAT 9"
    touch_segment_mtime "heartbeat" "19700101_120000" "$last_ts"

    local result
    result=$(find_freeze_time "$sid")
    assert_eq "$last_ts" "$result" "no upper cutoff without detected_at/next session"
    test_end
}

test_find_freeze_time_no_session_id() {
    test_start "find_freeze_time with empty session_id uses latest heartbeat"
    source_deps
    create_segment "heartbeat" "19700101_120000"
    write_to_segment "heartbeat" "19700101_120000" "2000000 newer beat"
    create_segment "heartbeat" "19700101_110000"
    write_to_segment "heartbeat" "19700101_110000" "1000000 older beat"

    local result
    result=$(find_freeze_time "")
    assert_eq "2000000" "$result" "should return timestamp from newest file"
    test_end
}

test_find_freeze_time_no_heartbeat_files() {
    test_start "find_freeze_time returns 0 with no heartbeat files"
    source_deps
    local result
    result=$(find_freeze_time "")
    assert_eq "0" "$result" "should return 0 when no files exist"
    test_end
}

# ═══════════════════════════════════════════════════════════════════
#  GREP_LOGS / GREP_DMESG
# ═══════════════════════════════════════════════════════════════════
test_grep_logs_finds_pattern() {
    test_start "grep_logs finds matching pattern in segments"
    source_deps
    write_to_segment "dmesg" "19700101_120000" "D: [timestamp] amdgpu ring timeout"
    write_to_segment "fast" "19700101_120000" "normal log line"
    local result
    result=$(grep_logs "amdgpu")
    assert_contains "$result" "amdgpu" "should find amdgpu line" || { test_end; return 1; }
    assert_not_contains "$result" "normal" "should not match non-dmesg" || { test_end; return 1; }
    local dmesg_result
    dmesg_result=$(grep_dmesg "amdgpu")
    assert_contains "$dmesg_result" "amdgpu" "grep_dmesg should find amdgpu in dmesg stream"
    test_end
}

test_grep_logs_no_match() {
    test_start "grep_logs returns empty for no match"
    source_deps
    write_to_segment "dmesg" "19700101_120000" "D: some log"
    local result
    result=$(grep_logs "NONEXISTENT_PATTERN_ZZZ")
    assert_empty "$result"
    test_end
}

test_grep_logs_no_files() {
    test_start "grep_logs returns empty when no segment files exist"
    source_deps
    local result
    result=$(grep_logs "anything")
    assert_empty "$result"
    test_end
}

test_grep_dmesg_multiple_matches() {
    test_start "grep_dmesg finds multiple matching lines"
    source_deps
    write_to_segment "dmesg" "19700101_120000" "D: [0] amdgpu ring timeout on ring 0"
    write_to_segment "dmesg" "19700101_120000" "D: [1] amdgpu fence timeout"
    write_to_segment "dmesg" "19700101_120000" "D: [2] random other message"
    local result
    result=$(grep_dmesg "amdgpu")
    local count
    count=$(echo "$result" | grep -c . || true)
    assert_eq "2" "$count" "should find 2 amdgpu lines"
    test_end
}

# ═══════════════════════════════════════════════════════════════════
#  RECENT_STREAM_FILES
# ═══════════════════════════════════════════════════════════════════
test_recent_stream_files_returns_sorted() {
    test_start "recent_stream_files returns files oldest first"
    source_deps
    write_to_segment "gpu" "19700101_100000" "old data"
    write_to_segment "gpu" "19700101_120000" "middle data"
    write_to_segment "gpu" "19700101_140000" "new data"
    local now
    now=$(date +%s)
    touch -d "@$((now - 900))" "$FD_LOGS/gpu_19700101_100000.log"
    touch -d "@$((now - 600))" "$FD_LOGS/gpu_19700101_120000.log"
    touch -d "@$((now - 300))" "$FD_LOGS/gpu_19700101_140000.log"

    local result
    result=$(recent_stream_files gpu "$now" 1200)
    assert_contains "$(echo "$result" | sed -n '1p')" "100000" "oldest first" || { test_end; return 1; }
    assert_contains "$(echo "$result" | sed -n '2p')" "120000" "middle second" || { test_end; return 1; }
    assert_contains "$(echo "$result" | sed -n '3p')" "140000" "newest last"
    test_end
}

test_recent_stream_files_empty() {
    test_start "recent_stream_files returns empty for non-existent stream"
    source_deps
    local result
    result=$(recent_stream_files "nonexistent_stream" "$(date +%s)")
    assert_empty "$result"
    test_end
}

test_recent_stream_files_ignores_other_streams() {
    test_start "recent_stream_files ignores other stream files"
    source_deps
    write_to_segment "gpu" "19700101_120000" "gpu data"
    write_to_segment "fast" "19700101_120000" "fast data"
    local result
    result=$(recent_stream_files gpu "$(date +%s)")
    assert_contains "$result" "gpu" "should include gpu files" || { test_end; return 1; }
    assert_not_contains "$result" "fast" "should exclude fast files"
    test_end
}

test_recent_stream_files_maxage_filter() {
    test_start "recent_stream_files only returns segments near the freeze"
    source_deps
    write_to_segment "gpu" "19700101_100000" "very old"
    write_to_segment "gpu" "19700101_120000" "recent"
    local freeze=2000000
    touch -d "@$((freeze - 90000))" "$FD_LOGS/gpu_19700101_100000.log"
    touch -d "@$((freeze - 100))"  "$FD_LOGS/gpu_19700101_120000.log"

    local result
    result=$(recent_stream_files gpu "$freeze" 300)
    assert_contains "$result" "120000" "segment covering the window should appear" || { test_end; return 1; }
    assert_not_contains "$result" "100000" "segment from long before the window is filtered"
    test_end
}

test_recent_stream_files_anchored_to_freeze_not_now() {
    test_start "recent_stream_files for an old freeze: crash segment comes first"
    source_deps
    write_to_segment "gpu" "19700101_100000" "pre-crash"
    write_to_segment "gpu" "19700105_100000" "much later"
    local freeze=1700000000
    touch -d "@$((freeze - 10))" "$FD_LOGS/gpu_19700101_100000.log"
    touch -d "@$((freeze + 400000))" "$FD_LOGS/gpu_19700105_100000.log"

    local result first
    result=$(recent_stream_files gpu "$freeze" 300)
    first=$(echo "$result" | head -1)
    assert_contains "$first" "19700101_100000" "the crash segment comes first"
    test_end
}

# ═══════════════════════════════════════════════════════════════════
#  CHECK_SAME_BOOT_CRASHES
# ═══════════════════════════════════════════════════════════════════
test_check_same_boot_crashes_finds_previous() {
    test_start "check_same_boot_crashes finds previous crash in same boot"
    source_deps
    local boot="testboot"
    local cur_sid="${boot}_200"
    local prev_sid="${boot}_100"

    create_crashed_session_file "$prev_sid" "$boot" "2024-01-01T00:01:00+00:00" "2024-01-01T00:02:00+00:00"
    create_session_file "$cur_sid" "$boot" "running" "2024-01-01T00:03:00+00:00" $$

    local result
    result=$(check_same_boot_crashes "$boot" "$cur_sid")
    assert_not_empty "$result" "should find previous crash" || { test_end; return 1; }
    assert_contains "$result" "1|" "should have count 1"
    local count="${result%%|*}"
    assert_eq "1" "$count" "should report 1 crash"
    test_end
}

test_check_same_boot_crashes_no_crashes() {
    test_start "check_same_boot_crashes returns empty when no crashes"
    source_deps
    local boot="testboot"
    local cur_sid="${boot}_200"
    create_session_file "$cur_sid" "$boot" "running" "2024-01-01T00:03:00+00:00" $$

    local result
    result=$(check_same_boot_crashes "$boot" "$cur_sid")
    assert_empty "$result"
    test_end
}

test_check_same_boot_crashes_different_boot() {
    test_start "check_same_boot_crashes ignores different boot_id"
    source_deps
    create_crashed_session_file "other_100" "otherboot" "2024-01-01T00:01:00+00:00" "2024-01-01T00:02:00+00:00"
    create_session_file "myboot_200" "myboot" "running" "2024-01-01T00:03:00+00:00" $$

    local result
    result=$(check_same_boot_crashes "myboot" "myboot_200")
    assert_empty "$result" "different boot should not match"
    test_end
}

test_check_same_boot_crashes_skips_self() {
    test_start "check_same_boot_crashes skips current session"
    source_deps
    local boot="testboot"
    local sid="${boot}_100"

    create_crashed_session_file "$sid" "$boot" "2024-01-01T00:01:00+00:00" "2024-01-01T00:02:00+00:00"

    local result
    result=$(check_same_boot_crashes "$boot" "$sid")
    assert_empty "$result" "should not count itself"
    test_end
}

# ═══════════════════════════════════════════════════════════════════
#  ANALYZE_GPU
# ═══════════════════════════════════════════════════════════════════
test_analyze_gpu_high_severity() {
    test_start "analyze_gpu score=4 for >2 matches"
    source_deps
    reset_scores
    write_to_segment "dmesg" "19700101_120000" "D: [0] amdgpu ring timeout on ring 0"
    write_to_segment "dmesg" "19700101_120000" "D: [1] amdgpu fence timeout"
    write_to_segment "dmesg" "19700101_120000" "D: [2] amdgpu GPU fault"
    analyze_gpu 1000000
    assert_eq 4 "$SCORE_GPU" ">2 matches should set SCORE_GPU=4" || { test_end; return 1; }
    assert_not_empty "$GPU_EVIDENCE" "GPU_EVIDENCE should contain matches"
    test_end
}

test_analyze_gpu_medium_severity() {
    test_start "analyze_gpu score=3 for 1-2 matches"
    source_deps
    reset_scores
    write_to_segment "dmesg" "19700101_120000" "D: [0] amdgpu ring timeout on ring 0"
    analyze_gpu 1000000
    assert_eq 3 "$SCORE_GPU" "1 match should set SCORE_GPU=3" || { test_end; return 1; }
    assert_not_empty "$GPU_EVIDENCE"
    test_end
}

test_analyze_gpu_no_evidence() {
    test_start "analyze_gpu score=0 with no matches"
    source_deps
    reset_scores
    analyze_gpu 1000000
    assert_eq 0 "$SCORE_GPU" "no matches should leave SCORE_GPU=0" || { test_end; return 1; }
    assert_empty "$GPU_EVIDENCE"
    test_end
}

test_analyze_gpu_power_anomaly_detected() {
    test_start "analyze_gpu_power_anomaly detects sustained high power/busy ratio"
    source_deps
    local freeze_ts=1000000
    write_to_segment "gpu" "19700101_120000" "999980|busy=5|power=40.00|vram=4096"
    write_to_segment "gpu" "19700101_120000" "999985|busy=5|power=45.50|vram=4096"
    write_to_segment "gpu" "19700101_120000" "999990|busy=10|power=50.00|vram=4096"
    write_to_segment "gpu" "19700101_120000" "999995|busy=5|power=30.00|vram=4096"
    touch_segment_mtime "gpu" "19700101_120000" "$freeze_ts"

    analyze_gpu_power_anomaly "$freeze_ts"
    assert_ne "0" "$GPU_POWER_ANOMALY" "power anomaly should be non-zero" || { test_end; return 1; }
    assert_eq "9.10" "$GPU_POWER_ANOMALY" "highest ratio (45.5W / 5%)" || { test_end; return 1; }
    assert_eq 3 "$SCORE_GPU" "should elevate SCORE_GPU to 3"
    test_end
}

test_analyze_gpu_power_anomaly_idle_apu_ignored() {
    test_start "analyze_gpu_power_anomaly ignores an idle APU (low absolute power)"
    source_deps
    local freeze_ts=1000000
    write_to_segment "gpu" "19700101_120000" "999980|busy=1|power=5.00"
    write_to_segment "gpu" "19700101_120000" "999985|busy=1|power=5.00"
    write_to_segment "gpu" "19700101_120000" "999990|busy=1|power=5.00"
    write_to_segment "gpu" "19700101_120000" "999995|busy=1|power=5.00"
    touch_segment_mtime "gpu" "19700101_120000" "$freeze_ts"
    analyze_gpu_power_anomaly "$freeze_ts"
    assert_eq "0" "$GPU_POWER_ANOMALY" "5W at 1% is a normal idle APU" || { test_end; return 1; }
    assert_eq 0 "$SCORE_GPU"
    test_end
}

test_analyze_gpu_power_anomaly_needs_sustained() {
    test_start "analyze_gpu_power_anomaly needs consecutive samples"
    source_deps
    local freeze_ts=1000000
    write_to_segment "gpu" "19700101_120000" "999980|busy=5|power=40.00"
    write_to_segment "gpu" "19700101_120000" "999985|busy=50|power=20.00"
    write_to_segment "gpu" "19700101_120000" "999990|busy=5|power=40.00"
    touch_segment_mtime "gpu" "19700101_120000" "$freeze_ts"
    analyze_gpu_power_anomaly "$freeze_ts"
    assert_eq "0" "$GPU_POWER_ANOMALY" "two isolated spikes are not a hang signature"
    test_end
}

test_analyze_gpu_ignores_post_freeze_samples() {
    test_start "analyze_gpu_power_anomaly ignores samples after the freeze"
    source_deps
    local freeze_ts=1000000
    write_to_segment "gpu" "19700101_120000" "1000010|busy=5|power=40.00"
    write_to_segment "gpu" "19700101_120000" "1000020|busy=5|power=40.00"
    write_to_segment "gpu" "19700101_120000" "1000030|busy=5|power=40.00"
    touch_segment_mtime "gpu" "19700101_120000" "1000030"
    analyze_gpu_power_anomaly "$freeze_ts"
    assert_eq "0" "$GPU_POWER_ANOMALY" "post-reboot samples must not count as pre-freeze"
    test_end
}

# ═══════════════════════════════════════════════════════════════════
#  ANALYZE_OOM
# ═══════════════════════════════════════════════════════════════════
test_analyze_oom_detected() {
    test_start "analyze_oom score=4 for OOM matches"
    source_deps
    reset_scores
    write_to_segment "dmesg" "19700101_120000" "D: [0] Out of memory: Killed process 1234 (firefox)"
    analyze_oom 1000000
    assert_eq 4 "$SCORE_OOM" "OOM match should set SCORE_OOM=4" || { test_end; return 1; }
    assert_not_empty "$OOM_EVIDENCE"
    test_end
}

test_analyze_oom_no_evidence() {
    test_start "analyze_oom score=0 with no OOM"
    source_deps
    reset_scores
    analyze_oom 1000000
    assert_eq 0 "$SCORE_OOM" "no OOM should leave SCORE_OOM=0" || { test_end; return 1; }
    assert_empty "$OOM_EVIDENCE"
    test_end
}

test_analyze_oom_killed_process() {
    test_start "analyze_oom detects Killed process pattern"
    source_deps
    reset_scores
    write_to_segment "dmesg" "19700101_120000" "D: [0] Killed process 5678 (chrome)"
    analyze_oom 1000000
    assert_eq 4 "$SCORE_OOM" "Killed process should trigger OOM score"
    test_end
}

# ═══════════════════════════════════════════════════════════════════
#  ANALYZE_NVME
# ═══════════════════════════════════════════════════════════════════
test_analyze_nvme_detected() {
    test_start "analyze_nvme score=3 for NVMe errors"
    source_deps
    reset_scores
    write_to_segment "dmesg" "19700101_120000" "D: [0] nvme nvme0: I/O error"
    analyze_nvme 1000000
    assert_eq 3 "$SCORE_NVME" "NVMe error should set SCORE_NVME=3" || { test_end; return 1; }
    assert_not_empty "$NVME_EVIDENCE"
    test_end
}

test_analyze_nvme_no_evidence() {
    test_start "analyze_nvme score=0 with no NVMe errors"
    source_deps
    reset_scores
    analyze_nvme 1000000
    assert_eq 0 "$SCORE_NVME" "no NVMe should leave SCORE_NVME=0" || { test_end; return 1; }
    assert_empty "$NVME_EVIDENCE"
    test_end
}

test_analyze_nvme_false_positive_fault() {
    test_start "analyze_nvme does not match default_ps_max_latency_us"
    source_deps
    reset_scores
    # This line should NOT match because "fault" requires word boundary
    write_to_segment "dmesg" "19700101_120000" "D: [0] nvme default_ps_max_latency_us"
    analyze_nvme 1000000
    assert_eq 0 "$SCORE_NVME" "should not match default_ps_max_latency_us"
    test_end
}

# ═══════════════════════════════════════════════════════════════════
#  ANALYZE_MEMORY_PRESSURE
# ═══════════════════════════════════════════════════════════════════
test_analyze_memory_pressure_high_psi() {
    test_start "analyze_memory_pressure score=3 for high PSI"
    source_deps
    reset_scores
    local freeze_ts=1000000
    write_to_segment "fast" "19700101_120000" "${freeze_ts}|psimf=95.0|swapf=500|oomd=0|gtemp=50|ctemp=45"
    analyze_memory_pressure "$freeze_ts"
    assert_eq 3 "$SCORE_MEM" "high PSI should set SCORE_MEM=3"
    test_end
}

test_analyze_memory_pressure_low_swap() {
    test_start "analyze_memory_pressure score=3 for low swap"
    source_deps
    reset_scores
    local freeze_ts=1000000
    write_to_segment "fast" "19700101_120000" "${freeze_ts}|psimf=10.0|swapf=50|oomd=0|gtemp=50|ctemp=45"
    analyze_memory_pressure "$freeze_ts"
    assert_eq 3 "$SCORE_MEM" "low swap should set SCORE_MEM=3"
    test_end
}

test_analyze_memory_pressure_no_pressure() {
    test_start "analyze_memory_pressure score=0 for normal values"
    source_deps
    reset_scores
    local freeze_ts=1000000
    write_to_segment "fast" "19700101_120000" "${freeze_ts}|psimf=10.0|swapf=500|oomd=0|gtemp=50|ctemp=45"
    analyze_memory_pressure "$freeze_ts"
    assert_eq 0 "$SCORE_MEM" "normal values should leave SCORE_MEM=0"
    test_end
}

# ═══════════════════════════════════════════════════════════════════
#  ANALYZE_THERMAL
# ═══════════════════════════════════════════════════════════════════
test_analyze_thermal_over_95() {
    test_start "analyze_thermal score=3 for GPU >95°C"
    source_deps
    reset_scores
    local freeze_ts=1000000
    write_to_segment "fast" "19700101_120000" "999990|psimf=10|swapf=500|oomd=0|gtemp=98.0|ctemp=70"
    analyze_thermal "$freeze_ts"
    assert_eq 3 "$SCORE_THERMAL" "GPU >95°C should set SCORE_THERMAL=3"
    test_end
}

test_analyze_thermal_normal() {
    test_start "analyze_thermal score=0 for normal temps"
    source_deps
    reset_scores
    local freeze_ts=1000000
    write_to_segment "fast" "19700101_120000" "999990|psimf=10|swapf=500|oomd=0|gtemp=65.0|ctemp=50"
    analyze_thermal "$freeze_ts"
    assert_eq 0 "$SCORE_THERMAL" "normal temps should leave SCORE_THERMAL=0"
    test_end
}

test_analyze_thermal_no_data() {
    test_start "analyze_thermal score=0 with no fast files"
    source_deps
    reset_scores
    analyze_thermal 1000000
    assert_eq 0 "$SCORE_THERMAL"
    test_end
}

# ═══════════════════════════════════════════════════════════════════
#  ANALYZE_PROCESS_TRIGGERS
# ═══════════════════════════════════════════════════════════════════
test_analyze_process_triggers_new_process() {
    test_start "analyze_process_triggers detects new process at top-3"
    source_deps
    reset_scores
    local freeze_ts=1000000
    # Early sample (age > 60): has pid 100
    write_to_segment "fast" "19700101_120000" "999920|psimf=10|swapf=500|oomd=0|gtemp=50|ctemp=45|xpss=1000|top3=100,bash,50000;200,Xorg,80000"
    # Late sample (age <= 60): pid 100 persisted, pid 300 is new
    write_to_segment "fast" "19700101_120000" "999950|psimf=10|swapf=500|oomd=0|gtemp=50|ctemp=45|xpss=1000|top3=100,bash,50000;300,newproc,90000"

    analyze_process_triggers "$freeze_ts"
    assert_not_empty "$PROCESS_TRIGGER" "should detect new process" || { test_end; return 1; }
    assert_contains "$PROCESS_TRIGGER" "newproc" "should mention newproc"
    test_end
}

test_analyze_process_triggers_xorg_jump() {
    test_start "analyze_process_triggers detects Xorg RSS jump >20000KB"
    source_deps
    reset_scores
    local freeze_ts=1000000
    write_to_segment "fast" "19700101_120000" "999920|psimf=10|swapf=500|oomd=0|gtemp=50|ctemp=45|xpss=10000|top3=100,bash,50000"
    write_to_segment "fast" "19700101_120000" "999950|psimf=10|swapf=500|oomd=0|gtemp=50|ctemp=45|xpss=40000|top3=100,bash,50000"

    analyze_process_triggers "$freeze_ts"
    assert_contains "$PROCESS_TRIGGER" "Xorg RSS jumped" "should detect Xorg RSS jump"
    test_end
}

test_analyze_process_triggers_no_triggers() {
    test_start "analyze_process_triggers empty for no changes"
    source_deps
    reset_scores
    local freeze_ts=1000000
    write_to_segment "fast" "19700101_120000" "999920|psimf=10|swapf=500|oomd=0|gtemp=50|ctemp=45|xpss=5000|top3=100,bash,50000;200,Xorg,60000"
    write_to_segment "fast" "19700101_120000" "999950|psimf=10|swapf=500|oomd=0|gtemp=50|ctemp=45|xpss=6000|top3=100,bash,50000;200,Xorg,60000"

    analyze_process_triggers "$freeze_ts"
    assert_empty "$PROCESS_TRIGGER" "no changes should leave trigger empty"
    test_end
}

# ═══════════════════════════════════════════════════════════════════
#  ANALYZE_LEAK
# ═══════════════════════════════════════════════════════════════════
test_analyze_leak_detected() {
    test_start "analyze_leak score=3 when PROCESS_TRIGGER has RSS growth"
    source_deps
    reset_scores
    PROCESS_TRIGGER="  RSS growth >20MB: firefox(+42MB RSS)"
    analyze_leak 1000000
    assert_eq 3 "$SCORE_LEAK" "RSS growth should set SCORE_LEAK=3"
    test_end
}

test_analyze_leak_no_trigger() {
    test_start "analyze_leak score=0 when no RSS growth"
    source_deps
    reset_scores
    PROCESS_TRIGGER="  Processes newly at top-3 RSS in last 60s: chrome(pid=123)"
    analyze_leak 1000000
    assert_eq 0 "$SCORE_LEAK" "no RSS growth should leave SCORE_LEAK=0"
    test_end
}

test_analyze_leak_empty_trigger() {
    test_start "analyze_leak score=0 when PROCESS_TRIGGER empty"
    source_deps
    reset_scores
    PROCESS_TRIGGER=""
    analyze_leak 1000000
    assert_eq 0 "$SCORE_LEAK"
    test_end
}

# ═══════════════════════════════════════════════════════════════════
#  ANALYZE_KERNEL_FAULTS
# ═══════════════════════════════════════════════════════════════════
test_analyze_kernel_faults_gpf() {
    test_start "analyze_kernel_faults score=4 for general protection fault"
    source_deps
    reset_scores
    write_to_segment "dmesg" "19700101_120000" "D: [0] general protection fault, probably for non-canonical address"
    analyze_kernel_faults 1000000
    assert_eq 4 "$SCORE_KERNEL" "GPF should set SCORE_KERNEL=4" || { test_end; return 1; }
    assert_not_empty "$KERNEL_EVIDENCE"
    test_end
}

test_analyze_kernel_faults_soft_lockup() {
    test_start "analyze_kernel_faults score=4 when BUG: with soft lockup"
    source_deps
    reset_scores
    # "BUG:" takes precedence over "soft lockup" in the scoring logic
    write_to_segment "dmesg" "19700101_120000" "D: [0] watchdog: BUG: soft lockup - CPU#0 stuck for 22s!"
    analyze_kernel_faults 1000000
    assert_eq 4 "$SCORE_KERNEL" "BUG: with soft lockup should set SCORE_KERNEL=4"
    test_end
}

test_analyze_kernel_faults_mce() {
    test_start "analyze_kernel_faults score=4 for machine check"
    source_deps
    reset_scores
    write_to_segment "dmesg" "19700101_120000" "D: [0] mce: [Hardware Error]: Machine check events logged"
    analyze_kernel_faults 1000000
    assert_eq 4 "$SCORE_KERNEL" "MCE should set SCORE_KERNEL=4"
    test_end
}

test_analyze_kernel_faults_no_match() {
    test_start "analyze_kernel_faults score=0 with no faults"
    source_deps
    reset_scores
    write_to_segment "dmesg" "19700101_120000" "D: [0] normal kernel message"
    analyze_kernel_faults 1000000
    assert_eq 0 "$SCORE_KERNEL" "no kernel fault should leave SCORE_KERNEL=0"
    test_end
}

test_analyze_kernel_faults_filters_mce_in_kernel() {
    test_start "analyze_kernel_faults filters MCE: In-kernel noise"
    source_deps
    reset_scores
    write_to_segment "dmesg" "19700101_120000" "D: [0] MCE: In-kernel MCE recovery event"
    write_to_segment "dmesg" "19700101_120000" "D: [1] machine check: real error"
    analyze_kernel_faults 1000000
    assert_eq 4 "$SCORE_KERNEL" "should still detect real MCE" || { test_end; return 1; }
    assert_not_contains "$KERNEL_EVIDENCE" "In-kernel" "should filter In-kernel line"
    test_end
}

# ═══════════════════════════════════════════════════════════════════
#  ANALYZE_PSTORE
# ═══════════════════════════════════════════════════════════════════
test_analyze_pstore_no_files() {
    test_start "analyze_pstore returns empty when no pstore records"
    source_deps
    reset_scores
    analyze_pstore 1000000
    assert_empty "$PSTORE_INFO" "no pstore files should return empty" || { test_end; return 1; }
    assert_eq 0 "$SCORE_KERNEL" "SCORE_KERNEL should remain unchanged"
    test_end
}

test_analyze_pstore_elevates_score() {
    test_start "analyze_pstore elevates SCORE_KERNEL when records exist"
    source_deps
    reset_scores
    local freeze_ts=1000000
    local fake_pstore="$TEST_DIR/fake_pstore"
    mkdir -p "$fake_pstore"
    echo "panic data" > "$fake_pstore/dmesg-ramoops-0"
    touch -d "@$((freeze_ts + 100))" "$fake_pstore/dmesg-ramoops-0"
    FD_PSTORE_DIRS="$fake_pstore"
    analyze_pstore "$freeze_ts"
    assert_eq 3 "$SCORE_KERNEL" "record in window raises SCORE_KERNEL" || { test_end; return 1; }
    assert_contains "$PSTORE_INFO" "dmesg-ramoops-0" "record listed"
    test_end
}

test_analyze_pstore_ignores_records_outside_window() {
    test_start "analyze_pstore ignores records far from the freeze"
    source_deps
    reset_scores
    local freeze_ts=1000000
    local fake_pstore="$TEST_DIR/fake_pstore"
    mkdir -p "$fake_pstore"
    echo "old" > "$fake_pstore/dmesg-ramoops-0"
    touch -d "@$((freeze_ts - 10 * 86400))" "$fake_pstore/dmesg-ramoops-0"
    FD_PSTORE_DIRS="$fake_pstore"
    analyze_pstore "$freeze_ts"
    assert_eq 0 "$SCORE_KERNEL" && assert_empty "$PSTORE_INFO"
    test_end
}

test_analyze_pstore_reads_crash_bundle_copy() {
    test_start "analyze_pstore scans pstore copies inside the session's crash bundle"
    source_deps
    reset_scores
    local freeze_ts=1000000 sid="bootx_999000"
    FD_PSTORE_DIRS="$TEST_DIR/nonexistent"
    FD_ARCHIVE="$TEST_DIR/archive"
    ANALYZE_SESSION="$sid"
    local rec="$FD_ARCHIVE/crash_${sid}_20260101/pstore.AbCdEf/copy-pstore-x"
    mkdir -p "$rec"
    printf 'Kernel panic - not syncing: Fatal exception\n' > "$rec/dmesg-efi-1"
    touch -d "@$((freeze_ts + 5))" "$rec/dmesg-efi-1"
    analyze_pstore "$freeze_ts"
    assert_eq 4 "$SCORE_KERNEL" "panic text in bundle copy is HIGH" || { test_end; return 1; }
    assert_contains "$KERNEL_EVIDENCE" "Kernel panic"
    test_end
}

# Writes one synthetic pstore part: <dir> <epoch> <part> <dump> <kind> <text>
pstore_part() {
    local f
    f="$1/$(printf 'dmesg-efi_pstore-%s%02d%03d' "$2" "$3" "$4")"
    mkdir -p "$1"
    printf '%s#%s Part%s\n%s' "$5" "$4" "$3" "$6" > "$f"
    touch -d "@$2" "$f"
}

test_analyze_pstore_split_dump_listed_once() {
    test_start "analyze_pstore joins split parts (high part first), lists live+bundle once, HIGH"
    source_deps
    reset_scores
    local ts=1000000000 sid="boots_999999000" root d rc=0
    FD_PSTORE_DIRS="$TEST_DIR/live"
    FD_ARCHIVE="$TEST_DIR/archive"
    ANALYZE_SESSION="$sid"
    for root in "$TEST_DIR/live" "$FD_ARCHIVE/crash_${sid}_x/pstore.y/copy-systemd-pstore"; do
        # one dump over two directories; the panic line is cut across parts
        pstore_part "$root/$ts/001" "$ts" 2 1 Panic \
            $'<4>[   10.000001] CPU: 0 PID: 1 Comm: synthproc\n<4>[   10.000002] RIP: 0010:0x0\n<0>[   10.000003] Kernel panic - not '
        pstore_part "$root/$((ts + 1))/001" "$((ts + 1))" 1 1 Panic \
            $'syncing: Fatal exception\n<4>[   10.000004] RIP: 0010:0x0\n'
        echo "Panic#1 Part1" > "$root/$ts/001/dmesg.txt"
        touch -d "@$ts" "$root/$ts/001/dmesg.txt"
    done
    KERNEL_EVIDENCE="journal line"
    analyze_pstore "$ts"
    assert_eq 4 "$SCORE_KERNEL" "decisive lines are HIGH" || rc=1
    assert_eq 1 "$(printf '%s' "$PSTORE_INFO" | grep -c .)" "one dump, listed once" || rc=1
    assert_contains "$PSTORE_INFO" "Panic#1  (2 file(s)" || rc=1
    assert_contains "$KERNEL_EVIDENCE" "Kernel panic - not syncing: Fatal exception" "parts rejoined in order" || rc=1
    assert_contains "$KERNEL_EVIDENCE" "Comm: synthproc" || rc=1
    assert_eq 1 "$(printf '%s\n' "$KERNEL_EVIDENCE" | grep -c 'RIP: 0010:0x0')" "repeats collapsed" || rc=1
    assert_eq "journal line" "${KERNEL_EVIDENCE##*$'\n'}" "pstore evidence comes first" || rc=1
    test_end
    return $rc
}

test_analyze_pstore_separate_crashes_not_spliced() {
    test_start "analyze_pstore keeps same-header dumps of two crashes apart"
    source_deps
    reset_scores
    local ts=1000000000
    FD_PSTORE_DIRS="$TEST_DIR/live"
    ANALYZE_SESSION=""
    pstore_part "$TEST_DIR/live/a" "$ts" 1 1 Oops $'BUG: synthetic first\n'
    pstore_part "$TEST_DIR/live/b" "$((ts + 600))" 1 1 Oops $'BUG: synthetic second\n'
    analyze_pstore "$ts"
    assert_eq 2 "$(printf '%s' "$PSTORE_INFO" | grep -c .)" || { test_end; return 1; }
    assert_contains "$KERNEL_EVIDENCE" "synthetic second"
    test_end
}

test_reset_reason_info_reads_bundle() {
    test_start "reset_reason_info prints the hardware reset reason saved in the crash bundle"
    source_deps
    FD_ARCHIVE="$TEST_DIR/archive"
    ANALYZE_SESSION="bootr_999000"
    assert_empty "$(reset_reason_info)" "no bundle, no output" || { test_end; return 1; }
    local b="$FD_ARCHIVE/crash_${ANALYZE_SESSION}_20260101"
    mkdir -p "$b"
    echo "2026-12-06T19:17:02+0100 host kernel: x86/amd: Previous system reset reason [0x00800800]: internal CPU shutdown event occurred" > "$b/reset-reason.txt"
    assert_eq "[0x00800800]: internal CPU shutdown event occurred" "$(reset_reason_info)"
    test_end
}

# ═══════════════════════════════════════════════════════════════════
#  ANALYZE_CPU_FREQ
# ═══════════════════════════════════════════════════════════════════
test_analyze_cpu_freq_with_data() {
    test_start "analyze_cpu_freq parses cpu stream fields"
    source_deps
    reset_scores
    local freeze_ts=1000000
    write_to_segment "cpu" "19700101_120000" "999990|fmax=4200|nhi=2|boost=1|taint=0"
    write_to_segment "cpu" "19700101_120000" "999995|fmax=4300|nhi=3|boost=1|taint=0"

    analyze_cpu_freq "$freeze_ts"
    assert_not_empty "$CPU_FREQ_INFO" "should produce cpu freq info" || { test_end; return 1; }
    assert_contains "$CPU_FREQ_INFO" "4300" "should have max freq 4300" || { test_end; return 1; }
    assert_contains "$CPU_FREQ_INFO" "samples=2" "should report 2 samples"
    test_end
}

test_analyze_mce_next_boot() {
    test_start "analyze_mce_next_boot: absent=not checked, empty=none, real lines raise score (raise-only), corrected caps at 3"
    source_deps
    reset_scores
    FD_ARCHIVE="$TEST_DIR/archive"; ANALYZE_SESSION="bootm_1"
    local b="$FD_ARCHIVE/crash_${ANALYZE_SESSION}_20260101" rc=0
    mkdir -p "$b"
    analyze_mce_next_boot
    assert_eq "" "$MCE_NEXT_BOOT" "absent file" || rc=1
    : > "$b/mce-next-boot.txt"
    analyze_mce_next_boot
    assert_eq "none" "$MCE_NEXT_BOOT" "empty file" || rc=1
    assert_eq 0 "$SCORE_KERNEL" "clean leaves score" || rc=1
    echo "kernel: EDAC MC0: 1 CE on mc#0csrow#1channel#0" > "$b/mce-next-boot.txt"
    analyze_mce_next_boot
    assert_eq 3 "$SCORE_KERNEL" "corrected only caps at 3" || rc=1
    echo "kernel: mce: [Hardware Error]: CPU 3: Machine Check: 0 Bank 5" > "$b/mce-next-boot.txt"
    analyze_mce_next_boot
    assert_eq 4 "$SCORE_KERNEL" "real machine check raises to 4" || rc=1
    assert_contains "$KERNEL_EVIDENCE" "[next-boot machine check]" "evidence appended" || rc=1
    SCORE_KERNEL=5
    analyze_mce_next_boot
    assert_eq 5 "$SCORE_KERNEL" "never lowers" || rc=1
    [ "$rc" -eq 0 ]
    test_end
}

test_analyze_cpu_freq_idle_share_and_missing_deep() {
    test_start "analyze_cpu_freq: deep idle share, skips resume gaps, flags missing deep states"
    source_deps
    reset_scores
    local rc=0 freeze_ts=1000000
    write_to_segment "cpu" "19700101_120000" "999990|fmax=4200|nhi=2|boost=1|taint=0|dt=2.00|idle=POLL:1/100,C1:1/100,C2:1/200,C3:1/600"
    write_to_segment "cpu" "19700101_120000" "999995|fmax=4200|nhi=2|boost=1|taint=0|dt=900.00|idle=C3:1/99999999"
    analyze_cpu_freq "$freeze_ts"
    assert_contains "$CPU_FREQ_INFO" "80% of idle time" "share; resume gap ignored" || rc=1
    reset_scores
    rm -f "$FD_LOGS"/cpu_*.log
    write_to_segment "cpu" "19700101_120000" "999990|fmax=4200|nhi=2|boost=1|taint=0|dt=2.00|idle=POLL:1/100,C1:1/100"
    analyze_cpu_freq "$freeze_ts"
    assert_contains "$CPU_FREQ_INFO" "not present" "deep states missing" || rc=1
    reset_scores
    rm -f "$FD_LOGS"/cpu_*.log
    write_to_segment "cpu" "19700101_120000" "999990|fmax=4200|nhi=2|boost=1|taint=0"
    analyze_cpu_freq "$freeze_ts"
    assert_not_contains "$CPU_FREQ_INFO" "idle" "old lines tolerated" || rc=1
    [ "$rc" -eq 0 ]
    test_end
}

test_analyze_power() {
    test_start "analyze_power: source change, min voltage, discharge power only while discharging"
    source_deps
    reset_scores
    local rc=0 freeze_ts=1000000
    write_to_segment "fast" "19700101_120000" "999980|psic=0|ac=1|bat=Not_charging|cap=76|vbat_mv=12100|pbat_mw=0|usb0=0,C|usb1=1,PD|top3=a"
    write_to_segment "fast" "19700101_120000" "999990|psic=0|ac=0|bat=Discharging|cap=76|vbat_mv=11800|pbat_mw=25000|usb0=0,C|usb1=0,C|top3=a"
    analyze_power "$freeze_ts"
    assert_contains "$POWER_INFO" "min battery 11800mV" || rc=1
    assert_contains "$POWER_INFO" "max discharge 25000mW" || rc=1
    assert_contains "$POWER_INFO" "power source changes" || rc=1
    assert_contains "$POWER_INFO" "ac=1 usb0:0,C usb1:1,PD -> ac=0 usb0:0,C usb1:0,C" || rc=1
    reset_scores; rm -f "$FD_LOGS"/fast_*.log
    write_to_segment "fast" "19700101_120000" "999990|psic=0|ac=1|bat=Not_charging|cap=76|vbat_mv=12100|pbat_mw=0|top3=a"
    analyze_power "$freeze_ts"
    assert_contains "$POWER_INFO" "discharge power n/a" || rc=1
    assert_contains "$POWER_INFO" "no power source change" || rc=1
    reset_scores; rm -f "$FD_LOGS"/fast_*.log
    write_to_segment "fast" "19700101_120000" "999990|psic=0|top3=a"
    analyze_power "$freeze_ts"
    assert_empty "$POWER_INFO" "old lines: no section" || rc=1
    [ "$rc" -eq 0 ]
    test_end
}

test_analyze_cpu_freq_no_data() {
    test_start "analyze_cpu_freq empty when no cpu files"
    source_deps
    reset_scores
    analyze_cpu_freq 1000000
    assert_empty "$CPU_FREQ_INFO"
    test_end
}

test_analyze_cpu_freq_ignores_out_of_window() {
    test_start "analyze_cpu_freq ignores lines outside 120s window"
    source_deps
    reset_scores
    local freeze_ts=1000000
    write_to_segment "cpu" "19700101_120000" "999800|fmax=4000|nhi=1|boost=1|taint=0"
    write_to_segment "cpu" "19700101_120000" "999950|fmax=4200|nhi=2|boost=1|taint=0"

    analyze_cpu_freq "$freeze_ts"
    # 999800 is 200s before freeze_ts → outside 120s window, should be excluded
    # 999950 is 50s before freeze_ts → inside 120s window
    assert_not_empty "$CPU_FREQ_INFO" || { test_end; return 1; }
    assert_contains "$CPU_FREQ_INFO" "4200" "should only include in-window data" || { test_end; return 1; }
    assert_not_contains "$CPU_FREQ_INFO" "4000" "should exclude out-of-window data"
    test_end
}

# ═══════════════════════════════════════════════════════════════════
#  LOAD_CONTEXT
# ═══════════════════════════════════════════════════════════════════
test_load_context_with_session() {
    test_start "load_context loads session context file"
    source_deps
    reset_scores
    ANALYZE_SESSION="testsession_12345"
    create_context_file "testsession_12345"

    load_context
    assert_not_empty "$CONTEXT_INFO" "should load context" || { test_end; return 1; }
    assert_contains "$CONTEXT_INFO" "Linux" "should contain kernel version" || { test_end; return 1; }
    assert_contains "$CONTEXT_INFO" "cmdline" "should contain cmdline"
    test_end
}

test_load_context_no_session_fallback_latest() {
    test_start "load_context falls back to latest context file"
    source_deps
    reset_scores
    ANALYZE_SESSION=""
    create_context_file "other_999"
    create_context_file "latest_888"

    load_context
    assert_not_empty "$CONTEXT_INFO" "should load latest context file"
    test_end
}

test_load_context_no_files() {
    test_start "load_context empty when no context files"
    source_deps
    reset_scores
    ANALYZE_SESSION=""
    load_context
    assert_empty "$CONTEXT_INFO"
    test_end
}

# ═══════════════════════════════════════════════════════════════════
#  ARGUMENT PARSING
# ═══════════════════════════════════════════════════════════════════
test_arg_parse_session() {
    test_start "parse_args --session sets ANALYZE_SESSION"
    source_deps
    parse_args --session "test_12345"
    assert_eq "test_12345" "$ANALYZE_SESSION"
    test_end
}

test_arg_parse_boot() {
    test_start "parse_args --boot sets ANALYZE_BOOT"
    source_deps
    parse_args --boot "abc-boot"
    assert_eq "abc-boot" "$ANALYZE_BOOT"
    test_end
}

test_arg_parse_current() {
    test_start "parse_args --current sets ANALYZE_CURRENT"
    source_deps
    parse_args --current
    assert_eq "true" "$ANALYZE_CURRENT"
    test_end
}

test_arg_parse_quick() {
    test_start "parse_args --quick sets QUICK_MODE and disables interactive"
    source_deps
    INTERACTIVE_MODE=true
    parse_args --quick
    assert_eq "true" "$QUICK_MODE" || { test_end; return 1; }
    assert_eq "false" "$INTERACTIVE_MODE"
    test_end
}

test_arg_parse_gpu_only() {
    test_start "parse_args --gpu-only sets GPU_ONLY"
    source_deps
    parse_args --gpu-only
    assert_eq "true" "$GPU_ONLY"
    test_end
}

test_arg_parse_memory_only() {
    test_start "parse_args --memory-only sets MEMORY_ONLY"
    source_deps
    parse_args --memory-only
    assert_eq "true" "$MEMORY_ONLY"
    test_end
}

test_arg_parse_output() {
    test_start "parse_args --output sets OUTPUT_FILE"
    source_deps
    parse_args --output /tmp/some.txt
    assert_eq "/tmp/some.txt" "$OUTPUT_FILE"
    test_end
}

test_arg_parse_interactive() {
    test_start "parse_args --interactive sets INTERACTIVE_MODE"
    source_deps
    parse_args --interactive
    assert_eq "true" "$INTERACTIVE_MODE"
    test_end
}

test_arg_parse_unknown_exits() {
    test_start "parse_args unknown option exits 1"
    source_deps
    local rc=0
    ( parse_args --unknown-flag ) >/dev/null 2>&1 || rc=$?
    assert_eq 1 "$rc" "unknown option should exit 1"
    test_end
}

test_arg_parse_value_missing_exits() {
    test_start "parse_args rejects a missing or flag-looking value"
    source_deps
    local rc=0
    ( parse_args --session ) >/dev/null 2>&1 || rc=$?
    assert_eq 1 "$rc" "--session without value" || { test_end; return 1; }
    rc=0
    ( parse_args --session --current ) >/dev/null 2>&1 || rc=$?
    assert_eq 1 "$rc" "--session must not swallow --current" || { test_end; return 1; }
    rc=0
    ( parse_args --output ) >/dev/null 2>&1 || rc=$?
    assert_eq 1 "$rc" "--output without value"
    test_end
}

test_arg_parse_combined() {
    test_start "parse_args combined --session --gpu-only --quick"
    source_deps
    parse_args --session "test_999" --gpu-only --quick
    assert_eq "test_999" "$ANALYZE_SESSION" || { test_end; return 1; }
    assert_eq "true" "$GPU_ONLY" || { test_end; return 1; }
    assert_eq "true" "$QUICK_MODE"
    test_end
}

# ═══════════════════════════════════════════════════════════════════
#  RUN — continued below (test function appended after original EOF)
# ═══════════════════════════════════════════════════════════════════

# ═══════════════════════════════════════════════════════════════════
#  GENERATE REPORT — FULL INTEGRATION
# ═══════════════════════════════════════════════════════════════════
test_generate_report_basic() {
    test_start "generate_report produces full report with all sections"
    source_deps
    reset_scores

    local freeze_ts=1000000
    local session_start=$((freeze_ts - 120))
    local boot="$CURRENT_BOOT"
    local sid="${boot}_${session_start}"

    ANALYZE_SESSION="$sid"
    ANALYZE_BOOT="$boot"
    GPU_ONLY=false
    MEMORY_ONLY=false

    # Context file
    create_context_file "$sid"

    # Session file with crashed status and detected_at within cutoff
    detected_at="2001-09-09T01:48:40+00:00"
    create_session_file "$sid" "$boot" "crashed" "2001-09-09T01:46:40+00:00"
    detected_at=""

    # Heartbeat with gap (for freeze time detection path)
    create_segment "heartbeat" "19700101_120000"
    write_to_segment "heartbeat" "19700101_120000" "$((freeze_ts - 10)) beat 1"
    write_to_segment "heartbeat" "19700101_120000" "$((freeze_ts - 5)) beat 2"
    write_to_segment "heartbeat" "19700101_120000" "${freeze_ts} beat 3"
    touch_segment_mtime "heartbeat" "19700101_120000" "$((session_start - 600))"

    # Fast stream — thermal above threshold + memory pressure
    create_segment "fast" "19700101_120000"
    write_to_segment "fast" "19700101_120000" "$((freeze_ts - 60))|psimf=95.0|swapf=50|oomd=0|gtemp=98.0|ctemp=70|xpss=1000|top3=100,bash,50000"
    write_to_segment "fast" "19700101_120000" "$((freeze_ts - 10))|psimf=10.0|swapf=500|oomd=0|gtemp=65.0|ctemp=50|xpss=1000"

    # GPU stream with power data
    create_segment "gpu" "19700101_120000"
    write_to_segment "gpu" "19700101_120000" "$((freeze_ts - 10))|busy=10|power=50|vram=4096|temp=65"

    # CPU stream
    create_segment "cpu" "19700101_120000"
    write_to_segment "cpu" "19700101_120000" "$((freeze_ts - 10))|fmax=4200|nhi=2|boost=1|taint=0"

    # Dmesg — GPU, OOM, NVMe, kernel evidence
    create_segment "dmesg" "19700101_120000"
    write_to_segment "dmesg" "19700101_120000" "D: [0] amdgpu ring timeout on ring 0"
    write_to_segment "dmesg" "19700101_120000" "D: [1] amdgpu fence timeout"
    write_to_segment "dmesg" "19700101_120000" "D: [2] amdgpu GPU fault"
    write_to_segment "dmesg" "19700101_120000" "D: [3] Out of memory: Killed process 1234 (firefox)"
    write_to_segment "dmesg" "19700101_120000" "D: [4] nvme nvme0: I/O error"
    write_to_segment "dmesg" "19700101_120000" "D: [5] general protection fault"

    local report_file="$TEST_DIR/report.txt"
    generate_report "$freeze_ts" "$report_file"

    assert_file_exists "$report_file" "report file should exist" || { test_end; return 1; }

    local content
    content=$(cat "$report_file")

    # Header and metadata
    assert_contains "$content" "FREEZE DIAGNOSIS REPORT" "should have report header" || { test_end; return 1; }
    assert_contains "$content" "Session: $sid" "should contain session ID" || { test_end; return 1; }
    assert_contains "$content" "Freeze at:" "should contain freeze timestamp" || { test_end; return 1; }

    # Category sections
    assert_contains "$content" "GPU HANG" "should have GPU section" || { test_end; return 1; }
    assert_contains "$content" "OOM" "should have OOM section" || { test_end; return 1; }
    assert_contains "$content" "NVMe" "should have NVMe section" || { test_end; return 1; }
    assert_contains "$content" "MEMORY PRESSURE" "should have MEMORY section" || { test_end; return 1; }
    assert_contains "$content" "THERMAL" "should have THERMAL section" || { test_end; return 1; }
    assert_contains "$content" "KERNEL FAULT" "should have KERNEL section" || { test_end; return 1; }
    assert_contains "$content" "PROCESS LEAK" "should have LEAK section" || { test_end; return 1; }

    # CPU freq posture
    assert_contains "$content" "CPU FREQ BEFORE FREEZE" "should have CPU section" || { test_end; return 1; }

    # Context
    assert_contains "$content" "SESSION CONTEXT" "should have context section" || { test_end; return 1; }
    assert_contains "$content" "Linux version 6.2.0-arch" "should contain kernel version" || { test_end; return 1; }

    # Raw log excerpts
    assert_contains "$content" "RAW LOG EXCERPTS" "should have raw excerpts" || { test_end; return 1; }
    assert_contains "$content" "--- heartbeat ---" "should include heartbeat stream" || { test_end; return 1; }
    assert_contains "$content" "--- dmesg ---" "should include dmesg stream" || { test_end; return 1; }

    # Severity indicators
    assert_contains "$content" "HIGH" "should have HIGH severity" || { test_end; return 1; }
    assert_contains "$content" "MEDIUM" "should have MEDIUM severity" || { test_end; return 1; }

    test_end
}

# ═══════════════════════════════════════════════════════════════════
#  INTERACTIVE MENU
# ═══════════════════════════════════════════════════════════════════
test_interactive_menu_quit() {
    test_start "interactive menu q exits with Goodbye"
    local output
    output=$(echo "q" | timeout 5 bash "$(dirname "$0")/../diag-analyze.sh" 2>&1 || true)
    assert_contains "$output" "Goodbye" "should print Goodbye message"
    test_end
}

test_interactive_menu_invalid() {
    test_start "interactive menu invalid choice shows error"
    local output
    output=$(printf 'invalid\n\nq\n' | timeout 5 bash "$(dirname "$0")/../diag-analyze.sh" 2>&1 || true)
    assert_contains "$output" "Invalid choice" "should show invalid choice message"
    test_end
}

test_interactive_menu_option6() {
    test_start "interactive menu option 6 generates full report"
    source_deps
    reset_scores

    # Create heartbeat files so find_freeze_time works
    create_segment "heartbeat" "19700101_120000"
    write_to_segment "heartbeat" "19700101_120000" "999950 beat 1"
    write_to_segment "heartbeat" "19700101_120000" "999995 beat 2"

    # Create context so report is richer
    create_context_file "${CURRENT_BOOT}_999000"

    local output
    output=$(printf '6\nq\n' | timeout 5 bash "$(dirname "$0")/../diag-analyze.sh" 2>&1 || true)
    assert_contains "$output" "FREEZE DIAGNOSIS REPORT" "option 6 should generate report"
    test_end
}

# ═══════════════════════════════════════════════════════════════════
#  NON-INTERACTIVE MAIN EXECUTION
# ═══════════════════════════════════════════════════════════════════
test_main_execution_with_session() {
    test_start "main execution --session generates report"
    source_deps
    reset_scores

    local session_start=1000000
    local boot="$CURRENT_BOOT"
    local sid="${boot}_${session_start}"

    # Create heartbeat with gap so freeze time is detected
    create_segment "heartbeat" "19700101_120000"
    write_to_segment "heartbeat" "19700101_120000" "$((session_start - 5)) beat 1"
    write_to_segment "heartbeat" "19700101_120000" "$((session_start + 0)) beat 2"
    write_to_segment "heartbeat" "19700101_120000" "$((session_start + 10)) beat 3"
    touch_segment_mtime "heartbeat" "19700101_120000" "$session_start"

    # Crashed session file with detected_at beyond cutoff+120
    local started="2001-09-09T01:46:40+00:00"
    local detected="2001-09-09T01:50:00+00:00"
    create_crashed_session_file "$sid" "$boot" "$started" "$detected"

    # Context file
    create_context_file "$sid"

    local output
    output=$(timeout 10 bash "$(dirname "$0")/../diag-analyze.sh" --session "$sid" 2>&1 || true)
    assert_contains "$output" "FREEZE DIAGNOSIS REPORT" "should generate report for session" || { test_end; return 1; }
    assert_contains "$output" "Session: $sid" "should show session ID" || { test_end; return 1; }
    assert_contains "$output" "SESSION CONTEXT" "should include context info"
    test_end
}

test_main_execution_nonexistent_session() {
    test_start "main execution --session nonexistent shows error"
    local output
    output=$(bash "$(dirname "$0")/../diag-analyze.sh" --session "nonexistent_12345" 2>&1 || true)
    assert_contains "$output" "No heartbeat logs found" "should print error message"
    test_end
}

# ═══════════════════════════════════════════════════════════════════
#  ANALYZE_PROCESS_TRIGGERS — WATCHDOG RSS GROWTH
# ═══════════════════════════════════════════════════════════════════
test_analyze_process_triggers_watchdog_rss_growth() {
    test_start "analyze_process_triggers detects RSS growth from watchdog"
    source_deps
    reset_scores

    local freeze_ts=1000000

    # Early watchdog sample (age > 150): pid 1001 RSS=100 (100MB)
    create_segment "watchdog" "19700101_120000"
    write_to_segment "watchdog" "19700101_120000" "$((freeze_ts - 200))|pid=1001|rss=100|target=firefox|fd=30|vsz=2000000"
    # Late watchdog sample (age <= 150): pid 1001 RSS=150 (150MB) — delta 50MB > 20MB
    write_to_segment "watchdog" "19700101_120000" "$((freeze_ts - 100))|pid=1001|rss=150|target=firefox|fd=30|vsz=2000000"

    analyze_process_triggers "$freeze_ts"

    assert_not_empty "$PROCESS_TRIGGER" "should detect RSS growth" || { test_end; return 1; }
    assert_contains "$PROCESS_TRIGGER" "RSS growth" "should mention RSS growth" || { test_end; return 1; }
    assert_contains "$PROCESS_TRIGGER" "firefox" "should name the target process" || { test_end; return 1; }
    assert_contains "$PROCESS_TRIGGER" "+50MB" "should show correct delta"

    test_end
}

# ═══════════════════════════════════════════════════════════════════
#  ANALYZE_KERNEL_FAULTS — JOURNAL FALLBACK
# ═══════════════════════════════════════════════════════════════════
test_analyze_kernel_faults_with_journal() {
    test_start "analyze_kernel_faults reads the journal of the analysed boot (-b -1)"
    source_deps
    ANALYZE_BOOT="aaaaaaaabbbbbbbbccccccccdddddddd"
    CURRENT_BOOT="11111111222222223333333344444444"
    local freeze_ts=1000000
    local cmds_file="$_TEST_DIR/sudo_cmds"

    sudo() {
        echo "$*" >> "$cmds_file"
        case "$*" in
            "-n /usr/bin/journalctl --list-boots --no-pager")
                echo "-1 aaaaaaaabbbbbbbbccccccccdddddddd Thu 1970-01-12 00:00:00 UTC—Thu 1970-01-12 13:46:40 UTC"
                echo " 0 11111111222222223333333344444444 Thu 1970-01-12 13:50:00 UTC—Thu 1970-01-12 14:00:00 UTC"
                return 0 ;;
            "-n /usr/bin/journalctl -b -1 -o short-precise --no-pager")
                echo "Jan 12 13:45:00.000001 host kernel: BUG: soft lockup - CPU#0 stuck"
                echo "Jan 12 13:46:39.000002 host kernel: general protection fault, probably for non-canonical address"
                echo "Jan 12 13:46:00.000003 host whoopsie[123]: debug: Oops sent"
                return 0 ;;
        esac
        return 1
    }

    analyze_kernel_faults "$freeze_ts"

    assert_contains "$KERNEL_EVIDENCE" "[journal]" "should have journal marker" || { test_end; return 1; }
    assert_contains "$KERNEL_EVIDENCE" "BUG:" "should contain journal bug line" || { test_end; return 1; }
    assert_contains "$KERNEL_EVIDENCE" "general protection" "should contain GPF line" || { test_end; return 1; }
    assert_not_contains "$KERNEL_EVIDENCE" "whoopsie" "userspace lines are not kernel faults" || { test_end; return 1; }
    assert_eq 4 "$SCORE_KERNEL" "GPF should set SCORE_KERNEL=4" || { test_end; return 1; }
    assert_not_contains "$(cat "$cmds_file")" "-n true" "must probe with the real command, not sudo -n true"
    test_end
}

test_analyze_kernel_faults_current_boot_journal() {
    test_start "analyze_kernel_faults uses journalctl -k -b 0 for the current boot"
    source_deps
    CURRENT_BOOT="11111111222222223333333344444444"
    ANALYZE_BOOT="$CURRENT_BOOT"
    local freeze_ts
    freeze_ts=$(date -d "2026-06-12T10:00:00+00:00" +%s)
    sudo() {
        case "$*" in
            "-n /usr/bin/journalctl --list-boots --no-pager")
                echo " 0 11111111222222223333333344444444 x"; return 0 ;;
            "-n /usr/bin/journalctl -k -b 0 -o short-iso --no-pager")
                echo "2026-06-12T09:59:30+0000 host kernel: Oops: 0000 [#1] SMP"
                echo "2026-06-10T09:59:30+0000 host kernel: BUG: old unrelated oops"
                return 0 ;;
        esac
        return 1
    }
    analyze_kernel_faults "$freeze_ts"
    assert_contains "$KERNEL_EVIDENCE" "Oops: 0000" "recent line kept" || { test_end; return 1; }
    assert_not_contains "$KERNEL_EVIDENCE" "old unrelated" "line outside the window dropped"
    test_end
}

test_analyze_kernel_faults_no_userspace_false_positive() {
    test_start "kernel fault pattern is case-sensitive and kernel-anchored"
    source_deps
    local freeze_ts=1000000
    write_to_segment "dmesg" "19700101_120000" "D: [0] whoopsie.service: Deactivated successfully"
    write_to_segment "dmesg" "19700101_120000" "D: [1] debug: starting thing"
    write_to_segment "dmesg" "19700101_120000" "D: [2] Command line: BOOT_IMAGE=/vmlinuz BUG: nothing"
    analyze_kernel_faults "$freeze_ts"
    assert_eq 0 "$SCORE_KERNEL" "no kernel fault in these lines" || { test_end; return 1; }
    assert_empty "$KERNEL_EVIDENCE"
    test_end
}

test_analyze_kernel_faults_no_sudo_available() {
    test_start "analyze_kernel_faults copes with sudo failing"
    source_deps
    sudo() { return 1; }
    analyze_kernel_faults 1000000
    assert_eq 0 "$SCORE_KERNEL" "no evidence, no abort"
    test_end
}

# ═══════════════════════════════════════════════════════════════════
#  ANALYZE_GPU — JOURNAL FALLBACK
# ═══════════════════════════════════════════════════════════════════
test_analyze_gpu_journal_fallback() {
    test_start "analyze_gpu falls back to the kernel journal when dmesg is empty"
    source_deps
    CURRENT_BOOT="11111111222222223333333344444444"
    ANALYZE_BOOT="$CURRENT_BOOT"
    local freeze_ts
    freeze_ts=$(date -d "2026-06-12T10:00:00+00:00" +%s)
    sudo() {
        case "$*" in
            "-n /usr/bin/journalctl --list-boots --no-pager")
                echo " 0 11111111222222223333333344444444 x"; return 0 ;;
            "-n /usr/bin/journalctl -k -b 0 -o short-iso --no-pager")
                echo "2026-06-12T09:59:00+0000 host kernel: Command line: BOOT_IMAGE=/vmlinuz amdgpu.gpu_recovery=1"
                echo "2026-06-12T09:59:30+0000 host kernel: amdgpu 0000:03:00.0: amdgpu: ring gfx_0.0.0 timeout, signaled seq=1"
                echo "2026-06-12T09:59:31+0000 host kernel: amdgpu 0000:03:00.0: amdgpu: GPU reset(1) succeeded!"
                return 0 ;;
        esac
        return 1
    }
    analyze_gpu "$freeze_ts"

    assert_eq 3 "$SCORE_GPU" "two real lines -> MEDIUM (cmdline line must not count)" || { test_end; return 1; }
    assert_contains "$GPU_EVIDENCE" "ring gfx_0.0.0 timeout" || { test_end; return 1; }
    assert_not_contains "$GPU_EVIDENCE" "Command line" "gpu_recovery cmdline param is not a GPU event"
    test_end
}

test_analyze_gpu_cmdline_only_is_not_evidence() {
    test_start "analyze_gpu: kernel cmdline gpu_recovery param is not evidence"
    source_deps
    CURRENT_BOOT="11111111222222223333333344444444"
    ANALYZE_BOOT="$CURRENT_BOOT"
    sudo() {
        case "$*" in
            "-n /usr/bin/journalctl --list-boots --no-pager") echo " 0 11111111222222223333333344444444 x"; return 0 ;;
            "-n /usr/bin/journalctl -k -b 0 -o short-iso --no-pager")
                echo "$(date +%Y-%m-%dT%H:%M:%S%z) host kernel: Command line: amdgpu.gpu_recovery=1 amdgpu.lockup_timeout=10000"
                return 0 ;;
        esac
        return 1
    }
    analyze_gpu "$(date +%s)"
    assert_eq 0 "$SCORE_GPU"
    test_end
}

# ═══════════════════════════════════════════════════════════════════
#  REGRESSIONS: windows anchored to the freeze, swap, NVMe, ordering
# ═══════════════════════════════════════════════════════════════════
test_dmesg_evidence_anchored_to_freeze() {
    test_start "grep_dmesg drops lines far before or after the freeze"
    source_deps
    local freeze_ts
    freeze_ts=$(date -d "2026-06-12T10:00:00+00:00" +%s)
    write_to_segment "dmesg" "20260612_100000" "D: 2026-06-12T09:58:00,123456+00:00 Out of memory: Killed process 1 (a)"
    write_to_segment "dmesg" "20260612_100000" "D: 2026-06-12T11:30:00,000000+00:00 Out of memory: Killed process 2 (post-reboot)"
    write_to_segment "dmesg" "20260612_100000" "D: 2026-06-11T01:00:00,000000+00:00 Out of memory: Killed process 3 (ancient)"
    touch_segment_mtime "dmesg" "20260612_100000" "$((freeze_ts + 60))"
    local result
    result=$(grep_dmesg "Out of memory" "$freeze_ts")
    assert_contains "$result" "process 1" "pre-freeze line kept" || { test_end; return 1; }
    assert_not_contains "$result" "post-reboot" "post-freeze line dropped" || { test_end; return 1; }
    assert_not_contains "$result" "ancient" "line before the window dropped"
    test_end
}

test_analyze_oom_current_ignores_replayed_old_lines() {
    test_start "analyze_oom (live) ignores old ring-buffer replay"
    source_deps
    local now
    now=$(date +%s)
    write_to_segment "dmesg" "20260612_100000" "D: 2020-01-01T00:00:00,000000+00:00 Out of memory: Killed process 9 (old)"
    analyze_oom "$now"
    assert_eq 0 "$SCORE_OOM"
    test_end
}

test_analyze_memory_no_swap_machine() {
    test_start "analyze_memory_pressure: swapless machine (swapf=0) is not pressure"
    source_deps
    local freeze_ts=1000000 t
    for t in 999900 999950 999990; do
        write_to_segment "fast" "19700101_120000" "${t}|psimf=0.0|swapf=0|swapc=0|oomd=0|gtemp=50|ctemp=45"
    done
    touch_segment_mtime "fast" "19700101_120000" "$freeze_ts"
    analyze_memory_pressure "$freeze_ts"
    assert_eq 0 "$SCORE_MEM" "no swap configured -> no swap pressure"
    test_end
}

test_analyze_memory_swapt_zero() {
    test_start "analyze_memory_pressure honours swapt=0 and swapt>0"
    source_deps
    local freeze_ts=1000000
    write_to_segment "fast" "19700101_120000" "999990|psimf=0.0|swapf=0|swapt=0"
    touch_segment_mtime "fast" "19700101_120000" "$freeze_ts"
    analyze_memory_pressure "$freeze_ts"
    assert_eq 0 "$SCORE_MEM" "swapt=0 -> no swap" || { test_end; return 1; }
    write_to_segment "fast" "19700101_120000" "999995|psimf=0.0|swapf=10|swapt=8192"
    analyze_memory_pressure "$freeze_ts"
    assert_eq 3 "$SCORE_MEM" "swapt>0 and swapf low -> pressure"
    test_end
}

test_analyze_memory_ignores_post_freeze() {
    test_start "analyze_memory_pressure ignores post-freeze samples"
    source_deps
    local freeze_ts=1000000
    write_to_segment "fast" "19700101_120000" "1000050|psimf=95.0|swapf=500"
    touch_segment_mtime "fast" "19700101_120000" "1000050"
    analyze_memory_pressure "$freeze_ts"
    assert_eq 0 "$SCORE_MEM"
    test_end
}

test_analyze_thermal_cpu() {
    test_start "analyze_thermal flags CPU over 95C and names the sensor"
    source_deps
    local freeze_ts=1000000
    write_to_segment "fast" "19700101_120000" "999990|gtemp=50|ctemp=99.5"
    touch_segment_mtime "fast" "19700101_120000" "$freeze_ts"
    analyze_thermal "$freeze_ts"
    assert_eq 3 "$SCORE_THERMAL" || { test_end; return 1; }
    assert_contains "$THERMAL_INFO" "CPU 99"
    test_end
}

test_analyze_nvme_ignores_cmdline() {
    test_start "analyze_nvme ignores kernel command line parameters"
    source_deps
    write_to_segment "dmesg" "19700101_120000" "D: [0] Command line: BOOT_IMAGE=/vmlinuz nvme_core.default_ps_max_latency_us=0 amdgpu.lockup_timeout=10000"
    analyze_nvme 1000000
    assert_eq 0 "$SCORE_NVME"
    test_end
}

test_analyze_nvme_real_timeout() {
    test_start "analyze_nvme matches a real nvme timeout line"
    source_deps
    write_to_segment "dmesg" "19700101_120000" "D: [5] nvme nvme0: I/O 123 QID 4 timeout, aborting"
    analyze_nvme 1000000
    assert_eq 3 "$SCORE_NVME"
    test_end
}

test_analyze_cpu_freq_newest_taint_across_segments() {
    test_start "analyze_cpu_freq reports the newest taint across two segments"
    source_deps
    local freeze_ts=1000000
    write_to_segment "cpu" "19700101_110000" "999940|fmax=3000|nhi=1|boost=1|taint=0"
    write_to_segment "cpu" "19700101_120000" "999990|fmax=3000|nhi=1|boost=1|taint=4096"
    touch_segment_mtime "cpu" "19700101_110000" "999945"
    touch_segment_mtime "cpu" "19700101_120000" "$freeze_ts"
    analyze_cpu_freq "$freeze_ts"
    assert_contains "$CPU_FREQ_INFO" "tainted=4096"
    test_end
}

test_analyze_process_triggers_ignores_post_freeze() {
    test_start "analyze_process_triggers ignores post-reboot processes"
    source_deps
    local freeze_ts=1000000
    write_to_segment "fast" "19700101_120000" "999890|top3=100,old,5000;"
    write_to_segment "fast" "19700101_120000" "1000100|top3=777,newproc,9000;"
    touch_segment_mtime "fast" "19700101_120000" "1000100"
    analyze_process_triggers "$freeze_ts"
    assert_not_contains "$PROCESS_TRIGGER" "newproc" "post-freeze top-3 must not be reported"
    test_end
}

test_corrupt_segment_lines_do_not_abort() {
    test_start "torn/empty segment lines do not abort the analysis under set -eu"
    source_deps
    set -euo pipefail
    write_to_segment "fast" "19700101_120000" ""
    write_to_segment "fast" "19700101_120000" "17 x|psimf=1"
    write_to_segment "fast" "19700101_120000" "garbage"
    write_to_segment "fast" "19700101_120000" "999990|psimf=1.0|swapf=500|gtemp=40|ctemp=40|top3=1,a,1;"
    touch_segment_mtime "fast" "19700101_120000" 1000000
    analyze_memory_pressure 1000000
    analyze_thermal 1000000
    analyze_process_triggers 1000000
    set +euo pipefail
    test_end
}

test_reset_analysis_state() {
    test_start "reset_analysis_state clears every score and info global"
    source_deps
    SCORE_KERNEL=4; SCORE_MEM=3; KERNEL_EVIDENCE="x"; CPU_FREQ_INFO="y"; PSTORE_INFO="z"
    GPU_POWER_ANOMALY=9; THERMAL_INFO="t"; CONTEXT_INFO="c"
    reset_analysis_state
    assert_eq 0 "$SCORE_KERNEL" || { test_end; return 1; }
    assert_eq 0 "$SCORE_MEM" || { test_end; return 1; }
    assert_eq 0 "$GPU_POWER_ANOMALY" || { test_end; return 1; }
    assert_empty "$KERNEL_EVIDENCE$CPU_FREQ_INFO$PSTORE_INFO$THERMAL_INFO$CONTEXT_INFO"
    test_end
}

test_latest_crashed_session_picks_newest() {
    test_start "latest_crashed_session picks the highest epoch"
    source_deps
    create_crashed_session_file "zzzz_100" "b1" "2024-01-01T00:00:00+00:00" "2024-01-01T00:01:00+00:00"
    create_crashed_session_file "aaaa_300" "b2" "2024-01-02T00:00:00+00:00" "2024-01-02T00:01:00+00:00"
    create_crashed_session_file "mmmm_200" "b3" "2024-01-03T00:00:00+00:00" "2024-01-03T00:01:00+00:00"
    assert_eq "aaaa_300" "$(latest_crashed_session)"
    test_end
}

test_load_context_no_fallback_for_requested_session() {
    test_start "load_context does not show another session's context"
    source_deps
    create_context_file "othersession_999"
    ANALYZE_SESSION="wanted_111"
    load_context
    assert_empty "$CONTEXT_INFO" "other session's kernel/cmdline must not be shown" || { test_end; return 1; }
    assert_contains "$CONTEXT_NOTE" "no context snapshot"
    test_end
}

test_crash_bundle_segments_used_when_pruned() {
    test_start "segment_files falls back to the session's crash bundle"
    source_deps
    ANALYZE_SESSION="boot_1000"
    local b="$FD_ARCHIVE/crash_boot_1000_19700101_130000/segments"
    mkdir -p "$b"
    echo "D: x" > "$b/dmesg_19700101_120000.log"
    touch -d "@1000000" "$b/dmesg_19700101_120000.log"
    local result
    result=$(segment_files dmesg 1000000 300)
    assert_contains "$result" "crash_boot_1000"
    test_end
}

test_generate_report_sections_flags() {
    test_start "report: --memory-only keeps OOM, --gpu-only drops it, --quick drops excerpts"
    source_deps
    local freeze_ts=1000000 out="$_TEST_DIR/r.txt"
    write_to_segment "heartbeat" "19700101_120000" "${freeze_ts} HEARTBEAT 1"
    touch_segment_mtime "heartbeat" "19700101_120000" "$freeze_ts"
    sudo() { return 1; }

    MEMORY_ONLY=true; GPU_ONLY=false; QUICK_MODE=false
    generate_report "$freeze_ts" "$out"
    assert_contains "$(cat "$out")" "OOM (" "memory-only includes OOM" || { test_end; return 1; }
    assert_not_contains "$(cat "$out")" "GPU HANG" "memory-only hides GPU" || { test_end; return 1; }

    MEMORY_ONLY=false; GPU_ONLY=true
    generate_report "$freeze_ts" "$out"
    assert_not_contains "$(cat "$out")" "OOM (" "gpu-only hides OOM" || { test_end; return 1; }
    assert_contains "$(cat "$out")" "GPU HANG" || { test_end; return 1; }

    MEMORY_ONLY=false; GPU_ONLY=false; QUICK_MODE=true
    generate_report "$freeze_ts" "$out"
    assert_not_contains "$(cat "$out")" "RAW LOG EXCERPTS" "quick drops raw excerpts" || { test_end; return 1; }
    QUICK_MODE=false
    generate_report "$freeze_ts" "$out"
    assert_contains "$(cat "$out")" "RAW LOG EXCERPTS"
    test_end
}

test_cli_missing_option_value() {
    test_start "options needing a value report usage instead of 'unbound variable'"
    local out rc=0
    out=$(bash "$(dirname "$0")/../diag-analyze.sh" --session 2>&1) || rc=$?
    assert_eq 1 "$rc" || { test_end; return 1; }
    assert_contains "$out" "requires a value" || { test_end; return 1; }
    assert_not_contains "$out" "unbound variable"
    test_end
}

test_cli_boot_resolves_session() {
    test_start "--boot analyses that boot's session, not the current moment"
    local boot="testboot_for_cli" start=1000000 last=1000300
    local sid="${boot}_${start}"
    create_crashed_session_file "$sid" "$boot" "2024-01-01T00:00:00+00:00" "$(date -d "@1000400" --iso-8601=seconds)"
    mkdir -p "$FD_LOGS"
    echo "${last}.5 HEARTBEAT 3" > "$FD_LOGS/heartbeat_19700101_120000.log"
    touch -d "@$last" "$FD_LOGS/heartbeat_19700101_120000.log"
    # a newer heartbeat segment from "now" must not be picked
    echo "$(date +%s).1 HEARTBEAT 1" > "$FD_LOGS/heartbeat_20990101_120000.log"
    local out
    out=$(timeout 30 bash "$(dirname "$0")/../diag-analyze.sh" --boot "$boot" --quick 2>&1 </dev/null || true)
    assert_contains "$out" "Session: $sid" "boot resolved to its session" || { test_end; return 1; }
    assert_contains "$out" "$(date -d "@$last" +%Y-%m-%dT%H:%M)" "freeze time is the session's last heartbeat"
    test_end
}

test_dmesg_rcv_timestamp_preferred_and_stripped() {
    test_start "grep_dmesg uses @rcv= for time correlation and strips it"
    source_deps
    local freeze_ts
    freeze_ts=$(date -d "2026-06-12T10:00:00+00:00" +%s)
    # kernel stamp drifted (days old) but receive time is 1 minute before freeze
    write_to_segment "dmesg" "20260612_100000" "D: 2026-06-01T00:00:00,000000+00:00 Out of memory: Killed process 1 (a) @rcv=$((freeze_ts - 60)).123"
    write_to_segment "dmesg" "20260612_100000" "D: 2026-06-12T09:59:00,000000+00:00 Out of memory: Killed process 2 (b) @rcv=$((freeze_ts + 7200)).5"
    touch_segment_mtime "dmesg" "20260612_100000" "$((freeze_ts + 30))"
    local result
    result=$(grep_dmesg "Out of memory" "$freeze_ts")
    assert_contains "$result" "process 1" "rcv time inside window" || { test_end; return 1; }
    assert_not_contains "$result" "process 2" "rcv time after freeze" || { test_end; return 1; }
    assert_not_contains "$result" "@rcv=" "suffix stripped from evidence"
    test_end
}

# ═══════════════════════════════════════════════════════════════════
#  REGRESSIONS: final review (window-before-truncate, patterns, excerpts)
# ═══════════════════════════════════════════════════════════════════
test_grep_dmesg_window_before_tail() {
    test_start "grep_dmesg: later matches cannot push in-window evidence out"
    source_deps
    local freeze_ts=1000000 i
    write_to_segment "dmesg" "19700101_120000" "D: general protection fault early @rcv=$((freeze_ts - 10))"
    touch_segment_mtime "dmesg" "19700101_120000" "$freeze_ts"
    for i in $(seq 1 450); do
        write_to_segment "dmesg" "19700101_130000" "D: general protection fault late @rcv=$((freeze_ts + 3000))"
    done
    touch_segment_mtime "dmesg" "19700101_130000" "$((freeze_ts + 3600))"
    local r
    r=$(grep_dmesg "general protection fault" "$freeze_ts")
    assert_contains "$r" "early"
    test_end
}

test_segment_files_skips_segments_after_freeze() {
    test_start "segment_files excludes segments that start after the freeze"
    source_deps
    local freeze_ts=1000000
    create_segment "gpu" "19700112_140000"      # 14:00:00 UTC = 1001600, after the freeze (13:46:40)
    create_segment "gpu" "19700112_132000"      # 13:20:00 UTC = 1000000 - 1600, before it
    touch -d "@$((freeze_ts + 10))" "$FD_LOGS/gpu_19700112_140000.log" "$FD_LOGS/gpu_19700112_132000.log"
    local r
    r=$(segment_files gpu "$freeze_ts" 900 6)
    assert_contains "$r" "132000" || { test_end; return 1; }
    assert_not_contains "$r" "140000" "post-freeze segment excluded"
    test_end
}

test_kernel_fault_hard_lockup_and_rcu() {
    test_start "analyze_kernel_faults: hard LOCKUP scores 4, RCU stall / hung task score 3"
    source_deps
    local freeze_ts=1000000
    write_to_segment "dmesg" "19700101_120000" "D: [1.0] NMI watchdog: Watchdog detected hard LOCKUP on cpu 3 @rcv=$((freeze_ts - 5))"
    touch_segment_mtime "dmesg" "19700101_120000" "$freeze_ts"
    analyze_kernel_faults "$freeze_ts"
    assert_eq 4 "$SCORE_KERNEL" "hard LOCKUP" || { test_end; return 1; }
    rm -f "$FD_LOGS"/dmesg_*.log; reset_scores
    write_to_segment "dmesg" "19700101_120000" "D: [1.0] rcu: INFO: rcu_sched detected stalls on CPUs/tasks: @rcv=$((freeze_ts - 5))"
    touch_segment_mtime "dmesg" "19700101_120000" "$freeze_ts"
    analyze_kernel_faults "$freeze_ts"
    assert_eq 3 "$SCORE_KERNEL" "rcu stall" || { test_end; return 1; }
    rm -f "$FD_LOGS"/dmesg_*.log; reset_scores
    write_to_segment "dmesg" "19700101_120000" "D: [1.0] INFO: task kworker/0:1:55 blocked for more than 120 seconds. @rcv=$((freeze_ts - 5))"
    touch_segment_mtime "dmesg" "19700101_120000" "$freeze_ts"
    analyze_kernel_faults "$freeze_ts"
    assert_eq 3 "$SCORE_KERNEL" "hung task"
    test_end
}

test_kernel_command_line_excluded_any_case() {
    test_start "'Kernel command line:' is never evidence (GPU and dmesg)"
    source_deps
    local freeze_ts=1000000
    write_to_segment "dmesg" "19700101_120000" "D: [0.0] Kernel command line: BOOT_IMAGE=x amdgpu.reset_method=2 @rcv=$((freeze_ts - 5))"
    touch_segment_mtime "dmesg" "19700101_120000" "$freeze_ts"
    analyze_gpu "$freeze_ts"
    assert_eq 0 "$SCORE_GPU"
    test_end
}

test_excerpt_lines_bounded_by_timestamps() {
    test_start "excerpt_lines drops recovery-boot lines sharing the crashed session's segment"
    source_deps
    local freeze_ts=1000000
    ANALYZE_SESSION="bootx_999000"
    local t
    for t in 999990 999995 1000000 1000200 1000300; do
        write_to_segment "heartbeat" "19700101_120000" "$t.0 hb"
    done
    touch_segment_mtime "heartbeat" "19700101_120000" "1000300"
    local r
    r=$(excerpt_lines heartbeat "$freeze_ts")
    assert_contains "$r" "1000000.0" || { test_end; return 1; }
    assert_not_contains "$r" "1000200.0" "recovery-boot line excluded"
    test_end
}

test_find_freeze_time_uses_crash_bundle_heartbeat() {
    test_start "find_freeze_time falls back to heartbeat copies in the crash bundle"
    source_deps
    local sid="bootx_999000"
    FD_ARCHIVE="$TEST_DIR/archive"
    mkdir -p "$FD_ARCHIVE/crash_${sid}_20260101/segments" "$FD_LOGS/sessions"
    printf '999500.0 hb\n999900.5 hb\n' > "$FD_ARCHIVE/crash_${sid}_20260101/segments/heartbeat_19700112_134000.log"
    assert_eq 999900 "$(find_freeze_time "$sid")"
    test_end
}

# ═══════════════════════════════════════════════════════════════════
#  PANIC POSTURE
# ═══════════════════════════════════════════════════════════════════
test_panic_posture_armed_and_self_inflicted() {
    test_start "armed panic settings are read from context; panic after a hung task is flagged self-inflicted"
    source_deps
    reset_scores
    ANALYZE_SESSION="ps_1"
    mkdir -p "$FD_LOGS"
    cat > "$FD_LOGS/context_ps_1.log" <<EOF
Linux version 6.2.0-arch
cmdline: BOOT_IMAGE=/vmlinuz-linux quiet oops=panic
kernel.hung_task_panic = 1
kernel.softlockup_panic = 0
kernel.panic_on_oops = 1
kernel.hardlockup_panic = 1
EOF
    load_context
    assert_contains "$PANIC_POSTURE" "kernel.hung_task_panic=1" || { test_end; return 1; }
    assert_contains "$PANIC_POSTURE" "kernel.panic_on_oops=1" || { test_end; return 1; }
    assert_contains "$PANIC_POSTURE" "cmdline:oops=panic" || { test_end; return 1; }
    assert_not_contains "$PANIC_POSTURE" "softlockup" "off setting not reported" || { test_end; return 1; }
    assert_not_contains "$PANIC_POSTURE" "hardlockup" "hard lockup is a real hang" || { test_end; return 1; }
    KERNEL_EVIDENCE=$'INFO: task foo:1 blocked for more than 60 seconds.\nKernel panic - not syncing: hung_task: blocked tasks'
    analyze_panic_posture
    assert_contains "$PANIC_NOTE" "hung task" "note names the escalated event" || { test_end; return 1; }
    assert_not_contains "$PANIC_NOTE" "oops" "no oops line, no oops note"
    test_end
}

test_panic_posture_expiry_from_context() {
    test_start "the recorded expiry is read from the context; absent expiry stays empty"
    source_deps
    reset_scores
    ANALYZE_SESSION="ps_3"
    mkdir -p "$FD_LOGS"
    printf 'cmdline: quiet\nkernel.panic_on_oops = 1\npanic_arm_until: 1999999999\n' > "$FD_LOGS/context_ps_3.log"
    load_context
    assert_eq 1999999999 "$PANIC_EXPIRY" || { test_end; return 1; }
    printf 'cmdline: quiet\nkernel.panic_on_oops = 1\npanic_arm_until: \n' > "$FD_LOGS/context_ps_3.log"
    load_context
    assert_empty "$PANIC_EXPIRY" || { test_end; return 1; }
    assert_contains "$PANIC_POSTURE" "kernel.panic_on_oops=1"
    test_end
}

test_panic_posture_expired_before_freeze_not_blamed() {
    test_start "a panic after the recorded expiry is not blamed on the (already restored) settings"
    source_deps
    reset_scores
    ANALYZE_SESSION="ps_4"
    mkdir -p "$FD_LOGS"
    printf 'cmdline: quiet\nkernel.hung_task_panic = 1\npanic_arm_until: 1000\npanic_arm_timer: active\n' > "$FD_LOGS/context_ps_4.log"
    load_context
    KERNEL_EVIDENCE=$'INFO: task foo:1 blocked for more than 60 seconds.\nKernel panic - not syncing: hung_task'
    analyze_panic_posture 2000
    assert_contains "$PANIC_NOTE" "before this freeze: not the cause" || { test_end; return 1; }
    assert_not_contains "$PANIC_NOTE" "self-inflicted" || { test_end; return 1; }
    analyze_panic_posture 500
    assert_contains "$PANIC_NOTE" "self-inflicted" "expiry after the freeze: still blamed"
    test_end
}

test_panic_posture_quiet_when_safe() {
    test_start "no posture or note when panic settings are 0 or no panic happened"
    source_deps
    reset_scores
    ANALYZE_SESSION="ps_2"
    mkdir -p "$FD_LOGS"
    printf 'cmdline: quiet\nkernel.hung_task_panic = 0\nkernel.panic_on_warn = 0\n' > "$FD_LOGS/context_ps_2.log"
    load_context
    assert_empty "$PANIC_POSTURE" || { test_end; return 1; }
    PANIC_POSTURE="kernel.hung_task_panic=1"
    KERNEL_EVIDENCE="INFO: task foo:1 blocked for more than 60 seconds."
    analyze_panic_posture
    assert_empty "$PANIC_NOTE" "armed but no panic: posture only, no note"
    test_end
}

# ═══════════════════════════════════════════════════════════════════
#  RUN
# ═══════════════════════════════════════════════════════════════════
run_tests "$0"
