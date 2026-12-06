#!/bin/bash
# collector_detailed.sh — 60-second full system snapshot
# Full meminfo, top processes, inotify owners, sockets, disk IO, D-state procs
# Usage: bash collector_detailed.sh
# Can also be sourced (tests): the main loop only runs when executed directly.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/lib_common.sh"

STREAM="detailed"
PIDFILE="$FD_PID_DIR/freeze-diag-$STREAM.pid"
INTERVAL="${FD_DETAILED_INTERVAL:-60}"
SEGMENT="${FD_DETAILED_SEGMENT:-3600}"

COUNTER=0

# Cumulative per-device I/O counters (real devices only, no loop/ram).
disk_counters() {
    awk '$3 !~ /^(loop|ram)/ {print $3,$4,$5,$6,$7,$8,$9,$10,$11,$12,$13}' /proc/diskstats 2>/dev/null | head -10
}

# Tasks in uninterruptible sleep. `ps` right-aligns the PID, so match the
# state column (first field) instead of anchoring on the line start.
dstate_procs() {
    local out
    out=$(ps -eo state=,pid=,wchan:32=,comm= 2>/dev/null | awk '$1 ~ /^D/' | head -10)
    echo "${out:-none}"
}

# One full snapshot.
detailed_step() {
    local NOW NOW_ISO
    NOW=$(ts_epoch)
    NOW_ISO=$(ts_iso)

    if should_roll_segment "$SEGMENT"; then
        open_segment "$STREAM" "$SEGMENT"
    fi

    {
        echo "=== SNAPSHOT $NOW $NOW_ISO ==="

        # Full memory info
        echo "--- MEMINFO ---"
        cat /proc/meminfo 2>/dev/null || echo "N/A"

        echo "--- VMSTAT (key fields) ---"
        grep -E '^(oom_kill|pgpgin|pgpgout|pswpin|pswpout|nr_dirty|nr_writeback|nr_inactive_anon|nr_active_anon|nr_inactive_file|nr_active_file|nr_unevictable)' /proc/vmstat 2>/dev/null || echo "N/A"

        echo "--- BUDDYINFO ---"
        head -5 /proc/buddyinfo 2>/dev/null || echo "N/A"

        echo "--- SLABINFO (top 20) ---"
        if [ -r /proc/slabinfo ]; then
            { head -2 /proc/slabinfo; tail -n +3 /proc/slabinfo | sort -k3,3 -rn | head -20; } 2>/dev/null
        else
            echo "N/A (/proc/slabinfo is root-only)"
        fi

        echo "--- TOP PROCESSES (RSS) ---"
        ps -eo pid,ppid,state,rss,vsz,pcpu,pmem,etime,comm --no-headers --sort=-rss 2>/dev/null | head -30

        echo "--- INOTIFY OWNERS ---"
        if [ $((COUNTER % 5)) -eq 0 ]; then
            find /proc/[0-9]*/fd -lname 'anon_inode:inotify' 2>/dev/null | \
                awk -F/ '{print $3}' | sort | uniq -c | sort -rn | head -15 | \
                while read -r count pid; do
                    comm=$(ps -p "$pid" -o comm= 2>/dev/null || echo "?")
                    echo "  $count watches: pid=$pid comm=$comm"
                done
        else
            echo "  (skipped, runs every 5 cycles)"
        fi

        echo "--- SOCKETS ---"
        ss -s 2>/dev/null || echo "N/A"

        echo "--- DISK IO (cumulative counters since boot, not rates) ---"
        echo "Device reads_done reads_merged sectors_read ms_reading writes_done writes_merged sectors_written ms_writing ios_in_progress ms_io"
        disk_counters

        echo "--- DISK USAGE ---"
        df -h / /home 2>/dev/null || echo "N/A"

        echo "--- D-STATE PROCESSES ---"
        echo "state pid wchan comm"
        dstate_procs

        echo "--- CPU INFO ---"
        grep -E '^cpu MHz|^model name|^processor' /proc/cpuinfo 2>/dev/null | head -3 || echo "N/A"

        echo "--- IRQ COUNTS (top 15) ---"
        grep -v '^ *0:' /proc/interrupts 2>/dev/null | awk '{sum=0; for(i=2;i<=NF;i++) sum+=$i; if(sum>0) print sum, $0}' | sort -rn | head -15 || echo "N/A"

        echo "--- DISPLAY SERVER ---"
        XORG_PID=$(pgrep -x Xorg 2>/dev/null || echo "")
        if [ -n "$XORG_PID" ]; then
            XORG_INFO=$(proc_info "$XORG_PID" "rss,vsz,pcpu,pmem,etime" 2>/dev/null || echo "N/A")
            echo "  Xorg: pid=$XORG_PID info=$XORG_INFO"
            echo "  Xorg log tail: $(tail -1 /var/log/Xorg.0.log 2>/dev/null || echo 'N/A')"
        else
            echo "  Xorg: NOT_RUNNING"
            echo "  Xorg log tail: $(tail -1 /var/log/Xorg.0.log 2>/dev/null || echo 'N/A')"
        fi
        if command -v loginctl &>/dev/null; then
            echo "  Sessions:"
            loginctl list-sessions --no-legend 2>/dev/null | while read -r s uid user seat tty; do
                echo "    session=$s uid=$uid user=$user seat=$seat"
            done
        fi

        echo "=== END SNAPSHOT $NOW ==="
        echo ""
    } >> "$FD_CURRENT_SEGMENT"

    # Durable flush — snapshots must survive an instant kernel death
    sync_file "$FD_CURRENT_SEGMENT"

    COUNTER=$((COUNTER + 1))
    if [ $((COUNTER % 5)) -eq 0 ]; then
        prune_async "$STREAM"
    fi
}

main() {
    flock_instance_guard "$FD_PID_DIR/freeze-diag-$STREAM.lock"
    write_pidfile "$PIDFILE"
    install_collector_traps "$STREAM" "$PIDFILE"

    open_segment "$STREAM" "$SEGMENT"
    while true; do
        detailed_step 200>&-
        fd_sleep "$INTERVAL"
    done
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
    main "$@"
fi
