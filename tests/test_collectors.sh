#!/bin/bash
# Tests for the collector scripts (lib/collector_*.sh).
#
# The collectors are sourced (their main loop only runs when executed
# directly), so these tests exercise the REAL functions and loop bodies, not
# copies. A second group starts the real collector processes inside the
# sandbox that mock_setup creates (FD_ROOT / FD_PID_DIR in a temp dir) and
# checks signal handling, locking and the dmesg writer end to end.
# Never touches real sudo/systemctl: the dmesg/journal commands are mocks.

source "$(dirname "$0")/test_runner.sh"

REPO_LIB="$(cd "$(dirname "$0")/../lib" && pwd)"

# ── helpers ────────────────────────────────────────────────────────

# wait_for <tenths-of-seconds> <command...>: poll until the command succeeds
wait_for() {
    local n="$1" i; shift
    for ((i = 0; i < n; i++)); do
        "$@" && return 0
        sleep 0.1
    done
    return 1
}

dmesg_log_contains() { cat "$FD_LOGS"/dmesg_*.log 2>/dev/null | grep -qF -- "$1"; }
pidfile_exists() { [ -s "$FD_PID_DIR/freeze-diag-$1.pid" ]; }
pid_gone() { ! kill -0 "$1" 2>/dev/null; }

# Start a real collector in the background; sets COLLECTOR_PID
start_collector() {
    local name="$1"
    bash "$REPO_LIB/collector_$name.sh" 2>"$TEST_DIR/$name.stderr" &
    COLLECTOR_PID=$!
}

# TERM a collector and verify: exits promptly, pidfile removed, code=143 logged
assert_term_stops_collector() {
    local name="$1" rc=0
    start_collector "$name"
    local pid=$COLLECTOR_PID
    wait_for 50 pidfile_exists "$name" || { echo "pidfile never appeared for $name" >&2; kill -9 "$pid" 2>/dev/null; return 1; }
    kill -TERM "$pid"
    if ! wait_for 40 pid_gone "$pid"; then
        echo "$name did not exit within 4 s of SIGTERM" >&2
        kill -9 "$pid" 2>/dev/null
        rc=1
    fi
    wait "$pid" 2>/dev/null
    [ ! -e "$FD_PID_DIR/freeze-diag-$name.pid" ] || { echo "pidfile left behind" >&2; rc=1; }
    assert_contains "$(cat "$FD_LOGS/diag_events.log" 2>/dev/null)" "$name collector exiting (code=143)" "real exit code logged" || rc=1
    return "$rc"
}

# ═══════════════════════════════════════════════════════════════════
# collector_fast.sh
# ═══════════════════════════════════════════════════════════════════

test_collector_fast_read_pressure() {
    test_start "fast: read_pressure extracts PSI avg10"
    source "$REPO_LIB/collector_fast.sh"
    local f="$TEST_DIR/pressure_test" rc=0
    echo "some avg10=0.50 avg60=1.00 total=100" > "$f"
    assert_eq "0.50" "$(read_pressure "$f" some)" "some field" || rc=1
    echo "full avg10=1.23 avg60=5.00 total=500" > "$f"
    assert_eq "1.23" "$(read_pressure "$f" full)" "full field" || rc=1
    echo "other avg10=3.14 avg60=7.00 total=50" > "$f"
    assert_eq "0" "$(read_pressure "$f" some)" "missing field returns 0" || rc=1
    : > "$f"
    assert_eq "0" "$(read_pressure "$f" some)" "empty file returns 0" || rc=1
    assert_eq "0" "$(read_pressure "$TEST_DIR/nonexistent" some)" "missing file returns 0" || rc=1
    [ "$rc" -eq 0 ]
    test_end
}

test_collector_fast_read_temp() {
    test_start "fast: read_temp converts millidegrees, tolerates garbage"
    source "$REPO_LIB/collector_fast.sh"
    local f="$TEST_DIR/temp_input" rc=0
    echo "42500" > "$f"; assert_eq "42.5" "$(read_temp "$f")" "42500" || rc=1
    echo "0" > "$f";     assert_eq "0.0" "$(read_temp "$f")" "0" || rc=1
    echo "50" > "$f";    assert_eq "0.1" "$(read_temp "$f")" "rounds up" || rc=1
    echo "49" > "$f";    assert_eq "0.0" "$(read_temp "$f")" "rounds down" || rc=1
    echo "9999" > "$f";  assert_eq "10.0" "$(read_temp "$f")" "9999" || rc=1
    assert_eq "0" "$(read_temp "$TEST_DIR/nonexistent_temp")" "missing file" || rc=1
    : > "$f";            assert_eq "0" "$(read_temp "$f")" "empty" || rc=1
    echo "N/A" > "$f";   assert_eq "0" "$(read_temp "$f")" "non-numeric must not kill the collector" || rc=1
    [ "$rc" -eq 0 ]
    test_end
}

test_collector_fast_read_oom_kill() {
    test_start "fast: read_oom_kill reads the cumulative counter (pure bash)"
    source "$REPO_LIB/collector_fast.sh"
    local rc=0
    mkdir -p "$TEST_DIR/proc"
    printf 'nr_free_pages 1\noom_kill 7\npgfault 9\n' > "$TEST_DIR/proc/vmstat"
    FD_PROC_DIR="$TEST_DIR/proc"
    assert_eq "7" "$(read_oom_kill)" "reads oom_kill" || rc=1
    printf 'nr_free_pages 1\n' > "$TEST_DIR/proc/vmstat"
    assert_eq "0" "$(read_oom_kill)" "absent key -> 0" || rc=1
    FD_PROC_DIR=""
    [[ "$(read_oom_kill)" =~ ^[0-9]+$ ]] || rc=1
    [ "$rc" -eq 0 ]
    test_end
}

