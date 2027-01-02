#!/bin/bash
# lib_common.sh — shared functions for freeze-diag collectors
# Source: source "$FD_LIB/lib_common.sh"

if [ -z "${_FD_COMMON_LOADED:-}" ]; then
    _FD_COMMON_LOADED=1
else
    return 0
fi

# Source config if not already sourced. Check FD_LOGS (not FD_ROOT):
# FD_ROOT alone in the environment must not skip the config, or every
# derived path (FD_LOGS, FD_LIB, ...) would be empty and writes would
# target "/".
if [ -z "${FD_LOGS:-}" ]; then
    _cfg="$(dirname "$(dirname "${BASH_SOURCE[0]:-$0}")")/diag.conf"
    [ -f "$_cfg" ] && source "$_cfg"
fi

# Fixed C locale: EPOCHREALTIME and printf use the locale's decimal separator
# (hu_HU would write 1796564764,709245) and string comparisons in collectors
# must be locale-independent.
export LC_ALL=C

# NOTE: collectors deliberately do not use `set -e`: a transient sysfs/proc
# read failure must never stop a recorder. Libraries never set shell options.

# ---- Timestamp helpers (bash builtins when possible) ----
# printf '%(fmt)T' requires bash 4.2+; EPOCHREALTIME requires bash 5.0+
ts_epoch()   { printf '%(%s)T' -1; }
ts_iso()     { printf '%(%Y-%m-%dT%H:%M:%S%z)T' -1; }
ts_dt()      { printf '%(%Y%m%d_%H%M%S)T' -1; }
if [ "${BASH_VERSINFO:-0}" -ge 5 ] 2>/dev/null; then
    ts_epochns() { echo "${EPOCHREALTIME/,/.}"; }
else
    ts_epochns() { date +%s.%N; }
fi

# ---- Boot ID ----
current_boot_id() {
    cat /proc/sys/kernel/random/boot_id 2>/dev/null || echo "unknown"
}

# ---- Atomic fsync'd single-line write ----
# fsync_line <file> <line>
# Opens file with O_APPEND, writes line + newline, fsyncs, closes.
# Returns 0 on success, 1 on failure.
fsync_line() {
    local file="$1" line="$2"
    printf '%s\n' "$line" >> "$file" 2>/dev/null || return 1
    sync_file "$file"
    return 0
}

# ---- Durably flush an already-written file ----
# sync -d = fdatasync(2) on just this file (much cheaper than syncing
# the whole filesystem); falls back for old coreutils.
sync_file() {
    local file="$1"
    sync -d -- "$file" 200>&- 2>/dev/null || sync -f -- "$(dirname "$file")" 200>&- 2>/dev/null || true
}

# ---- Durable heartbeat (strongest guarantee) ----
# Uses dd with oflag=append,dsync — one syscall that writes and syncs
durable_line() {
    local file="$1" line="$2"
    printf '%s\n' "$line" | dd of="$file" oflag=append,dsync conv=notrunc status=none 200>&- 2>/dev/null
}

# ---- Open segment file for a stream ----
# open_segment <stream_name> <interval_seconds>
# Sets global: FD_CURRENT_SEGMENT=<path> FD_SEGMENT_OPENED_AT=<epoch>
# Creates new segment file with timestamp in name.
FD_CURRENT_SEGMENT=""
FD_SEGMENT_OPENED_AT=0

open_segment() {
    local stream="$1" interval="${2:-600}"
    local now ts_path
    now=$(ts_epoch)
    local boundary=$(( (now / interval) * interval ))
    # Segment names are UTC (<stream>_YYYYMMDD_HHMMSS.log): local time repeats
    # an hour at the DST fall-back and the second pass would append to the
    # first pass's file with timestamps going backwards.
    TZ=UTC printf -v ts_path '%(%Y%m%d_%H%M%S)T' "$boundary"
    FD_CURRENT_SEGMENT="$FD_LOGS/${stream}_${ts_path}.log"
    FD_SEGMENT_OPENED_AT=$boundary
    mkdir -p "$FD_LOGS" 2>/dev/null
    if [ ! -e "$FD_CURRENT_SEGMENT" ]; then
        touch "$FD_CURRENT_SEGMENT" 2>/dev/null
        # Make the new directory entry durable, not just file contents
        sync -f -- "$FD_LOGS" 2>/dev/null || true
    fi
}

# Check if we should roll to a new segment
should_roll_segment() {
    local interval="${1:-600}"
    local now boundary
    now=$(ts_epoch)
    boundary=$(( (now / interval) * interval ))
    [ "$boundary" -gt "$FD_SEGMENT_OPENED_AT" ]
}

