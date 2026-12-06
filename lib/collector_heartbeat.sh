#!/bin/bash
# collector_heartbeat.sh — 1-second durable heartbeat
# Usage: bash collector_heartbeat.sh
# Can also be sourced (tests): the main loop only runs when executed directly.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/lib_common.sh"

STREAM="heartbeat"
PIDFILE="$FD_PID_DIR/freeze-diag-$STREAM.pid"
INTERVAL="${FD_HEARTBEAT_INTERVAL:-1}"
SEGMENT="${FD_HEARTBEAT_SEGMENT:-600}"
COUNTER=0

# One heartbeat: roll the segment if due, write one durable line.
heartbeat_step() {
    local now line
    now=$(ts_epochns)
    line="$now HEARTBEAT $COUNTER"

    if should_roll_segment "$SEGMENT"; then
        open_segment "$STREAM" "$SEGMENT"
    fi

    durable_line "$FD_CURRENT_SEGMENT" "$line"

    COUNTER=$((COUNTER + 1))

    # Periodic cleanup every 60 beats
    if [ $((COUNTER % 60)) -eq 0 ]; then
        prune_async "$STREAM"
    fi
}

main() {
    # The flock is the single authoritative instance guard (released by the
    # kernel on any exit, including SIGKILL); a pidfile check after it could
    # only produce false "already running" results from a recycled PID.
    flock_instance_guard "$FD_PID_DIR/freeze-diag-$STREAM.lock"
    write_pidfile "$PIDFILE"
    install_collector_traps "$STREAM" "$PIDFILE"

    open_segment "$STREAM" "$SEGMENT"
    while true; do
        heartbeat_step 200>&-
        fd_sleep "$INTERVAL"
    done
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
    main "$@"
fi