test_collector_fast_top3_comm_with_spaces() {
    test_start "fast: top3_by_rss keeps multi-word comm in its own column"
    source "$REPO_LIB/collector_fast.sh"
    ps() { printf '%s\n' '  100  50000 Web Content' '  200   4000 bash' '  300   100 a|b;c,d' '  400 1 never'; }
    local out; out=$(top3_by_rss)
    assert_eq "100,Web_Content,50000;200,bash,4000;300,a_b_c_d,100;" "$out" "pid,comm,rss records with sanitised comm"
    test_end
}

test_collector_fast_step_line_and_oom_delta() {
    test_start "fast: fast_step writes a full record; oomd is a delta, not the boot total"
    source "$REPO_LIB/collector_fast.sh"
    local rc=0
    mkdir -p "$TEST_DIR/proc"
    FD_PROC_DIR="$TEST_DIR/proc"
    POWER_DIR="$TEST_DIR/no_power_supply"
    printf 'oom_kill 5\n' > "$TEST_DIR/proc/vmstat"
    open_segment fast 600
    LAST_OOM=$(read_oom_kill)          # what main() does before the loop
    fast_step
    printf 'oom_kill 8\n' > "$TEST_DIR/proc/vmstat"
    fast_step
    local l1 l2
    l1=$(grep -v '^#' "$FD_CURRENT_SEGMENT" | sed -n 1p); l2=$(grep -v '^#' "$FD_CURRENT_SEGMENT" | sed -n 2p)
    assert_contains "$l1" "|oomd=0|" "first sample after seeding must not count boot-time kills" || rc=1
    assert_contains "$l2" "|oomd=3|" "later sample reports the increase" || rc=1
    local key
    for key in psic psim psimf psii l1 l5 l15 mavail swapt swapf swapc cache anon sunrec ctemp gtemp ntemp rprocs dprocs xorg nsess ac bat cap vbat_mv pbat_mw top3; do
        assert_contains "$l1" "|$key=" "field $key" || rc=1
    done
    assert_eq "2" "$COUNTER" "counter advanced" || rc=1
    [ "$rc" -eq 0 ]
    test_end
}

# ═══════════════════════════════════════════════════════════════════
# collector_gpu.sh
# ═══════════════════════════════════════════════════════════════════

test_collector_gpu_read_gpu_val_and_uint() {
    test_start "gpu: read_gpu_val default handling, read_gpu_uint rejects garbage"
    source "$REPO_LIB/collector_gpu.sh"
    local f="$TEST_DIR/gpu_val" rc=0
    echo "123" > "$f"
    assert_eq "123" "$(read_gpu_val "$f")" "reads value" || rc=1
    assert_eq "def" "$(read_gpu_val "$TEST_DIR/none" def)" "missing -> default" || rc=1
    : > "$f"
    assert_eq "dd" "$(read_gpu_val "$f" dd)" "empty -> default" || rc=1
    echo "<unknown>" > "$f"
    assert_eq "0" "$(read_gpu_uint "$f")" "non-numeric -> 0" || rc=1
    echo "42" > "$f"
    assert_eq "42" "$(read_gpu_uint "$f")" "numeric" || rc=1
    [ "$rc" -eq 0 ]
    test_end
}

test_collector_gpu_detect_card_path() {
    test_start "gpu: detect_card_path prefers the configured card"
    source "$REPO_LIB/collector_gpu.sh"
    local rc=0
    CARD_PATH="$TEST_DIR/cardX"; mkdir -p "$CARD_PATH"
    local d; d=$(detect_card_path)
    # no busy file in the configured card: falls back to card0 if present, else empty
    if [ -r /sys/class/drm/card0/device/gpu_busy_percent ]; then
        assert_eq "/sys/class/drm/card0/device" "$d" "fallback card0" || rc=1
    else
        assert_eq "" "$d" "nothing found" || rc=1
    fi
    echo 5 > "$CARD_PATH/gpu_busy_percent"
    assert_eq "$CARD_PATH" "$(detect_card_path)" "configured card wins" || rc=1
    [ "$rc" -eq 0 ]
    test_end
}

test_collector_gpu_fixed_point() {
    test_start "gpu: fixed_point scales sysfs integers without subprocesses"
    source "$REPO_LIB/collector_gpu.sh"
    local rc=0
    assert_eq "42.5" "$(fixed_point 42500 3 1)" "mC -> C" || rc=1
    assert_eq "15.00" "$(fixed_point 15000000 6 2)" "uW -> W" || rc=1
    assert_eq "1.050" "$(fixed_point 1050 3 3)" "mV -> V" || rc=1
    assert_eq "0.0" "$(fixed_point "" 3 1)" "empty -> zero" || rc=1
    assert_eq "0.0" "$(fixed_point "garbage" 3 1)" "garbage -> zero" || rc=1
    [ "$rc" -eq 0 ]
    test_end
}