# ---- Cleanup old segments ----
# Single find process instead of a per-file bash loop: with long
# retention (90 days) the logs dir holds tens of thousands of segments
# and a glob+stat loop would burn CPU every collector cycle.
cleanup_old_segments() {
    local stream="${1:-*}" retention_min="${2:-$FD_RETENTION_MINUTES}"
    find "$FD_LOGS" -maxdepth 1 -name "${stream}_????????_??????.log" \
        -type f -mmin "+${retention_min}" -delete 2>/dev/null
}

# ---- Global size check and prune ----
SIZE_PRUNE_LOCK="$FD_PID_DIR/freeze-diag-prune.lock"
PRUNE_RUN_LOCK="$FD_PID_DIR/freeze-diag-prune-run.lock"
PRUNE_STAMP="$FD_PID_DIR/freeze-diag-prune.stamp"

# Retention + size pruning, throttled: every collector asks, but at most one
# run per FD_PRUNE_INTERVAL (default 10 min) happens, and only one runner at a
# time (flock). The cheap pre-check below uses only bash builtins, so a
# throttled call costs no process. The run is detached from the collector's
# instance lock (fd 200) so a lingering prune job can never keep a dead
# collector's lock held and block its restart.
# prune_async <stream>   (the stream argument is kept for callers; pruning
# covers all streams in one find, so scanning cost is paid once per interval)
prune_async() {
    local last=0 now
    printf -v now '%(%s)T' -1
    [ -r "$PRUNE_STAMP" ] && read -r last < "$PRUNE_STAMP" 2>/dev/null
    [[ "$last" =~ ^[0-9]+$ ]] || last=0
    [ $((now - last)) -ge "${FD_PRUNE_INTERVAL:-600}" ] || return 0
    ( prune_once ) 200>&- &
}

# Single-runner body of prune_async (also callable directly).
prune_once() {
    local last=0 now
    { exec 202>"$PRUNE_RUN_LOCK"; } 2>/dev/null || return 0
    flock -n 202 2>/dev/null || return 0
    printf -v now '%(%s)T' -1
    [ -r "$PRUNE_STAMP" ] && read -r last < "$PRUNE_STAMP" 2>/dev/null
    [[ "$last" =~ ^[0-9]+$ ]] || last=0
    [ $((now - last)) -ge "${FD_PRUNE_INTERVAL:-600}" ] || return 0
    printf '%s\n' "$now" > "$PRUNE_STAMP" 2>/dev/null || true
    cleanup_old_segments "*"
    size_check_and_prune
}

size_check_and_prune() {
    local max_mb="${1:-$FD_MAX_DISK_MB}"
    local total_kb target_kb
    # Mutex: only one prune at a time
    { exec 201>"$SIZE_PRUNE_LOCK"; } 2>/dev/null || return 0
    if ! flock -n 201 2>/dev/null; then
        return 0
    fi

    total_kb=$(du -s --block-size=1K "$FD_LOGS" 2>/dev/null | awk '{print $1}')
    [ -z "$total_kb" ] && return 0
    local max_kb=$((max_mb * 1024))
    [ "$total_kb" -le "$max_kb" ] && return 0
    target_kb=$((max_kb * 70 / 100))
    # Delete oldest files first (by mtime, across all streams).
    # One listing with sizes — no du re-scan per deleted file.
    find "$FD_LOGS" -maxdepth 1 -name '*_????????_??????.log' -type f \
        -printf '%T@ %k %p\n' 2>/dev/null | sort -n | \
        while read -r _ fkb f; do
            [ -f "$f" ] || continue
            rm -f "$f"
            total_kb=$((total_kb - fkb))
            [ "$total_kb" -le "$target_kb" ] && break
        done
    # Files that remain may still exceed the target (the directory itself takes
    # space); that is not an error.
    return 0
}

# ---- Find target processes ----
find_target_pids() {
    local pattern="$1"
    pgrep -f "$pattern" 2>/dev/null | head -5
}

