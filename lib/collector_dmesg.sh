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
# re-record old events as if new. The last recorded raw line of each stream
# (plus the boot id) is persisted in $FD_LOGS/dmesg.state.<tag>, rewritten
# after every recorded line. It does not depend on segment rotation, on how
# long the collector ran, or on whether the latest run recorded anything: the
# state only resets when the boot id changes. Replayed lines are recognised
# by UTC-normalised time (no local time / DST dependence) plus, within the
# same microsecond/second, the text of the last recorded line (compared without its timestamp, whose
# offset can differ after a DST change).

# iso_to_us <stamp>: sets REPLY to microseconds since the epoch (UTC) for
# "2026-01-01T10:00:00,000001+00:00" (dmesg) or "2026-01-01T10:00:03+0100"
# (journalctl short-iso). Returns 1 if not such a stamp. Pure bash.
iso_to_us() {
    local re='^([0-9]{4})-([0-9]{2})-([0-9]{2})T([0-9]{2}):([0-9]{2}):([0-9]{2})([.,]([0-9]+))?(Z|([+-])([0-9]{2}):?([0-9]{2}))?$'
    [[ "$1" =~ $re ]] || return 1
    local y=$((10#${BASH_REMATCH[1]})) mo=$((10#${BASH_REMATCH[2]})) d=$((10#${BASH_REMATCH[3]}))
    local frac="${BASH_REMATCH[8]:-}000000" off=0
    frac=${frac:0:6}
    if [ -n "${BASH_REMATCH[10]}" ]; then
        off=$(( 10#${BASH_REMATCH[11]} * 3600 + 10#${BASH_REMATCH[12]} * 60 ))
        [ "${BASH_REMATCH[10]}" = "-" ] && off=$((-off))
    fi
    [ "$mo" -le 2 ] && y=$((y - 1))
    local era=$((y / 400)) yoe doy days
    yoe=$((y - era * 400))
    doy=$(( (153 * ((mo + 9) % 12) + 2) / 5 + d - 1 ))
    days=$(( era * 146097 + yoe * 365 + yoe / 4 - yoe / 100 + doy - 719468 ))
    REPLY=$(( (days * 86400 + 10#${BASH_REMATCH[4]} * 3600 + 10#${BASH_REMATCH[5]} * 60 + 10#${BASH_REMATCH[6]} - off) * 1000000 + 10#$frac ))
}

# Writer for one input stream (stdin). It rotates segments itself: a
# pipeline's `while read` loop is its own subshell, so the rollover done by
# the sync loop is invisible to it and every line would otherwise end up in
# the first segment forever.
# stream_reader <tag> [boot_id]
stream_reader() {
    local tag="$1" boot="${2:-}" line rc us sb="" skip_line="" skip_us=""
    local state="$FD_LOGS/dmesg.state.$tag"
    [ -n "$boot" ] || boot=$(current_boot_id)
    FD_CURRENT_SEGMENT=""
    FD_SEGMENT_OPENED_AT=0
    open_segment "$STREAM" "$SEGMENT"
    if [ -r "$state" ]; then
        { IFS= read -r sb; IFS= read -r skip_line; } < "$state" 2>/dev/null || true
        if [ "$sb" = "boot=$boot" ] && iso_to_us "${skip_line%% *}"; then
            skip_us=$REPLY
        fi
    fi
    while true; do
        if IFS= read -r -t 10 line; then
            if iso_to_us "${line%% *}"; then
                us=$REPLY
                if [ -n "$skip_us" ]; then
                    if [ "$us" -lt "$skip_us" ]; then
                        continue
                    elif [ "$us" -eq "$skip_us" ]; then
                        # Same instant as the last recorded line: replay up to
                        # and including that exact line, new lines after it.
                        [ "${line#* }" = "${skip_line#* }" ] && skip_us=""
                        continue
                    fi
                    skip_us=""
                fi
            else
                us=""
            fi
            if should_roll_segment "$SEGMENT"; then
                open_segment "$STREAM" "$SEGMENT"
            fi
            fsync_line "$FD_CURRENT_SEGMENT" "$tag: $line @rcv=$(ts_epochns)"
            [ -z "$us" ] || printf 'boot=%s\n%s\n' "$boot" "$line" > "$state" 2>/dev/null || true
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

    [ "$have_sudo" -eq 1 ] && set_amdgpu_debug_mask

    # Start marker
    fsync_line "$FD_CURRENT_SEGMENT" "--- COLLECTOR START $(ts_iso) epoch=$(ts_epoch) boot=$boot sudo=$have_sudo ---"

    sync_loop 200>&- &
    local keeper=$!

    if [ "$have_sudo" -eq 1 ]; then
        # Capture dmesg (continuous). fsync per line: kernel messages are
        # rare and the last ones before a panic are precisely the evidence we
        # need — an unsynced page cache line dies with the kernel.
        $FD_DMESG_CMD 2>/dev/null 200>&- | stream_reader D "$boot" 200>&- &
        keeper=$!

        # Capture journal (continuous, warning-and-above only — low volume).
        # Its errors go into the stream, and its end is logged: a failing
        # journal reader must neither stop the kernel stream nor go unnoticed.
        {
            $FD_JOURNAL_CMD 2>&1 200>&- | stream_reader J "$boot" 200>&-
            echo "[$(ts_iso)] dmesg: journal reader ended (kernel stream continues)" >> "$FD_LOGS/diag_events.log"
        } 200>&- &
    fi

    # Wait for the kernel stream (or, without sudo, the sync loop) to end,
    # then stop the rest; the supervisor restarts this collector.
    wait "$keeper" 2>/dev/null || true
    cleanup_bg_jobs
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
    main "$@"
fi