test_collector_gpu_step_uses_card_and_survives_garbage() {
    test_start "gpu: gpu_step records card + hwmon values and survives bad sysfs content"
    source "$REPO_LIB/collector_gpu.sh"
    local rc=0
    CARD_PATH="$TEST_DIR/card/device"; HWMON_PATH="$TEST_DIR/card/device/hwmon/hwmon3"
    mkdir -p "$CARD_PATH/power" "$HWMON_PATH"
    echo 37 > "$CARD_PATH/gpu_busy_percent"
    echo 2147483648 > "$CARD_PATH/mem_info_vram_used"
    echo 8589934592 > "$CARD_PATH/mem_info_vram_total"
    echo 1048576 > "$CARD_PATH/mem_info_gtt_used"
    echo 4294967296 > "$CARD_PATH/mem_info_gtt_total"
    echo active > "$CARD_PATH/power/runtime_status"
    echo 47000 > "$HWMON_PATH/temp1_input"
    echo 15000000 > "$HWMON_PATH/power1_average"
    echo 1050 > "$HWMON_PATH/in0_input"
    open_segment gpu 600
    gpu_step
    local l1; l1=$(sed -n 1p "$FD_CURRENT_SEGMENT")
    assert_contains "$l1" "|busy=37|vram=2048|gtt=1|edge=47.0|power=15.00|volt=1.050|rt=active|" "full record" || rc=1
    # A driver returning junk must not raise an arithmetic error and kill the collector
    echo "<unknown>" > "$CARD_PATH/mem_info_vram_used"
    echo "1 2" > "$CARD_PATH/gpu_busy_percent"
    echo "x" > "$HWMON_PATH/temp1_input"
    gpu_step
    local l2; l2=$(sed -n 2p "$FD_CURRENT_SEGMENT")
    assert_contains "$l2" "|busy=0|vram=0|" "junk degrades to 0" || rc=1
    assert_contains "$l2" "|edge=0.0|" "junk temp degrades" || rc=1
    [ "$rc" -eq 0 ]
    test_end
}

# ═══════════════════════════════════════════════════════════════════
# collector_cpu.sh
# ═══════════════════════════════════════════════════════════════════

test_collector_cpu_write_header() {
    test_start "cpu: write_header records governor / pstate / max freq"
    source "$REPO_LIB/collector_cpu.sh"
    local rc=0
    GOV_PATH="$TEST_DIR/gov"; PSTATE_PATH="$TEST_DIR/pstate"; HW_MAX=5000000
    echo powersave > "$GOV_PATH"; echo active > "$PSTATE_PATH"
    open_segment cpu 600
    write_header
    assert_eq "# governor=powersave amd_pstate=active cpuinfo_max_khz=5000000" "$(cat "$FD_CURRENT_SEGMENT")" "header" || rc=1
    rm -f "$FD_CURRENT_SEGMENT"; : > "$FD_CURRENT_SEGMENT"
    GOV_PATH="$TEST_DIR/none"; PSTATE_PATH="$TEST_DIR/none"
    write_header
    assert_eq "# governor=? amd_pstate=? cpuinfo_max_khz=5000000" "$(cat "$FD_CURRENT_SEGMENT")" "unknowns" || rc=1
    [ "$rc" -eq 0 ]
    test_end
}

test_collector_cpu_step_stats_and_junk() {
    test_start "cpu: cpu_step computes min/avg/max/nhi and ignores junk values"
    source "$REPO_LIB/collector_cpu.sh"
    local rc=0 d="$TEST_DIR/cf"
    mkdir -p "$d/policy0" "$d/policy1" "$d/policy2"
    echo 4000000 > "$d/policy0/scaling_cur_freq"
    echo 2000000 > "$d/policy1/scaling_cur_freq"
    echo "<unknown>" > "$d/policy2/scaling_cur_freq"
    CPUFREQ_GLOB="$d/policy*/scaling_cur_freq"
    HW_MAX=4000000
    GOV_PATH="$TEST_DIR/none"; PSTATE_PATH="$TEST_DIR/none"
    BOOST_PATH="$TEST_DIR/boost"; echo 1 > "$BOOST_PATH"
    CPUIDLE_BASE="$TEST_DIR/no_cpuidle"; UPTIME_PATH="$TEST_DIR/no_uptime"
    open_segment cpu 600
    cpu_step
    cpu_step
    local content; content=$(cat "$FD_CURRENT_SEGMENT")
    assert_contains "$content" "# governor=?" "header written once per segment" || rc=1
    assert_eq "1" "$(grep -c '^# governor' "$FD_CURRENT_SEGMENT")" "single header" || rc=1
    assert_contains "$content" "|fmin=2000|favg=3000|fmax=4000|ncpu=2|nhi=1|boost=1|taint=" "stats (junk ignored)" || rc=1
    [ "$rc" -eq 0 ]
    test_end
}


# fake cpuidle tree: mk_idle <cpu> <state#> <name> <usage> <time_us>
mk_idle() {
    local d="$CPUIDLE_BASE/cpu$1/cpuidle/state$2"
    mkdir -p "$d"; echo "$3" > "$d/name"; echo "$4" > "$d/usage"; echo "$5" > "$d/time"; echo 0 > "$d/disable"
}

test_collector_cpu_idle_deltas() {
    test_start "cpu: idle_sample sums per state name, skips first sample and a CPU whose counters reset"
    source "$REPO_LIB/collector_cpu.sh"
    local rc=0
    CPUIDLE_BASE="$TEST_DIR/idle"; UPTIME_PATH="$TEST_DIR/uptime"
    echo "100.00 500.00" > "$UPTIME_PATH"
    mk_idle 0 0 POLL 10 100; mk_idle 0 1 C2 100 1000
    mk_idle 1 0 POLL 20 200; mk_idle 1 1 C2 200 2000
    idle_sample
    assert_eq "" "$IDLE_FIELDS" "first sample writes no deltas" || rc=1
    echo "102.01 500.00" > "$UPTIME_PATH"
    mk_idle 0 0 POLL 11 150; mk_idle 0 1 C2 105 1500
    mk_idle 1 0 POLL 22 260; mk_idle 1 1 C2 3 40     # cpu1 C2 counters restarted
    idle_sample
    assert_eq "|dt=2.01|idle=POLL:3/110,C2:5/500" "$IDLE_FIELDS" "deltas by name; reset path skipped" || rc=1
    [ "$rc" -eq 0 ]
    test_end
}

