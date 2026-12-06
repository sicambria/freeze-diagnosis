#!/bin/bash
# diag-stop.sh — clean shutdown for freeze-diag
# Sends SIGTERM to the supervisor and all collectors (and everything they
# started), then SIGKILL to whatever is left, using the PIDs snapshotted
# before any signal was sent. Updates the session marker to "stopped".

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
source "$SCRIPT_DIR/diag.conf"
source "$FD_LIB/lib_common.sh"

echo "[$(date --iso-8601=seconds)] diag-stop: stopping all collectors" >> "$FD_LOGS/diag_events.log"

json_field() {
    grep -o "\"$2\": *\"[^\"]*\"" "$1" 2>/dev/null | head -1 | cut -d'"' -f4 || true
}

# A pidfile entry is ours only if the pid is numeric and its command line is
# a freeze-diag script (guards against stale files and recycled pids).
is_ours() {
    local pid="$1" cmd
    [[ "$pid" =~ ^[0-9]+$ ]] || return 1
    [ -r "/proc/$pid/cmdline" ] || return 1
    cmd=$(tr '\0' ' ' < "/proc/$pid/cmdline" 2>/dev/null) || return 1
    [[ "$cmd" == *collector_* || "$cmd" == *diag-start* ]]
}

# Signal a process and its group/children (sudo dmesg -w, journalctl -f, ...).
signal_tree() {
    local sig="$1" pid="$2" st pgrp
    if [ -r "/proc/$pid/stat" ] && { st=$(<"/proc/$pid/stat"); } 2>/dev/null; then
        st="${st##*) }"
        set -- $st
        pgrp="${3:-}"
        if [ "$pgrp" != "$pid" ]; then
            pkill -"$sig" -P "$pid" 2>/dev/null || true
            kill -"$sig" "$pid" 2>/dev/null || true
            return 0
        fi
    fi
    kill -"$sig" -- "-$pid" 2>/dev/null || true
    kill -"$sig" "$pid" 2>/dev/null || true
}

is_alive() {
    local pid="$1" st
    [ -r "/proc/$pid/stat" ] || return 1
    { st=$(<"/proc/$pid/stat"); } 2>/dev/null || return 1
    st="${st##*) }"
    [ "${st:0:1}" != "Z" ]
}

# ---- 1. Snapshot pids BEFORE signalling (pidfiles vanish as processes exit) ----
MAIN_PIDFILE="$FD_PID_DIR/freeze-diag-main.pid"
MAIN_PID=""
COLLECTOR_PIDS=()
LEGACY_MAIN_PIDS=()
PIDFILES=()
for pidf in "$FD_PID_DIR"/freeze-diag-*.pid; do
    [ -f "$pidf" ] || continue
    PIDFILES+=("$pidf")
    pid=$(cat "$pidf" 2>/dev/null) || continue
    [ -O "$pidf" ] || continue
    is_ours "$pid" || continue
    if [ "$pidf" = "$MAIN_PIDFILE" ]; then
        MAIN_PID="$pid"
    else
        COLLECTOR_PIDS+=("$pid")
    fi
done

# Pidfiles of older releases (/tmp, the old XDG location): same checks, plus
# pidfile and process must both belong to this user. Foreign ones are ignored
# and never deleted.
while IFS= read -r pidf; do
    [ -n "$pidf" ] || continue
    pid=$(cat "$pidf" 2>/dev/null) || continue
    is_ours "$pid" && [ -O "/proc/$pid" ] || continue
    PIDFILES+=("$pidf")
    case "$(tr '\0' ' ' < "/proc/$pid/cmdline" 2>/dev/null)" in
        *diag-start*) LEGACY_MAIN_PIDS+=("$pid") ;;
        *) COLLECTOR_PIDS+=("$pid") ;;
    esac
done < <(fd_legacy_pidfiles)

# Read session_id from file (written by diag-start.sh)
SESSION_ID=$(cat "$FD_PID_DIR/freeze-diag-session.id" 2>/dev/null || echo "")
CURRENT_BOOT=$(current_boot_id)

# ---- 2. TERM: supervisor first (so it stops restarting), then collectors ----
[ -n "$MAIN_PID" ] && signal_tree TERM "$MAIN_PID"
for pid in "${LEGACY_MAIN_PIDS[@]}"; do signal_tree TERM "$pid"; done
for pid in "${COLLECTOR_PIDS[@]}"; do signal_tree TERM "$pid"; done

# ---- 3. Mark the session stopped (atomic rename; only if still "running") ----
# Only the marker of the recorded session is touched; never fall back to the
# boot_id symlink, which points at an older session of this boot.
if [ -n "$SESSION_ID" ]; then
    SESSION_FILE=$(find_session_file "$SESSION_ID" 2>/dev/null) || SESSION_FILE=""
    if [ -n "$SESSION_FILE" ] && [ -f "$SESSION_FILE" ] && [ "$(json_field "$SESSION_FILE" status)" = "running" ]; then
        STARTED_AT=$(json_field "$SESSION_FILE" started_at)
        BOOT_ID=$(json_field "$SESSION_FILE" boot_id)
        cat > "$SESSION_FILE.tmp.$$" <<SESSIONEOF
{
  "boot_id": "${BOOT_ID:-$CURRENT_BOOT}",
  "session_id": "$SESSION_ID",
  "started_at": "${STARTED_AT:-unknown}",
  "status": "stopped",
  "stopped_at": "$(date --iso-8601=seconds)"
}
SESSIONEOF
        mv -f "$SESSION_FILE.tmp.$$" "$SESSION_FILE"
    fi
fi

# ---- 4. Wait (up to ~${FD_STOP_GRACE:-3}s) for graceful exit ----
GRACE_TICKS=$(( ${FD_STOP_GRACE:-3} * 10 ))
for ((i = 0; i < GRACE_TICKS; i++)); do
    alive=0
    for pid in $MAIN_PID "${LEGACY_MAIN_PIDS[@]}" "${COLLECTOR_PIDS[@]}"; do
        is_alive "$pid" && alive=1
    done
    [ "$alive" -eq 0 ] && break
    sleep 0.1
done

# ---- 5. KILL whatever is left from the saved list (and their trees) ----
# A survivor's whole tree is killed even if the leader already exited, since
# sudo/dmesg/journalctl children can outlive it and hold the flock.
for pid in $MAIN_PID "${LEGACY_MAIN_PIDS[@]}" "${COLLECTOR_PIDS[@]}"; do
    signal_tree KILL "$pid"
done

for pidf in "${PIDFILES[@]}"; do rm -f "$pidf"; done
rm -f "$FD_PID_DIR/freeze-diag-session.id"

echo "[$(date --iso-8601=seconds)] diag-stop: done" >> "$FD_LOGS/diag_events.log"