# ---- Per-process fd, inotify, DRI stats (single ls -l call) ----
# Prints "fds inotify dri", or "NA NA NA" when /proc/<pid>/fd is unreadable
# (other users' processes) so "no access" is not mistaken for "0 fds".
proc_fd_stats() {
    local pid="$1" proc="${FD_PROC_DIR:-/proc}"
    local fds=0 inotify=0 dri=0
    local line
    { [ -r "$proc/$pid/fd" ] && [ -x "$proc/$pid/fd" ]; } || { echo "NA NA NA"; return 0; }
    while IFS= read -r line; do
        # Only symlink entries are fds; skips the "total N" header
        [[ "$line" == l* ]] || continue
        fds=$((fds + 1))
        case "$line" in
            *anon_inode:inotify*) inotify=$((inotify + 1)) ;;
            */dri/*) dri=$((dri + 1)) ;;
        esac
    done < <(ls -l "$proc/$pid/fd" 2>/dev/null)
    echo "$fds $inotify $dri"
}


# ---- Per-process info ----
proc_info() {
    local pid="$1" fields="${2:-state,rss,vsz,pcpu,pmem,nlwp,etime}"
    local out
    local -a arr
    out=$(ps -p "$pid" -o "$fields" --no-headers 2>/dev/null) || return 0
    # Collapse whitespace with read -a (no awk subprocess)
    read -r -a arr <<< "$out"
    echo "${arr[*]}"
}

# ---- Safe numeric read from sysfs / procfs ----
sysfs_val() {
    local p="$1"
    [ -r "$p" ] && cat "$p" 2>/dev/null || echo ""
}

# ---- Resolve hwmon path by chip name ----
# hwmonN numbering is NOT stable across boots (probe order), so configured
# paths like /sys/class/hwmon/hwmon11 silently break and temps read 0.
# resolve_hwmon <chip-name>  →  /sys/class/hwmon/hwmonN (or empty)
resolve_hwmon() {
    local want="$1" f
    for f in /sys/class/hwmon/hwmon*/name; do
        [ -r "$f" ] || continue
        if [ "$(<"$f")" = "$want" ]; then
            dirname "$f"
            return 0
        fi
    done
    return 1
}

# hwmon directory belonging to a given DRM card device (same GPU as the
# busy%/VRAM files). Systems with an iGPU plus a dGPU have two "amdgpu"
# hwmon chips; resolving by name alone can pick the wrong one.
# card_hwmon <card_device_path>  ->  hwmon dir (or empty, rc 1)
card_hwmon() {
    local card="$1" h
    [ -n "$card" ] || return 1
    for h in "$card"/hwmon/hwmon*; do
        [ -r "$h/temp1_input" ] || continue
        echo "$h"
        return 0
    done
    return 1
}

# Resolve the three configured hwmon paths if they are "auto" or stale.
# Call once at collector startup, after sourcing diag.conf.
fd_resolve_hwmons() {
    if [ "${FD_CPU_HWMON_PATH:-auto}" = "auto" ] || [ ! -r "${FD_CPU_HWMON_PATH}/temp1_input" ]; then
        FD_CPU_HWMON_PATH=$(resolve_hwmon "${FD_CPU_HWMON_NAME:-k10temp}") || FD_CPU_HWMON_PATH=""
    fi
    if [ "${FD_AMDGPU_HWMON_PATH:-auto}" = "auto" ] || [ ! -r "${FD_AMDGPU_HWMON_PATH}/temp1_input" ]; then
        FD_AMDGPU_HWMON_PATH=$(card_hwmon "${FD_AMDGPU_CARD_PATH:-}") \
            || FD_AMDGPU_HWMON_PATH=$(resolve_hwmon "${FD_AMDGPU_HWMON_NAME:-amdgpu}") \
            || FD_AMDGPU_HWMON_PATH=""
    fi
    if [ "${FD_NVME_HWMON_PATH:-auto}" = "auto" ] || [ ! -r "${FD_NVME_HWMON_PATH}/temp1_input" ]; then
        FD_NVME_HWMON_PATH=$(resolve_hwmon "${FD_NVME_HWMON_NAME:-nvme}") || FD_NVME_HWMON_PATH=""
    fi
    export FD_CPU_HWMON_PATH FD_AMDGPU_HWMON_PATH FD_NVME_HWMON_PATH
}

# ---- Write PID file ----
write_pidfile() {
    local pidfile="$1"
    echo $$ > "$pidfile"
}

# ---- Clean up PID file ----
cleanup_pidfile() {
    local pidfile="$1"
    rm -f "$pidfile"
}

# ---- Trap helper: log exit reason ----
# trap_exit_handler <stream> [exit_code]
# The exit code must be captured by the caller before any other command runs
# (cleanup_pidfile's rm would otherwise reset $? to 0). Falls back to $?.
trap_exit_handler() {
    local rc=$?
    local stream="$1" exit_code="${2:-$rc}"
    echo "[$(ts_iso)] $stream collector exiting (code=$exit_code)" >> "$FD_LOGS/diag_events.log" 2>/dev/null
}

