#!/bin/bash
# collector_gpu.sh — 5-second AMD GPU sysfs metrics
# GPU busy%, VRAM, GTT, temperature, power, voltage, runtime status
# Usage: bash collector_gpu.sh
# Can also be sourced (tests): the main loop only runs when executed directly.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/lib_common.sh"

STREAM="gpu"
PIDFILE="$FD_PID_DIR/freeze-diag-$STREAM.pid"
INTERVAL="${FD_GPU_INTERVAL:-5}"
SEGMENT="${FD_GPU_SEGMENT:-600}"
CARD_PATH="${FD_AMDGPU_CARD_PATH:-/sys/class/drm/card1/device}"
HWMON_PATH="${FD_AMDGPU_HWMON_PATH:-}"
COUNTER=0

# Prints the file's content, or the default when unreadable/empty.
read_gpu_val() {
    local f="$1" default="${2:-0}" v
    if [ -r "$f" ] && { v=$(<"$f"); } 2>/dev/null && [ -n "$v" ]; then
        echo "$v"
    else
        echo "$default"
    fi
}

# Numeric read: anything that is not an unsigned integer becomes 0 (a bare
# non-integer inside $(( )) is a fatal arithmetic error that would kill the
# collector).
read_gpu_uint() {
    local v
    v=$(read_gpu_val "$1" 0)
    [[ "$v" =~ ^[0-9]+$ ]] || v=0
    echo "$v"
}

# Detect card path (configured card, else card0)
detect_card_path() {
    if [ -r "$CARD_PATH/gpu_busy_percent" ]; then
        echo "$CARD_PATH"
    elif [ -r "/sys/class/drm/card0/device/gpu_busy_percent" ]; then
        echo "/sys/class/drm/card0/device"
    else
        echo ""
    fi
}

# Fixed-point formatting without subprocesses.
# fixed_point <integer> <divisor-power-of-10: 3|6> <decimals: 1|2|3>
fixed_point() {
    local v="$1" div="$2" dec="$3" scale unit
    [[ "$v" =~ ^[0-9]+$ ]] || v=0
    # scale = units per output step: value / 10^div, rounded to <dec> places
    scale=$((10 ** (div - dec)))
    unit=$(( (v + scale / 2) / scale ))
    printf "%d.%0${dec}d\n" $((unit / 10 ** dec)) $((unit % 10 ** dec))
}

# One sample: roll the segment if due, write one GPU line.
gpu_step() {
    local now
    now=$(ts_epoch)

    if should_roll_segment "$SEGMENT"; then
        open_segment "$STREAM" "$SEGMENT"
    fi

    local busy vram_used vram_total gtt_used gtt_total vram_mb gtt_mb
    busy=$(read_gpu_uint "$CARD_PATH/gpu_busy_percent")

    vram_used=$(read_gpu_uint "$CARD_PATH/mem_info_vram_used")
    vram_total=$(read_gpu_uint "$CARD_PATH/mem_info_vram_total")
    vram_mb=$((vram_used / 1048576))

    gtt_used=$(read_gpu_uint "$CARD_PATH/mem_info_gtt_used")
    gtt_total=$(read_gpu_uint "$CARD_PATH/mem_info_gtt_total")
    gtt_mb=$((gtt_used / 1048576))

    # Temperature (millidegrees -> degrees), power (microwatts -> watts),
    # voltage (millivolts -> volts); all from the same card's hwmon
    local edge power volt
    edge=$(fixed_point "$(sysfs_val "$HWMON_PATH/temp1_input")" 3 1)
    power=$(fixed_point "$(sysfs_val "$HWMON_PATH/power1_average")" 6 2)
    volt=$(fixed_point "$(sysfs_val "$HWMON_PATH/in0_input")" 3 3)

    # Runtime power status
    local rt
    rt=$(read_gpu_val "$CARD_PATH/power/runtime_status" "unknown")

    # Connected display connectors
    local connectors="" c st cname
    for c in /sys/class/drm/card*-*-*/status; do
        [ -r "$c" ] || continue
        st=$(<"$c")
        if [ "$st" = "connected" ]; then
            cname=${c%/status}
            cname=${cname##*/}
            connectors="$connectors$cname:$st "
        fi
    done

    fsync_line "$FD_CURRENT_SEGMENT" \
        "$now|busy=$busy|vram=$vram_mb|gtt=$gtt_mb|edge=$edge|power=$power|volt=$volt|rt=$rt|conn=$connectors"

    COUNTER=$((COUNTER + 1))
    if [ $((COUNTER % 24)) -eq 0 ]; then
        prune_async "$STREAM"
    fi
}

main() {
    flock_instance_guard "$FD_PID_DIR/freeze-diag-$STREAM.lock"
    write_pidfile "$PIDFILE"
    install_collector_traps "$STREAM" "$PIDFILE"

    # Pick the card first, then take temperature/power/voltage from that
    # same card's hwmon (an iGPU+dGPU system has two "amdgpu" hwmon chips).
    CARD_PATH=$(detect_card_path)
    FD_AMDGPU_CARD_PATH="$CARD_PATH"
    fd_resolve_hwmons
    HWMON_PATH=$(card_hwmon "$CARD_PATH" || true)
    HWMON_PATH="${HWMON_PATH:-$FD_AMDGPU_HWMON_PATH}"

    open_segment "$STREAM" "$SEGMENT"
    while true; do
        gpu_step 200>&-
        fd_sleep "$INTERVAL"
    done
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
    main "$@"
fi