test_collector_cpu_idle_missing_deep_states_and_header() {
    test_start "cpu: cstates header lists present states; a tree without C2/C3 only reports shallow ones"
    source "$REPO_LIB/collector_cpu.sh"
    local rc=0
    CPUIDLE_BASE="$TEST_DIR/idle2"; UPTIME_PATH="$TEST_DIR/none"
    CPUIDLE_DRIVER_PATH="$TEST_DIR/drv"; CPUIDLE_GOV_PATH="$TEST_DIR/gov"
    echo acpi_idle > "$CPUIDLE_DRIVER_PATH"; echo menu > "$CPUIDLE_GOV_PATH"
    mk_idle 0 0 POLL 1 1; mk_idle 0 1 C1 1 1
    open_segment cpu 600
    write_cstates_header
    assert_eq "# cstates=POLL,C1 disabled=0,0 driver=acpi_idle governor=menu interval=$INTERVAL" "$(cat "$FD_CURRENT_SEGMENT")" "header" || rc=1
    idle_sample; mk_idle 0 1 C1 2 5; idle_sample
    assert_not_contains "$IDLE_FIELDS" "C2" "no deep state reported" || rc=1
    assert_contains "$IDLE_FIELDS" "dt=?" "no uptime -> dt unknown" || rc=1
    [ "$rc" -eq 0 ]
    test_end
}

# fake power_supply tree: mk_psu <name> <type> [file=value ...]
mk_psu() {
    local d="$POWER_DIR/$1"; shift
    mkdir -p "$d"; echo "$1" > "$d/type"; shift
    local kv
    for kv in "$@"; do echo "${kv#*=}" > "$d/${kv%%=*}"; done
}

test_collector_fast_power_sample() {
    test_start "fast: power_sample reads allow-listed files, converts units, indexes USB-C ports"
    source "$REPO_LIB/collector_fast.sh"
    local rc=0
    POWER_DIR="$TEST_DIR/psu"
    mk_psu AC0 Mains online=1
    mk_psu BATX Battery status="Not charging" capacity=76 voltage_now=12120000 power_now=327000 serial_number=SECRET1
    mk_psu "usb:one" USB online=0 "usb_type=C [PD] PD_PPS" scope=Device
    mk_psu "usb:two" USB online=1 "usb_type=[C] PD PD_PPS" scope=Device
    mk_psu hid-peer Battery status=Discharging capacity=5 scope=Device
    power_discover
    power_sample
    assert_eq "ac=1|bat=Not_charging|cap=76|vbat_mv=12120|pbat_mw=327|usb0=0,PD|usb1=1,C|" "$POWER_FIELDS" "fields" || rc=1
    open_segment fast 600
    power_header
    assert_not_contains "$(cat "$FD_CURRENT_SEGMENT")" "SECRET1" "no serial in header" || rc=1
    assert_contains "$(cat "$FD_CURRENT_SEGMENT")" "usb1=usb:two" "name->index map" || rc=1
    rm -rf "$POWER_DIR/BATX/voltage_now"
    power_sample
    assert_contains "$POWER_FIELDS" "|vbat_mv=?|" "missing file -> ?" || rc=1
    POWER_DIR="$TEST_DIR/nothing"; power_discover; power_sample
    assert_eq "ac=?|bat=?|cap=?|vbat_mv=?|pbat_mw=?|" "$POWER_FIELDS" "no supplies" || rc=1
    [ "$rc" -eq 0 ]
    test_end
}

# ═══════════════════════════════════════════════════════════════════
# collector_watchdog.sh
# ═══════════════════════════════════════════════════════════════════

test_collector_watchdog_collect_for_pid() {
    test_start "watchdog: collect_for_pid output format"
    source "$REPO_LIB/collector_watchdog.sh"
    local rc=0 line
    line=$(collect_for_pid "$$" "mytarget" "1700000000")
    assert_contains "$line" "1700000000|target=mytarget|pid=$$|st=" "prefix" || rc=1
    local k
    for k in rss vsz cpu mem thr fd inot dri etime children; do
        assert_contains "$line" "|$k=" "field $k" || rc=1
    done
    [[ "$line" =~ \|fd=[0-9]+\| ]] || { echo "fd count not numeric: $line" >&2; rc=1; }
    collect_for_pid "" "x" 1 && rc=1
    collect_for_pid 99999999 "x" 1 && rc=1
    [ "$rc" -eq 0 ]
    test_end
}

test_collector_watchdog_children_with_spaces() {
    test_start "watchdog: child comm containing spaces stays one record"
    source "$REPO_LIB/collector_watchdog.sh"
    local rc=0
    cp "$(command -v bash)" "$TEST_DIR/Web Content"
    bash -c '"$1" -c "sleep 30; :" & wait' _ "$TEST_DIR/Web Content" &
    local parent=$!
    sleep 0.5
    local line; line=$(collect_for_pid "$parent" "p" 1)
    pkill -P "$parent" 2>/dev/null; kill "$parent" 2>/dev/null; wait "$parent" 2>/dev/null
    assert_contains "$line" ",Web_Content;" "multi-word comm kept in its own field" || rc=1
    [ "$rc" -eq 0 ]
    test_end
}

test_collector_watchdog_unreadable_fd_is_na() {
    test_start "watchdog: unreadable /proc/<pid>/fd is reported NA, not 0"
    source "$REPO_LIB/collector_watchdog.sh"
    if [ "$(id -u)" -eq 0 ]; then test_skip; test_end; return; fi
    local line; line=$(collect_for_pid 1 "init" 1)
    assert_contains "$line" "|fd=NA|inot=NA|dri=NA|" "NA marker"
    test_end
}