# ---- Collector signal handling ----
# install_collector_traps <stream> <pidfile> [extra_cleanup_function]
# EXIT: remove pidfile, log the real exit code, run the optional extra
# cleanup. TERM (the stop signal): exit 143 so the EXIT trap runs and the
# collector actually stops (a trap that merely runs a handler resumes the
# loop). INT is trapped too, but collectors started in the background by a
# non-interactive shell inherit SIGINT as ignored, and bash cannot trap or
# reset a signal ignored on entry: there INT is a no-op, so always stop with TERM.
FD_SLEEP_PID=""
_fd_exit_trap() {
    local rc=$?
    local stream="$1" pidfile="$2" extra="${3:-}"
    trap '' TERM INT
    [ -n "$FD_SLEEP_PID" ] && kill "$FD_SLEEP_PID" 2>/dev/null
    cleanup_pidfile "$pidfile"
    trap_exit_handler "$stream" "$rc"
    [ -n "$extra" ] && "$extra"
    return 0
}
install_collector_traps() {
    local stream="$1" pidfile="$2" extra="${3:-}"
    trap "_fd_exit_trap '$stream' '$pidfile' '$extra'" EXIT
    trap 'exit 143' TERM
    trap 'exit 130' INT
}

# Interruptible sleep: a plain `sleep N` in the foreground defers TERM/INT
# traps until it finishes (up to 60 s for the detailed collector). Waiting
# on a background sleep lets the trap run immediately. fd 200 is closed so
# the sleeper can never hold the instance lock.
fd_sleep() {
    sleep "${1:-1}" 200>&- 2>/dev/null &
    FD_SLEEP_PID=$!
    wait "$FD_SLEEP_PID" 2>/dev/null || true
    FD_SLEEP_PID=""
}

# ---- Runtime directory (pid + lock files) ----
# Must be a private directory owned by the current user: pid/lock files in a
# world-writable /tmp can be pre-created or replaced by other local users.
# ensure_runtime_dir <dir>  -> 0 ok, 1 refused
ensure_runtime_dir() {
    local d="$1"
    [ -n "$d" ] || return 1
    if [ ! -d "$d" ]; then
        mkdir -p -m 700 -- "$d" 2>/dev/null || return 1
    fi
    if [ -L "$d" ] || [ ! -d "$d" ] || [ ! -O "$d" ]; then
        echo "freeze-diag: runtime dir '$d' is not owned by the current user, refusing" >&2
        return 1
    fi
    chmod 700 -- "$d" 2>/dev/null || true
    return 0
}

# ---- Flock-based instance guard ----
# Acquire exclusive lock on a lockfile. If another process holds the lock, exit 0.
# Usage: flock_instance_guard <lockfile_path>
# Must be called at the very start of the script, before any background work.
flock_instance_guard() {
    local lockfile="$1"
    ensure_runtime_dir "$(dirname "$lockfile")" || exit 1
    # Open/create lock file and acquire exclusive non-blocking lock
    exec 200>"$lockfile" || exit 1
    if ! flock -n 200 2>/dev/null; then
        # Another instance holds the lock
        exit 0
    fi
    # Lock acquired. FD 200 remains open for the process lifetime. Children
    # must close it (200>&-) or a killed collector's lock outlives it.
    # When the process exits (any signal, including SIGKILL), the FD is
    # automatically closed by the kernel and the lock is released.
}

# ---- Session ID helper ----
# Generates a unique session instance ID per login: <boot_id>_<epoch>
generate_session_id() {
    local boot_id
    boot_id=$(current_boot_id)
    echo "${boot_id}_$(ts_epoch)"
}

# ---- Extract boot_id from session_id ----
# Strips one trailing "_<digits>" epoch suffix:
#   "<boot_id>_<epoch>" -> "<boot_id>"; anything without the suffix is
#   returned unchanged. Deliberately generic (not tied to a boot_id format).
session_id_to_boot() {
    local sid="$1"
    if [[ "$sid" =~ ^(.+)_[0-9]+$ ]]; then
        echo "${BASH_REMATCH[1]}"
    else
        echo "$sid"
    fi
}

