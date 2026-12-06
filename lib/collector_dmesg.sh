#!/bin/bash
# collector_dmesg.sh — continuous kernel + systemd log capture
# Runs dmesg -w and journalctl -f via sudo -n and records both into the
# timestamped "dmesg" stream. Needs the sudoers rules installed by
# `diag-start.sh --install`; without them only SYNCPOINT/X:/L: lines are kept.
# Usage: bash collector_dmesg.sh
# Can also be sourced (tests): the main loop only runs when executed directly.
#
# Line formats (one line per record, fsynced):
#   D: <dmesg --time-format iso line> @rcv=<epoch.frac>
#   J: <journalctl -o short-iso line> @rcv=<epoch.frac>
#   X: ... / L: ... / --- SYNCPOINT <iso> --- / --- COLLECTOR START ... ---
# The "@rcv=" suffix is the wall-clock time at which the collector received
# the line. dmesg's own ISO timestamps are boot time + monotonic clock and
# drift by the total suspended time after a suspend/resume; @rcv= is the
# reliable time for correlating with the other streams.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/lib_common.sh"

STREAM="dmesg"
PIDFILE="$FD_PID_DIR/freeze-diag-$STREAM.pid"
SEGMENT="${FD_DMESG_SEGMENT:-900}"
FD_MAIN_PID=$$          # collector main shell (children poll it to self-exit)
SYNC_INTERVAL=30
PRUNE_EVERY=20          # sync cycles between prune runs (20 x 30 s = 10 min)

cleanup_bg_jobs() {
    jobs -p | xargs -r kill 2>/dev/null
    wait 2>/dev/null
}

# Record last line of Xorg log (detects clean shutdown vs crash)
record_xorg_status() {
    local xorg_log="/var/log/Xorg.0.log"
    if [ -r "$xorg_log" ]; then
        local xorg_last xorg_pid
        xorg_last=$(tail -1 "$xorg_log" 2>/dev/null || echo "unreadable")
        xorg_pid=$(pgrep -x Xorg 2>/dev/null || echo "dead")
        echo "X: xorg_exit_status=$xorg_last|xorg_pid=$xorg_pid" >> "$FD_CURRENT_SEGMENT" 2>/dev/null
    fi
    # Logind sessions
    if command -v loginctl &>/dev/null; then
        local sessions
        sessions=$(loginctl list-sessions --no-legend 2>/dev/null | awk '{printf "%s:%s;", $1, $3}' | tr -d '\n')
        echo "L: sessions=$sessions" >> "$FD_CURRENT_SEGMENT" 2>/dev/null
    fi
}

# Replay guard. `dmesg -w` first prints the whole ring buffer and
# `journalctl -f` the last 10 lines, so every collector restart would
# re-record old events as if new. Within the same boot, the first token (ISO
# timestamp) of the last recorded "<tag>: " line tells the reader which lines
# it has already seen.
# last_recorded_token <tag> <boot_id>   -> token (or empty)
last_recorded_token() {
    local tag="$1" boot="$2" f l tok="" marker_boot="" f_tok f_marker
    local files
    files=$(find "$FD_LOGS" -maxdepth 1 -name 'dmesg_????????_??????.log' -type f 2>/dev/null | sort -r | head -3)
    for f in $files; do
        f_tok=""; f_marker=""
        while IFS= read -r l; do
            case "$l" in
                "--- COLLECTOR START "*)
                    f_marker=${l##*boot=}; f_marker=${f_marker%% *}
                    f_tok="" ;;    # tokens before a start marker are older replays
                "$tag: "*)
                    f_tok=${l#"$tag: "}; f_tok=${f_tok%% *} ;;
            esac
        done < <(tail -n 400 "$f" 2>/dev/null)
        [ -z "$tok" ] && [ -z "$marker_boot" ] && tok="$f_tok"
        [ -z "$marker_boot" ] && marker_boot="$f_marker"
        [ -n "$marker_boot" ] && break
    done
    # Only trust it when the last recorded start belongs to this boot
    if [ -n "$tok" ] && [ "$marker_boot" = "$boot" ]; then
        echo "$tok"
    fi
}

