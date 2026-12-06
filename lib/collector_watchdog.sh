#!/bin/bash
# collector_watchdog.sh — 10-second per-process monitoring
# Tracks opencode, kilo-cli and child processes
# Usage: bash collector_watchdog.sh
# Can also be sourced (tests): the main loop only runs when executed directly.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/lib_common.sh"

STREAM="watchdog"
PIDFILE="$FD_PID_DIR/freeze-diag-$STREAM.pid"
INTERVAL="${FD_WATCHDOG_INTERVAL:-10}"
SEGMENT="${FD_WATCHDOG_SEGMENT:-600}"

COUNTER=0

collect_for_pid() {
    local pid="$1" label="$2" now="$3"
    [ -z "$pid" ] && return 1

    local info
    info=$(proc_info "$pid" "state,rss,vsz,pcpu,pmem,nlwp,etime" 2>/dev/null | tr -d '\n\r')
    [ -z "$info" ] && return 1

    local state rss vsz pcpu pmem threads etime
    read -r state rss vsz pcpu pmem threads etime <<< "$info"

    local fds inotify dri fd_stats
    fd_stats=$(proc_fd_stats "$pid" 2>/dev/null || echo "NA NA NA")
    read -r fds inotify dri <<< "$fd_stats"

    [[ "$rss" =~ ^[0-9]+$ ]] || rss=0
    [[ "$vsz" =~ ^[0-9]+$ ]] || vsz=0
    local rss_mb vsz_mb
    rss_mb="$((rss / 1024)).$(( (rss % 1024) * 10 / 1024 ))"
    vsz_mb="$((vsz / 1024)).$(( (vsz % 1024) * 10 / 1024 ))"

    # Children as "pid,comm;" records. comm is the last ps column and may
    # contain spaces; separators inside it become '_'.
    local children="" cpid ccomm
    while read -r cpid ccomm; do
        [ -n "$cpid" ] || continue
        ccomm=${ccomm//[ |;,]/_}
        children+="$cpid,$ccomm;"
    done < <(ps --ppid "$pid" -o pid=,comm= --no-headers 2>/dev/null)

    printf '%s|target=%s|pid=%s|st=%s|rss=%s|vsz=%s|cpu=%s|mem=%s|thr=%s|fd=%s|inot=%s|dri=%s|etime=%s|children=%s\n' \
        "$now" "$label" "$pid" "$state" "$rss_mb" "$vsz_mb" "$pcpu" "$pmem" "$threads" "$fds" "$inotify" "$dri" "$etime" "$children"
}

# One sample of all configured targets.
watchdog_step() {
    local now target pids pid line any_found=0
    now=$(ts_epoch)

    if should_roll_segment "$SEGMENT"; then
        open_segment "$STREAM" "$SEGMENT"
    fi

    for target in $FD_TARGETS; do
        pids=$(find_target_pids "$target")
        if [ -z "$pids" ]; then
            echo "$now|target=$target|status=NOT_FOUND" >> "$FD_CURRENT_SEGMENT"
        else
            for pid in $pids; do
                line=$(collect_for_pid "$pid" "$target" "$now")
                if [ -n "$line" ]; then
                    echo "$line" >> "$FD_CURRENT_SEGMENT"
                    any_found=1
                fi
            done
        fi
    done

    if [ "$any_found" -eq 0 ]; then
        echo "$now|status=NO_TARGETS" >> "$FD_CURRENT_SEGMENT"
    fi

    # One fdatasync per cycle: an instant kernel death must not lose
    # the final samples — that window is exactly what the RCA needs.
    sync_file "$FD_CURRENT_SEGMENT"

    COUNTER=$((COUNTER + 1))
    if [ $((COUNTER % 12)) -eq 0 ]; then
        prune_async "$STREAM"
    fi
}

main() {
    flock_instance_guard "$FD_PID_DIR/freeze-diag-$STREAM.lock"
    write_pidfile "$PIDFILE"
    install_collector_traps "$STREAM" "$PIDFILE"

    open_segment "$STREAM" "$SEGMENT"
    while true; do
        watchdog_step 200>&-
        fd_sleep "$INTERVAL"
    done
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
    main "$@"
fi