# ---- Find session file by session_id or boot_id ----
# Returns the path of the actual session file (not symlink).
# For boot_id, returns the latest real session file.
find_session_file() {
    local id="$1"
    local f

    # Try exact match (works for full session_id or legacy boot_id)
    f="$FD_LOGS/sessions/${id}.session"
    [ -f "$f" ] && [ ! -L "$f" ] && { echo "$f"; return 0; }

    # If id looks like a plain boot_id (no underscore epoch suffix), find latest real file
    if [[ ! "$id" =~ _[0-9]+$ ]]; then
        local matches
        matches=("$FD_LOGS/sessions/${id}_"*.session)
        if [ ${#matches[@]} -gt 0 ] && [ -f "${matches[-1]}" ]; then
            echo "${matches[-1]}"
            return 0
        fi
    fi

    return 1
}

# ---- Atomic durable file write (content on stdin) ----
# Writes a temp file next to <dest>, fdatasyncs it, renames over <dest> and
# syncs the directory: readers never see a truncated file and a freeze right
# after the call cannot lose the marker.
atomic_write_file() {
    local dest="$1" tmp
    tmp="${dest}.tmp.$$"
    cat > "$tmp" 2>/dev/null || { rm -f "$tmp"; return 1; }
    sync_file "$tmp"
    mv -f -- "$tmp" "$dest" || { rm -f "$tmp"; return 1; }
    sync -f -- "$(dirname "$dest")" 2>/dev/null || true
}

# ---- Session marker ----
# Usage: write_session_marker <status> [session_id]
# If session_id is provided, writes to ${session_id}.session and creates
# a ${boot_id}.session symlink for backward compat.
write_session_marker() {
    local status="$1"
    local session_id="${2:-}"
    local boot_id pid
    boot_id=$(current_boot_id)
    pid=$$
    mkdir -p "$FD_LOGS/sessions"

    if [ -n "$session_id" ]; then
        local started_at
        started_at=$(ts_iso)
        atomic_write_file "$FD_LOGS/sessions/${session_id}.session" <<SESSIONEOF
{
  "boot_id": "$boot_id",
  "session_id": "$session_id",
  "started_at": "$started_at",
  "status": "$status",
  "pid": $pid
}
SESSIONEOF
        # Update symlink so ${boot_id}.session always points to latest
        ln -sf "${session_id}.session" "$FD_LOGS/sessions/${boot_id}.session" 2>/dev/null || true
    else
        # Legacy: write directly to ${boot_id}.session
        atomic_write_file "$FD_LOGS/sessions/${boot_id}.session" <<SESSIONEOF
{
  "boot_id": "$boot_id",
  "started_at": "$(ts_iso)",
  "status": "$status",
  "pid": $pid
}
SESSIONEOF
    fi
}

# ---- Mark crashed session ----
# Handles both session_id (boot_epoch) and legacy boot_id formats.
mark_session_crashed() {
    local id="$1"     # session_id or boot_id
    local current detected_by
    detected_by=$(current_boot_id)
    current=$(date --iso-8601=seconds)

    # Try to find the actual file
    local f
    f=$(find_session_file "$id" 2>/dev/null) || {
        f="$FD_LOGS/sessions/${id}.session"
        [ -f "$f" ] || return 1
    }

    local started_at
    started_at=$(grep -o '"started_at": *"[^"]*"' "$f" 2>/dev/null | head -1 | cut -d'"' -f4 || echo "unknown")
    local boot_id
    boot_id=$(grep -o '"boot_id": *"[^"]*"' "$f" 2>/dev/null | head -1 | cut -d'"' -f4 || echo "unknown")

    atomic_write_file "$f" <<SESSIONEOF
{
  "boot_id": "$boot_id",
  "session_id": "$id",
  "started_at": "$started_at",
  "status": "crashed",
  "detected_by_boot": "$detected_by",
  "detected_at": "$current"
}
SESSIONEOF
}

# ---- Notify user via desktop notification ----
notify_user() {
    local title="$1" body="$2" urgency="${3:-critical}"
    if command -v notify-send &>/dev/null; then
        notify-send --urgency="$urgency" --icon=dialog-error "$title" "$body" 2>/dev/null || true
    fi
}

# ---- Legacy pidfile locations ----
# Older releases kept pidfiles in /tmp (FD_PID_DIR=/tmp) or in $XDG_RUNTIME_DIR.
# Supervisors and collectors started by such a release still hold their
# processes after an upgrade. fd_legacy_pidfiles prints the freeze-diag-*.pid
# files found in those places (never in FD_PID_DIR itself), and only the ones
# this user owns; foreign or symlinked pidfiles are ignored.
# FD_LEGACY_PID_DIRS (colon-separated) overrides the search list.
fd_legacy_pidfiles() {
    local d pf
    local -a dirs=()
    IFS=: read -r -a dirs <<< "${FD_LEGACY_PID_DIRS-/tmp:${XDG_RUNTIME_DIR:-}}"
    for d in "${dirs[@]}"; do
        [ -n "$d" ] && [ -d "$d" ] || continue
        [ "${d%/}" != "${FD_PID_DIR%/}" ] || continue
        for pf in "$d"/freeze-diag-*.pid; do
            if [ -f "$pf" ] && [ ! -L "$pf" ] && [ -O "$pf" ]; then echo "$pf"; fi
        done
    done
    return 0
}