test_collector_watchdog_step_targets() {
    test_start "watchdog: watchdog_step logs found, NOT_FOUND and NO_TARGETS"
    source "$REPO_LIB/collector_watchdog.sh"
    local rc=0
    cp "$(command -v bash)" "$TEST_DIR/fdtarget_sleeper"
    "$TEST_DIR/fdtarget_sleeper" -c 'sleep 30; :' &
    local spid=$!
    open_segment watchdog 600
    FD_TARGETS="fdtarget_sleeper no_such_target_zz"
    watchdog_step
    kill "$spid" 2>/dev/null; wait "$spid" 2>/dev/null
    local c; c=$(cat "$FD_CURRENT_SEGMENT")
    assert_contains "$c" "|target=fdtarget_sleeper|pid=$spid|" "found target" || rc=1
    assert_contains "$c" "|target=no_such_target_zz|status=NOT_FOUND" "missing target" || rc=1
    assert_not_contains "$c" "NO_TARGETS" "something was found" || rc=1
    : > "$FD_CURRENT_SEGMENT"
    FD_TARGETS="no_such_target_zz"
    watchdog_step
    assert_contains "$(cat "$FD_CURRENT_SEGMENT")" "|status=NO_TARGETS" "no targets at all" || rc=1
    [ "$rc" -eq 0 ]
    test_end
}

# ═══════════════════════════════════════════════════════════════════
# collector_detailed.sh
# ═══════════════════════════════════════════════════════════════════

test_collector_detailed_dstate_parses_padded_pid() {
    test_start "detailed: D-state detection handles ps's right-aligned PID"
    source "$REPO_LIB/collector_detailed.sh"
    local rc=0
    ps() { printf '%s\n' 'S      1 ep_poll          systemd' 'D   4242 io_schedule     kworker/u8:3' 'R   4243 -                bash' 'D      7 nvme_poll       fsync'; }
    local out; out=$(dstate_procs)
    assert_contains "$out" "4242" "pid 4242 found" || rc=1
    assert_contains "$out" "nvme_poll" "second D task found" || rc=1
    assert_not_contains "$out" "systemd" "S state excluded" || rc=1
    assert_not_contains "$out" "bash" "R state excluded" || rc=1
    ps() { printf '%s\n' 'S      1 ep_poll          systemd'; }
    assert_eq "none" "$(dstate_procs)" "no D tasks -> none" || rc=1
    [ "$rc" -eq 0 ]
    test_end
}

test_collector_detailed_step_sections() {
    test_start "detailed: detailed_step writes a complete snapshot"
    source "$REPO_LIB/collector_detailed.sh"
    local rc=0
    open_segment detailed 3600
    detailed_step
    local c; c=$(cat "$FD_CURRENT_SEGMENT")
    local s
    for s in "=== SNAPSHOT " "--- MEMINFO ---" "--- VMSTAT (key fields) ---" "--- SLABINFO (top 20) ---" \
             "--- DISK IO (cumulative counters" "--- D-STATE PROCESSES ---" "--- DISPLAY SERVER ---" "=== END SNAPSHOT "; do
        assert_contains "$c" "$s" "section $s" || rc=1
    done
    assert_eq "1" "$COUNTER" "counter advanced" || rc=1
    # loop/ram devices are filtered out of the disk counters
    local loops; loops=$(disk_counters | grep -c '^loop' || true)
    assert_eq "0" "$loops" "no loop devices in disk counters" || rc=1
    [ "$rc" -eq 0 ]
    test_end
}

# ═══════════════════════════════════════════════════════════════════
# collector_heartbeat.sh
# ═══════════════════════════════════════════════════════════════════

test_collector_heartbeat_step() {
    test_start "heartbeat: heartbeat_step appends durable numbered lines"
    source "$REPO_LIB/collector_heartbeat.sh"
    local rc=0
    open_segment heartbeat 600
    heartbeat_step
    heartbeat_step
    assert_eq "2" "$COUNTER" "counter" || rc=1
    [[ "$(sed -n 1p "$FD_CURRENT_SEGMENT")" =~ ^[0-9]+\.[0-9]+\ HEARTBEAT\ 0$ ]] || { echo "bad line 1" >&2; rc=1; }
    [[ "$(sed -n 2p "$FD_CURRENT_SEGMENT")" =~ ^[0-9]+\.[0-9]+\ HEARTBEAT\ 1$ ]] || { echo "bad line 2" >&2; rc=1; }
    [ "$rc" -eq 0 ]
    test_end
}

test_collector_heartbeat_rolls_segment() {
    test_start "heartbeat: segment rolls when the boundary passes"
    source "$REPO_LIB/collector_heartbeat.sh"
    local rc=0
    SEGMENT=1
    # A fixed clock: with the real one, a second can pass between two lines.
    local fake_now=1000
    ts_epoch() { echo "$fake_now"; }
    open_segment heartbeat 1
    local first="$FD_CURRENT_SEGMENT"
    heartbeat_step
    fake_now=1001
    heartbeat_step
    assert_ne "$first" "$FD_CURRENT_SEGMENT" "moved to a new segment file" || rc=1
    assert_eq "1" "$(wc -l < "$first")" "first file has the first beat" || rc=1
    assert_eq "1" "$(wc -l < "$FD_CURRENT_SEGMENT")" "second file has the second beat" || rc=1
    source "$REPO_LIB/lib_common.sh"   # the real clock again
    [ "$rc" -eq 0 ]
    test_end
}

# ═══════════════════════════════════════════════════════════════════
# collector_dmesg.sh — helpers
# ═══════════════════════════════════════════════════════════════════

test_collector_dmesg_record_xorg_status() {
    test_start "dmesg: record_xorg_status writes L: sessions (and X: when readable)"
    source "$REPO_LIB/collector_dmesg.sh"
    local rc=0
    open_segment dmesg 900
    record_xorg_status
    if command -v loginctl >/dev/null 2>&1; then
        assert_contains "$(cat "$FD_CURRENT_SEGMENT")" "L: sessions=" "logind line" || rc=1
    fi
    if [ -r /var/log/Xorg.0.log ]; then
        assert_contains "$(cat "$FD_CURRENT_SEGMENT")" "X: xorg_exit_status=" "xorg line" || rc=1
    fi
    [ "$rc" -eq 0 ]
    test_end
}