# Writer for one input stream (stdin). It rotates segments itself: a
# pipeline's `while read` loop is its own subshell, so the rollover done by
# the sync loop is invisible to it and every line would otherwise end up in
# the first segment forever.
# stream_reader <tag> [skip_before_token]
stream_reader() {
    local tag="$1" skip="${2:-}" line first rc
    FD_CURRENT_SEGMENT=""
    FD_SEGMENT_OPENED_AT=0
    open_segment "$STREAM" "$SEGMENT"
    while true; do
        if IFS= read -r -t 10 line; then
            first=${line%% *}
            if [ -n "$skip" ]; then
                # Replay of an already-recorded line? (same boot, older ISO stamp)
                if [[ "$first" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T ]] && [[ "$first" < "$skip" ]]; then
                    continue
                fi
                [[ "$first" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T ]] && skip=""
            fi
            if should_roll_segment "$SEGMENT"; then
                open_segment "$STREAM" "$SEGMENT"
            fi
            fsync_line "$FD_CURRENT_SEGMENT" "$tag: $line @rcv=$(ts_epochns)"
        else
            rc=$?
            if [ "$rc" -gt 128 ]; then
                # read timeout: stop if the collector (main shell) is gone
                kill -0 "$FD_MAIN_PID" 2>/dev/null || break
                continue
            fi
            break   # EOF: the producer ended
        fi
    done
}

# Periodic SYNCPOINT / Xorg / logind records, rollover and pruning.
sync_loop() {
    local n=0
    FD_CURRENT_SEGMENT=""
    FD_SEGMENT_OPENED_AT=0
    open_segment "$STREAM" "$SEGMENT"
    while kill -0 "$FD_MAIN_PID" 2>/dev/null; do
        fd_sleep "$SYNC_INTERVAL"
        if should_roll_segment "$SEGMENT"; then
            open_segment "$STREAM" "$SEGMENT"
        fi
        echo "--- SYNCPOINT $(ts_iso) ---" >> "$FD_CURRENT_SEGMENT" 2>/dev/null
        record_xorg_status
        sync_file "$FD_CURRENT_SEGMENT"
        n=$((n + 1))
        if [ $((n % PRUNE_EVERY)) -eq 0 ]; then
            prune_async "$STREAM"
        fi
    done
}

# Set amdgpu debug_mask (needs the sudoers tee rule). Logs the outcome.
set_amdgpu_debug_mask() {
    local mask="${FD_AMDGPU_DEBUG_MASK:-1}"
    [ "$mask" -gt 0 ] 2>/dev/null || return 0
    if echo "$mask" | eval "$FD_AMDGPU_DEBUG_MASK_CMD" > /dev/null 2>&1; then
        echo "[$(ts_iso)] dmesg: amdgpu debug_mask set to $mask" >> "$FD_LOGS/diag_events.log"
    else
        echo "[$(ts_iso)] dmesg: could not set amdgpu debug_mask (non-fatal)" >> "$FD_LOGS/diag_events.log"
    fi
}

# Passwordless sudo for exactly the commands we run? Probe with the real
# dmesg command (not `sudo -n true`, which sudoers does not allow).
sudo_capture_available() {
    ${FD_DMESG_PROBE_CMD:-sudo -n /usr/bin/dmesg --time-format iso} > /dev/null 2>&1
}

main() {
    flock_instance_guard "$FD_PID_DIR/freeze-diag-$STREAM.lock"
    write_pidfile "$PIDFILE"
    install_collector_traps "$STREAM" "$PIDFILE" cleanup_bg_jobs

    open_segment "$STREAM" "$SEGMENT"
    local boot
    boot=$(current_boot_id)

    local have_sudo=0
    if sudo_capture_available; then
        have_sudo=1
    else
        echo "[$(ts_iso)] dmesg: sudo not available (passwordless sudo not configured)" >> "$FD_LOGS/diag_events.log"
        echo "[$(ts_iso)] dmesg: dmesg+journal capture DISABLED" >> "$FD_LOGS/diag_events.log"
    fi

    local last_d="" last_j=""
    if [ "$have_sudo" -eq 1 ]; then
        last_d=$(last_recorded_token D "$boot")
        last_j=$(last_recorded_token J "$boot")
        set_amdgpu_debug_mask
    fi

    # Start marker (after the replay guard looked at the previous one)
    fsync_line "$FD_CURRENT_SEGMENT" "--- COLLECTOR START $(ts_iso) epoch=$(ts_epoch) boot=$boot sudo=$have_sudo ---"

    sync_loop 200>&- &

    if [ "$have_sudo" -eq 1 ]; then
        # Capture dmesg (continuous). fsync per line: kernel messages are
        # rare and the last ones before a panic are precisely the evidence we
        # need — an unsynced page cache line dies with the kernel.
        $FD_DMESG_CMD 2>/dev/null 200>&- | stream_reader D "$last_d" 200>&- &

        # Capture journal (continuous, warn-and-above only — low volume)
        $FD_JOURNAL_CMD 2>/dev/null 200>&- | stream_reader J "$last_j" 200>&- &
    fi

    # Wait for any worker to die, then stop the rest (the supervisor
    # restarts this collector). Without sudo only the sync loop runs and this
    # simply keeps the process (and its pidfile) alive.
    wait -n 2>/dev/null || true
    cleanup_bg_jobs
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
    main "$@"
fi
