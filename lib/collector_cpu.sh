#!/bin/bash
# collector_cpu.sh — 2-second CPU frequency / boost / taint sampler
#
# Purpose (born from the 2026-06 RCA): crashes correlated with bursty
# frequency/voltage transients (process-spawn storms). This stream records,
# at death-minus-seconds resolution:
#   - per-CPU scaling_cur_freq summarized as min/avg/max MHz + #cores >90% max
#   - turbo boost on/off (cpufreq/boost)
#   - /proc/sys/kernel/tainted — flips the moment an oops happens, so a
#     pre-panic oops is visible here even if nothing else got persisted
#   - amd_pstate status + policy0 governor (once per segment)
# Usage: bash collector_cpu.sh
# Can also be sourced (tests): the main loop only runs when executed directly.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/lib_common.sh"

STREAM="cpu"
PIDFILE="$FD_PID_DIR/freeze-diag-$STREAM.pid"
INTERVAL="${FD_CPU_INTERVAL:-2}"
SEGMENT="${FD_CPU_SEGMENT:-600}"

COUNTER=0
HEADER_WRITTEN=0

BOOST_PATH=/sys/devices/system/cpu/cpufreq/boost
PSTATE_PATH=/sys/devices/system/cpu/amd_pstate/status
GOV_PATH=/sys/devices/system/cpu/cpufreq/policy0/scaling_governor
CPUFREQ_GLOB="/sys/devices/system/cpu/cpufreq/policy*/scaling_cur_freq"
HW_MAX=0

write_header() {
    local gov pstate
    gov=$(sysfs_val "$GOV_PATH")
    pstate=$(sysfs_val "$PSTATE_PATH")
    fsync_line "$FD_CURRENT_SEGMENT" \
        "# governor=${gov:-?} amd_pstate=${pstate:-?} cpuinfo_max_khz=$HW_MAX"
}

# One sample.
cpu_step() {
    local now
    now=$(ts_epoch)

    if should_roll_segment "$SEGMENT"; then
        open_segment "$STREAM" "$SEGMENT"
        HEADER_WRITTEN=0
    fi
    if [ "$HEADER_WRITTEN" -eq 0 ]; then
        write_header
        HEADER_WRITTEN=1
    fi

    # Per-CPU current frequency: min/avg/max + count near hardware max.
    # Pure-bash loop over sysfs, no subprocesses in the hot path.
    local fmin=99999999 fmax=0 fsum=0 n=0 nhi=0 favg f khz
    local hi_threshold=$((HW_MAX * 9 / 10))
    # shellcheck disable=SC2086
    for f in $CPUFREQ_GLOB; do
        [ -r "$f" ] || continue
        read -r khz 2>/dev/null < "$f" || continue
        [[ "$khz" =~ ^[0-9]+$ ]] || continue
        n=$((n + 1)); fsum=$((fsum + khz))
        [ "$khz" -lt "$fmin" ] && fmin=$khz
        [ "$khz" -gt "$fmax" ] && fmax=$khz
        [ "$hi_threshold" -gt 0 ] && [ "$khz" -ge "$hi_threshold" ] && nhi=$((nhi + 1))
    done
    if [ "$n" -gt 0 ]; then
        favg=$((fsum / n / 1000)); fmin=$((fmin / 1000)); fmax=$((fmax / 1000))
    else
        favg=0; fmin=0; fmax=0
    fi

    local boost taint
    boost=$(sysfs_val "$BOOST_PATH"); boost=${boost:-?}
    taint=$(sysfs_val /proc/sys/kernel/tainted); taint=${taint:-?}

    fsync_line "$FD_CURRENT_SEGMENT" \
        "$now|fmin=$fmin|favg=$favg|fmax=$fmax|ncpu=$n|nhi=$nhi|boost=$boost|taint=$taint"

    COUNTER=$((COUNTER + 1))
    if [ $((COUNTER % 150)) -eq 0 ]; then
        prune_async "$STREAM"
    fi
}

main() {
    flock_instance_guard "$FD_PID_DIR/freeze-diag-$STREAM.lock"
    write_pidfile "$PIDFILE"
    install_collector_traps "$STREAM" "$PIDFILE"

    HW_MAX=$(sysfs_val /sys/devices/system/cpu/cpufreq/policy0/cpuinfo_max_freq)
    [[ "$HW_MAX" =~ ^[0-9]+$ ]] || HW_MAX=0

    open_segment "$STREAM" "$SEGMENT"
    while true; do
        cpu_step 200>&-
        fd_sleep "$INTERVAL"
    done
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
    main "$@"
fi