test_collector_dmesg_cleanup_bg_jobs() {
    test_start "dmesg: cleanup_bg_jobs kills background jobs"
    source "$REPO_LIB/collector_dmesg.sh"
    local rc=0
    cleanup_bg_jobs || rc=1
    sleep 60 &
    local p1=$!
    sleep 60 &
    local p2=$!
    cleanup_bg_jobs
    wait_for 20 pid_gone "$p1" || rc=1
    wait_for 20 pid_gone "$p2" || rc=1
    [ "$rc" -eq 0 ]
    test_end
}

test_collector_dmesg_stream_reader_rotates_segments() {
    test_start "dmesg: the writer itself rotates segments (regression: stuck in first file)"
    source "$REPO_LIB/collector_dmesg.sh"
    local rc=0
    SEGMENT=1
    { echo "2026-01-01T00:00:00,000001+00:00 first"; sleep 1.2; echo "2026-01-01T00:00:01,000001+00:00 second"; sleep 1.1; echo "2026-01-01T00:00:02,000001+00:00 third"; } \
        | stream_reader D bootT
    local n; n=$(ls "$FD_LOGS"/dmesg_*.log | wc -l)
    [ "$n" -ge 3 ] || { echo "expected >=3 segment files, got $n" >&2; rc=1; }
    local f_first; f_first=$(grep -l " first @rcv=" "$FD_LOGS"/dmesg_*.log)
    local f_third; f_third=$(grep -l " third @rcv=" "$FD_LOGS"/dmesg_*.log)
    assert_ne "$f_first" "$f_third" "first and third line live in different segments" || rc=1
    [ "$rc" -eq 0 ]
    test_end
}

test_collector_dmesg_stream_reader_receipt_time() {
    test_start "dmesg: lines are tagged and carry a dot-decimal receipt time"
    source "$REPO_LIB/collector_dmesg.sh"
    local rc=0
    printf '%s\n' "2026-01-01T00:00:00,000001+00:00 kernel: oops" | stream_reader D bootT
    printf '%s\n' "2026-01-01T00:00:00+0000 host unit[1]: warn" | stream_reader J bootT
    local c; c=$(cat "$FD_LOGS"/dmesg_*.log)
    [[ "$c" =~ D:\ 2026-01-01T00:00:00,000001\+00:00\ kernel:\ oops\ @rcv=[0-9]+\.[0-9]+ ]] || { echo "bad D line: $c" >&2; rc=1; }
    [[ "$c" =~ J:\ 2026-01-01T00:00:00\+0000\ host\ unit\[1\]:\ warn\ @rcv=[0-9]+\.[0-9]+ ]] || { echo "bad J line: $c" >&2; rc=1; }
    [ "$rc" -eq 0 ]
    test_end
}

test_collector_dmesg_stream_reader_skips_replay() {
    test_start "dmesg: ring-buffer replay of already-recorded lines is skipped"
    source "$REPO_LIB/collector_dmesg.sh"
    local rc=0
    printf '%s\n' \
        "2026-01-01T10:00:00,000001+00:00 old one" \
        "2026-01-01T10:00:05,000001+00:00 old two" \
        "2026-01-01T10:00:09,000001+00:00 last recorded" \
        "2026-01-01T10:01:00,000001+00:00 brand new" \
        "2026-01-01T09:00:00,000001+00:00 odd late line" \
        | { mkdir -p "$FD_LOGS"; printf 'boot=bootT\n2026-01-01T10:00:09,000001+00:00 last recorded\n' > "$FD_LOGS/dmesg.state.D"; stream_reader D bootT; }
    local c; c=$(cat "$FD_LOGS"/dmesg_*.log)
    assert_not_contains "$c" "old one" "older replay skipped" || rc=1
    assert_not_contains "$c" "old two" "older replay skipped" || rc=1
    assert_contains "$c" "brand new" "new line kept" || rc=1
    assert_contains "$c" "odd late line" "once new data flows nothing is dropped" || rc=1
    [ "$rc" -eq 0 ]
    test_end
}

test_collector_dmesg_iso_to_us() {
    test_start "dmesg: iso_to_us normalises offsets to UTC microseconds"
    source "$REPO_LIB/collector_dmesg.sh"
    local rc=0
    iso_to_us "2026-01-01T10:00:00,000001+00:00"
    assert_eq 1767261600000001 "$REPLY" "dmesg stamp" || rc=1
    iso_to_us "2026-01-01T11:00:03+0100"
    assert_eq 1767261603000000 "$REPLY" "journal stamp with offset" || rc=1
    iso_to_us "garbage" && rc=1
    [ "$rc" -eq 0 ]
    test_end
}

test_collector_dmesg_replay_state_survives_quiet_restart() {
    test_start "dmesg: replay state persists across rotation and quiet restarts; same-second new lines kept"
    source "$REPO_LIB/collector_dmesg.sh"
    local rc=0 c
    printf '%s\n' \
        "2026-01-01T10:00:00+0000 h u: one" \
        "2026-01-01T10:00:00+0000 h u: two" | stream_reader J bootX
    # quiet restart (nothing recorded): the guard must still hold, in another
    # timezone offset representation, and keep genuinely new same-second lines
    rm -f "$FD_LOGS"/dmesg_*.log
    printf '%s\n' \
        "2026-01-01T11:00:00+0100 h u: one" \
        "2026-01-01T11:00:00+0100 h u: two" \
        "2026-01-01T11:00:00+0100 h u: three" \
        "2026-01-01T11:00:01+0100 h u: four" | stream_reader J bootX
    c=$(cat "$FD_LOGS"/dmesg_*.log)
    assert_not_contains "$c" "u: one" "replay skipped" || rc=1
    assert_not_contains "$c" "u: two" "last recorded line skipped (no duplicate)" || rc=1
    assert_contains "$c" "u: three" "new line in the same second kept" || rc=1
    assert_contains "$c" "u: four" "newer line kept" || rc=1
    # a further restart replaying the same lines records nothing at all
    rm -f "$FD_LOGS"/dmesg_*.log
    printf '%s\n' \
        "2026-01-01T10:00:00+0000 h u: three" "2026-01-01T10:00:01+0000 h u: four" | stream_reader J bootX
    assert_eq "" "$(cat "$FD_LOGS"/dmesg_*.log)" "quiet restart records nothing" || rc=1
    # a new boot resets the guard
    rm -f "$FD_LOGS"/dmesg_*.log
    printf '%s\n' "2026-01-01T10:00:00+0000 h u: one" | stream_reader J bootY
    assert_contains "$(cat "$FD_LOGS"/dmesg_*.log)" "u: one" "new boot: record everything" || rc=1
    [ "$rc" -eq 0 ]
    test_end
}

test_collector_dmesg_sudo_probe_and_debug_mask() {
    test_start "dmesg: sudo probe uses the probe command; debug_mask outcome is logged"
    source "$REPO_LIB/collector_dmesg.sh"
    local rc=0
    FD_DMESG_PROBE_CMD="true"; sudo_capture_available || rc=1
    FD_DMESG_PROBE_CMD="false"; sudo_capture_available && rc=1
    FD_AMDGPU_DEBUG_MASK=3
    FD_AMDGPU_DEBUG_MASK_CMD="tee $TEST_DIR/debug_mask"
    set_amdgpu_debug_mask
    assert_eq "3" "$(cat "$TEST_DIR/debug_mask")" "mask written through the configured command" || rc=1
    assert_contains "$(cat "$FD_LOGS/diag_events.log")" "debug_mask set to 3" "success logged" || rc=1
    FD_AMDGPU_DEBUG_MASK_CMD="false"
    set_amdgpu_debug_mask
    assert_contains "$(cat "$FD_LOGS/diag_events.log")" "could not set amdgpu debug_mask" "failure logged, not claimed as success" || rc=1
    rm -f "$TEST_DIR/debug_mask"; FD_AMDGPU_DEBUG_MASK=0
    FD_AMDGPU_DEBUG_MASK_CMD="tee $TEST_DIR/debug_mask"
    set_amdgpu_debug_mask
    [ ! -e "$TEST_DIR/debug_mask" ] || { echo "mask 0 must not run the command" >&2; rc=1; }
    [ "$rc" -eq 0 ]
    test_end
}

# End to end: the real collector with mock dmesg/journal producers
test_collector_dmesg_end_to_end() {
    test_start "dmesg: real collector records D:/J: lines, START marker, stops on TERM"
    local rc=0
    cat > "$TEST_DIR/mock_dmesg.sh" <<'EOF'
echo "2026-01-01T00:00:00,000001+00:00 kernel: mock-dmesg-line"
sleep 4
EOF
    cat > "$TEST_DIR/mock_journal.sh" <<'EOF'
echo "2026-01-01T00:00:00+0000 host unit[1]: mock-journal-line"
sleep 4
EOF
    export FD_DMESG_PROBE_CMD="true"
    export FD_DMESG_CMD="bash $TEST_DIR/mock_dmesg.sh"
    export FD_JOURNAL_CMD="bash $TEST_DIR/mock_journal.sh"
    export FD_AMDGPU_DEBUG_MASK_CMD="tee $TEST_DIR/dm"
    start_collector dmesg
    local pid=$COLLECTOR_PID
    wait_for 50 dmesg_log_contains "mock-journal-line" || { echo "lines never recorded" >&2; rc=1; }
    local c; c=$(cat "$FD_LOGS"/dmesg_*.log 2>/dev/null)
    assert_contains "$c" "--- COLLECTOR START " "start marker" || rc=1
    assert_contains "$c" "D: 2026-01-01T00:00:00,000001+00:00 kernel: mock-dmesg-line @rcv=" "dmesg line" || rc=1
    assert_contains "$c" "J: 2026-01-01T00:00:00+0000 host unit[1]: mock-journal-line @rcv=" "journal line" || rc=1
    kill -TERM "$pid"
    wait_for 40 pid_gone "$pid" || { echo "collector did not stop on TERM" >&2; kill -9 "$pid" 2>/dev/null; rc=1; }
    wait "$pid" 2>/dev/null
    [ ! -e "$FD_PID_DIR/freeze-diag-dmesg.pid" ] || { echo "pidfile left" >&2; rc=1; }
    assert_contains "$(cat "$FD_LOGS/diag_events.log")" "dmesg collector exiting (code=143)" "exit code" || rc=1
    [ "$rc" -eq 0 ]
    test_end
}

test_collector_dmesg_journal_failure_keeps_kernel_stream() {
    test_start "dmesg: a failing journal reader is logged and does not stop the kernel stream"
    local rc=0
    cat > "$TEST_DIR/mock_dmesg.sh" <<'EOF'
echo "2026-01-01T00:00:00,000001+00:00 kernel: first-line"
sleep 2
echo "2026-01-01T00:00:02,000001+00:00 kernel: late-line"
sleep 4
EOF
    export FD_DMESG_PROBE_CMD="true"
    export FD_DMESG_CMD="bash $TEST_DIR/mock_dmesg.sh"
    printf 'echo "Unknown log level warn" >&2\nexit 1\n' > "$TEST_DIR/mock_journal_bad.sh"
    export FD_JOURNAL_CMD="bash $TEST_DIR/mock_journal_bad.sh"
    export FD_AMDGPU_DEBUG_MASK_CMD="tee $TEST_DIR/dm"
    start_collector dmesg
    local pid=$COLLECTOR_PID
    wait_for 60 dmesg_log_contains "late-line" || { echo "kernel stream stopped with the journal" >&2; rc=1; }
    assert_contains "$(cat "$FD_LOGS"/dmesg_*.log 2>/dev/null)" "J: Unknown log level warn" "journal error recorded" || rc=1
    assert_contains "$(cat "$FD_LOGS/diag_events.log")" "journal reader ended" "journal end logged" || rc=1
    kill -TERM "$pid"
    wait_for 40 pid_gone "$pid" || { kill -9 "$pid" 2>/dev/null; rc=1; }
    wait "$pid" 2>/dev/null
    [ "$rc" -eq 0 ]
    test_end
}

test_collector_dmesg_without_sudo_stays_alive() {
    test_start "dmesg: without sudo rules only the sync loop runs and TERM still stops it"
    local rc=0
    export FD_DMESG_PROBE_CMD="false"
    start_collector dmesg
    local pid=$COLLECTOR_PID
    wait_for 50 pidfile_exists dmesg || rc=1
    wait_for 30 grep -qs "dmesg+journal capture DISABLED" "$FD_LOGS/diag_events.log" || { echo "no DISABLED log" >&2; rc=1; }
    sleep 0.5
    kill -0 "$pid" 2>/dev/null || { echo "collector exited, supervisor would restart-loop" >&2; rc=1; }
    kill -TERM "$pid"
    wait_for 40 pid_gone "$pid" || { kill -9 "$pid" 2>/dev/null; rc=1; }
    wait "$pid" 2>/dev/null
    [ "$rc" -eq 0 ]
    test_end
}

# ═══════════════════════════════════════════════════════════════════
# Real collector processes: signals, locks, restart
# ═══════════════════════════════════════════════════════════════════

test_collector_heartbeat_term_stops() {
    test_start "heartbeat: SIGTERM stops the collector (exit 143, pidfile removed)"
    export FD_HEARTBEAT_INTERVAL=1
    assert_term_stops_collector heartbeat
    test_end
}

test_collector_fast_term_stops() {
    test_start "fast: SIGTERM stops the collector"
    export FD_FAST_INTERVAL=1
    assert_term_stops_collector fast
    test_end
}

test_collector_gpu_term_stops() {
    test_start "gpu: SIGTERM stops the collector"
    export FD_GPU_INTERVAL=1
    assert_term_stops_collector gpu
    test_end
}

test_collector_cpu_term_stops() {
    test_start "cpu: SIGTERM stops the collector"
    export FD_CPU_INTERVAL=1
    assert_term_stops_collector cpu
    test_end
}

test_collector_watchdog_term_stops() {
    test_start "watchdog: SIGTERM stops the collector"
    export FD_WATCHDOG_INTERVAL=1
    assert_term_stops_collector watchdog
    test_end
}

test_collector_detailed_term_stops_during_long_sleep() {
    test_start "detailed: SIGTERM interrupts the 60 s sleep promptly"
    export FD_DETAILED_INTERVAL=60
    assert_term_stops_collector detailed
    test_end
}

test_collector_second_instance_exits_and_first_continues() {
    test_start "heartbeat: a second instance exits 0 while the first keeps writing"
    export FD_HEARTBEAT_INTERVAL=1
    local rc=0
    start_collector heartbeat
    local first=$COLLECTOR_PID
    wait_for 50 pidfile_exists heartbeat || rc=1
    bash "$REPO_LIB/collector_heartbeat.sh"
    assert_eq 0 $? "second instance exit status" || rc=1
    assert_eq "$first" "$(cat "$FD_PID_DIR/freeze-diag-heartbeat.pid")" "pidfile still the first instance" || rc=1
    kill -TERM "$first"; wait "$first" 2>/dev/null
    [ "$rc" -eq 0 ]
    test_end
}

test_collector_restart_after_sigkill_gets_the_lock() {
    test_start "heartbeat: after SIGKILL a restarted collector acquires the lock at once"
    export FD_HEARTBEAT_INTERVAL=1
    local rc=0
    start_collector heartbeat
    local first=$COLLECTOR_PID
    wait_for 50 pidfile_exists heartbeat || rc=1
    sleep 0.3     # let it enter fd_sleep so a sleep child exists
    kill -9 "$first"; wait "$first" 2>/dev/null
    # Immediately restart: a leftover sleep/prune child holding fd 200 would
    # keep the lock and make this instance exit silently.
    start_collector heartbeat
    local second=$COLLECTOR_PID
    sleep 1.5
    kill -0 "$second" 2>/dev/null || { echo "restarted collector is not running (lock inherited by a child?)" >&2; rc=1; }
    assert_eq "$second" "$(cat "$FD_PID_DIR/freeze-diag-heartbeat.pid" 2>/dev/null)" "new pidfile belongs to the new instance" || rc=1
    kill -TERM "$second" 2>/dev/null; wait "$second" 2>/dev/null
    [ "$rc" -eq 0 ]
    test_end
}

test_collector_refuses_foreign_runtime_dir() {
    test_start "collector refuses a runtime dir it does not own"
    local rc=0
    FD_PID_DIR=/ bash "$REPO_LIB/collector_heartbeat.sh" 2>"$TEST_DIR/err"
    assert_eq 1 $? "exit status 1" || rc=1
    assert_contains "$(cat "$TEST_DIR/err")" "not owned by the current user" "explains why" || rc=1
    [ "$rc" -eq 0 ]
    test_end
}

run_tests "$0" "$@"
