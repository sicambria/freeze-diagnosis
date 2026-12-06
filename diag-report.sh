#!/bin/bash
# diag-report.sh — auto-run crash summary at login
# This is called by diag-start.sh when a crashed session is detected.
# Usage: diag-report.sh --session <session_id> | --boot <boot_id> [--quiet]
#                       [--mark-crashed]
#                       [--segments-only | --bundle-only | --skip-bundle]
# Freezes the crash bundle first (the evidence that cannot be re-read later),
# then generates a quick summary and sends a desktop notification.
#   --mark-crashed   flag the session "crashed" if it is still "running"
#                    (a manual run never relabels a live session; diag-start
#                    marks sessions itself)
#   --segments-only  phase 1 of diag-start's crash path: create the bundle and
#                    copy the pre-crash segments, context, session marker and
#                    diag_events.log. Fast, no sudo, no analysis. Run it before
#                    the new collectors start.
#   --bundle-only    phase 2: add the previous-boot journal and pstore records
#                    to the bundle made by --segments-only (never re-selecting
#                    segments) and stop (no analysis, no notice). Builds the
#                    whole bundle when no pending one exists.
#   --skip-bundle    reuse the newest existing bundle for the session (the
#                    bundle is built when none exists), then analyse + notify

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
source "$SCRIPT_DIR/diag.conf"
source "$FD_LIB/lib_common.sh"

SESSION_ID=""
BOOT_ID=""
QUIET=false
MARK_CRASHED=false
BUNDLE_MODE="full"      # full | segments | only | skip

while [ $# -gt 0 ]; do
    case "$1" in
        --session) SESSION_ID="${2:-}"; shift 2 || shift ;;
        --boot) BOOT_ID="${2:-}"; shift 2 || shift ;;
        --quiet) QUIET=true; shift ;;
        --mark-crashed) MARK_CRASHED=true; shift ;;
        --segments-only) BUNDLE_MODE="segments"; shift ;;
        --bundle-only) BUNDLE_MODE="only"; shift ;;
        --skip-bundle) BUNDLE_MODE="skip"; shift ;;
        *) echo "Usage: diag-report.sh --session <session_id> | --boot <boot_id> [--quiet] [--mark-crashed] [--segments-only | --bundle-only | --skip-bundle]"; exit 1 ;;
    esac
done

# Determine session identifier: prefer --session, fall back to --boot
if [ -n "$SESSION_ID" ]; then
    SESSION_ARG="--session $SESSION_ID"
elif [ -n "$BOOT_ID" ]; then
    SESSION_ARG="--boot $BOOT_ID"
else
    echo "diag-report: no session_id or boot_id provided" >&2
    exit 1
fi

json_field() {
    grep -o "\"$2\": *\"[^\"]*\"" "$1" 2>/dev/null | head -1 | cut -d'"' -f4 || true
}

mkdir -p "$FD_REPORTS" "$FD_ARCHIVE"
# Unique per session and per process; an existing report is never overwritten.
REPORT_FILE="$FD_REPORTS/crash_${SESSION_ID:-$BOOT_ID}_$(ts_dt)_$$.txt"
while [ -e "$REPORT_FILE" ]; do REPORT_FILE="${REPORT_FILE%.txt}_x.txt"; done

# Find session file and read what the marker records about the crashed session
SESSION_FILE=$(find_session_file "${SESSION_ID:-$BOOT_ID}" 2>/dev/null) || SESSION_FILE=""
STARTED_AT="unknown"
CRASH_BOOT=""
DETECTED_AT=""
SESSION_STATUS=""
if [ -n "$SESSION_FILE" ]; then
    STARTED_AT=$(json_field "$SESSION_FILE" started_at)
    CRASH_BOOT=$(json_field "$SESSION_FILE" boot_id)
    DETECTED_AT=$(json_field "$SESSION_FILE" detected_at)
    SESSION_STATUS=$(json_field "$SESSION_FILE" status)
fi
[ -n "$STARTED_AT" ] || STARTED_AT="unknown"
[ -n "$CRASH_BOOT" ] || CRASH_BOOT=$(session_id_to_boot "${SESSION_ID:-$BOOT_ID}")

# Only diag-start's crash path (--mark-crashed) may flag a session, and only
# one still marked "running": a manual run on a live or cleanly stopped session
# must never relabel it. The marker keeps started_at/boot_id (read above).
if [ "$MARK_CRASHED" = true ] && [ "$SESSION_STATUS" = "running" ]; then
    mark_session_crashed "${SESSION_ID:-$BOOT_ID}" || true
    DETECTED_AT=$(json_field "$(find_session_file "${SESSION_ID:-$BOOT_ID}" 2>/dev/null || echo /dev/null)" detected_at)
fi

# ---- Preserve a crash bundle in archive/ (never pruned) ----
# Everything a later RCA needs, frozen at detection time: the crashed
# session's pre-crash segments + context snapshot + supervisor event log, the
# crashed boot's journal tail and kernel-fault lines, pstore records, and the
# report. Built in two phases so the collectors can restart in between:
#   bundle_snapshot        fast and sudo-free (segments, context, marker, events)
#   bundle_journal_pstore  slow and privileged (journal, pstore)
BUNDLE_DIR=""
BUNDLE_NOTE=""
BUNDLE_PHASE_PENDING="segments-only (journal and pstore pending)"

bundle_new_dir() {
    local id="${SESSION_ID:-$BOOT_ID}" n=0
    local bundle="$FD_ARCHIVE/crash_${id}_$(ts_dt)"
    while [ -e "$bundle" ]; do n=$((n + 1)); bundle="$FD_ARCHIVE/crash_${id}_$(ts_dt)_$n"; done
    mkdir -p "$bundle/segments"
    BUNDLE_DIR="$bundle"
}

# Segment selection is by the window encoded in the UTC file name
# (<stream>_YYYYMMDD_HHMMSS.log), never by mtime: a new session that starts in
# the same window appends to the crashed session's last file and bumps its
# mtime. A segment belongs to the crashed session when its window started no
# later than detection and ends no earlier than the session start.
bundle_snapshot() {
    local id="${SESSION_ID:-$BOOT_ID}" bundle="$BUNDLE_DIR"
    local start_epoch="" det_epoch="" up="" stream w low lows="" f
    local -A win=([heartbeat]="${FD_HEARTBEAT_SEGMENT:-600}" [fast]="${FD_FAST_SEGMENT:-600}"
        [gpu]="${FD_GPU_SEGMENT:-600}" [cpu]="${FD_CPU_SEGMENT:-600}"
        [watchdog]="${FD_WATCHDOG_SEGMENT:-600}" [dmesg]="${FD_DMESG_SEGMENT:-900}"
        [detailed]="${FD_DETAILED_SEGMENT:-3600}" ["*"]=3600)
    local -a files=()
    if [ "$STARTED_AT" != "unknown" ]; then start_epoch=$(date -d "$STARTED_AT" +%s 2>/dev/null) || start_epoch=""; fi
    [ -n "$start_epoch" ] || start_epoch=$(( $(ts_epoch) - 7200 ))
    if [ -n "$DETECTED_AT" ] && [ "$DETECTED_AT" != "unknown" ]; then
        det_epoch=$(date -d "$DETECTED_AT" +%s 2>/dev/null) || det_epoch=""
    fi
    [ -z "$det_epoch" ] || TZ=UTC printf -v up '%(%Y%m%d_%H%M%S)T' "$det_epoch"
    for stream in "${!win[@]}"; do
        w="${win[$stream]}"
        TZ=UTC printf -v low '%(%Y%m%d_%H%M%S)T' $((start_epoch - w))
        lows+="$stream=$low "
    done
    # One find + one awk; sort/sed (not head) consume all input, so no SIGPIPE
    # under pipefail. Newest 300 files: a multi-day session must not balloon
    # the bundle. context_* and diag_events.log are handled explicitly below.
    mapfile -t files < <(find "$FD_LOGS" -maxdepth 1 -name '*_????????_??????.log' ! -name 'context_*' \
        -printf '%f\n' 2>/dev/null | awk -v lows="$lows" -v up="$up" '
        BEGIN { n = split(lows, a, " "); for (i = 1; i <= n; i++) { split(a[i], kv, "="); low[kv[1]] = kv[2] } }
        { len = length($0); ts = substr($0, len - 18, 15); st = substr($0, 1, len - 20)
          lo = (st in low) ? low[st] : low["*"]
          if (ts >= lo && (up == "" || ts <= up)) print ts, $0 }' | sort -r | sed -n '1,300p' | cut -d' ' -f2-) || true
    for f in "${files[@]}"; do
        cp -p "$FD_LOGS/$f" "$bundle/segments/" 2>/dev/null || true
    done

    # Supervisor history (collector deaths, restarts, degraded capture)
    tail -n 5000 "$FD_LOGS/diag_events.log" > "$bundle/diag_events.log" 2>/dev/null || true
    # Context snapshot of the crashed session (kernel/BIOS/boost posture)
    cp -p "$FD_LOGS/context_${id}.log" "$bundle/" 2>/dev/null || true
    # The session marker (the analysis report is attached once it exists)
    [ -z "$SESSION_FILE" ] || cp -p "$SESSION_FILE" "$bundle/" 2>/dev/null || true
}

bundle_manifest() {   # <phase text>
    local id="${SESSION_ID:-$BOOT_ID}" m="$BUNDLE_DIR/MANIFEST.txt" created=""
    [ ! -f "$m" ] || created=$(sed -n 's/^bundle created: *//p' "$m")
    {
        echo "crash bundle for session: $id"
        echo "session started_at: $STARTED_AT"
        echo "crashed boot_id:    ${CRASH_BOOT:-unknown}"
        echo "bundle created:     ${created:-$(ts_iso)}"
        echo "created by boot:    $(current_boot_id)"
        [ -z "$BUNDLE_NOTE" ] || echo "journal note:       $BUNDLE_NOTE"
        echo "bundle phase:       $1"
    } > "$m.tmp.$$"
    mv -f "$m.tmp.$$" "$m"
    sync_file "$m"
}

# Real machine-check / EDAC evidence only (routine boot lines such as
# "EDAC MC: Ver" or "MCE: In-kernel MCE decoding enabled" must not match).
MCE_PATTERN='\[Hardware Error\]|[Mm]achine [Cc]heck|EDAC [A-Za-z0-9_]+: .*\<[CU]E\>|Memory failure:|Deferred error'

bundle_journal_pstore() {
    local bundle="$BUNDLE_DIR"
    # Journal of the crashed boot. Only the pinned sudoers commands are used
    # (`-b -1`, `--list-boots`); tail/grep happen in the pipeline. No probing
    # with unrelated commands: each call simply tolerates failure.
    local boots="" want="" offset="" line first rest note=""
    boots=$(sudo -n /usr/bin/journalctl --list-boots --no-pager 2>/dev/null) || boots=""
    [ -z "$boots" ] || printf '%s\n' "$boots" > "$bundle/boots.txt"
    want="${CRASH_BOOT//-/}"
    if [ -n "$want" ] && [ -n "$boots" ]; then
        while IFS= read -r line; do
            set -- $line
            first="${1:-}"; rest="${2:-}"
            # rows look like: "-1 <32-hex boot id> <from> — <to>"
            if [ "${rest,,}" = "${want,,}" ]; then offset="$first"; break; fi
        done <<< "$boots"
    fi
    case "$offset" in
        0)  note="crash happened in the current boot; previous-boot journal not applicable" ;;
        "-1") ;;
        "")
            # Without a listing (no sudo) fall back to the previous boot. With a
            # listing that lacks the crashed boot (rotated, volatile storage),
            # -1 would be another boot's journal: record a note instead.
            if [ -n "$boots" ] && [ -n "$want" ]; then
                note="crashed boot not found in the journal (rotated or not persistent); no journal saved"
            fi ;;
        *)  note="crashed boot is at journal offset $offset; only -1 is readable via the pinned sudoers rule" ;;
    esac
    # The new boot's kernel log describes the crashed boot only when that is
    # the previous one. Read it BEFORE the slow previous-boot journal pass so
    # FD_BUNDLE_TIMEOUT cannot starve it. Two things live in it:
    #  - AMD reset reason (thermal trip, power button, CPU shutdown, ...)
    #  - machine-check / EDAC lines: CPU error registers can survive the reset
    #    and are reported early in the next boot.
    # A failed read writes neither file ("not checked"); an empty
    # mce-next-boot.txt means "checked, none found".
    if [ "$offset" = "-1" ]; then
        local klog=""
        if klog=$(sudo -n /usr/bin/journalctl -k -b 0 -o short-iso --no-pager 2>/dev/null); then
            { grep -a -m1 'Previous system reset reason' || true; } <<< "$klog" > "$bundle/reset-reason.txt"
            [ -s "$bundle/reset-reason.txt" ] || rm -f "$bundle/reset-reason.txt"
            { grep -aE "$MCE_PATTERN" || true; } <<< "$klog" | tail -n 200 > "$bundle/mce-next-boot.txt.tmp"
            mv -f "$bundle/mce-next-boot.txt.tmp" "$bundle/mce-next-boot.txt"
        fi
    fi
    if [ -z "$note" ]; then
        # One pass over the journal: the tail and the fault filter read the same
        # stream (through a FIFO), so a timeout cannot leave the faults file short.
        local fifo="$FD_PID_DIR/freeze-diag-journal.$$.fifo" fpid=""
        mkfifo "$fifo" 2>/dev/null || { fifo="$bundle/.journal.$$.fifo"; mkfifo "$fifo" 2>/dev/null || fifo=""; }
        if [ -n "$fifo" ]; then
            { { grep -aE 'BUG:|Oops|general protection|soft lockup|hung task|double fault|stack guard|invalid opcode|[Mm]achine [Cc]heck|mce: \[Hardware Error\]|segfault|amdgpu.*(ERROR|timeout|reset|fault)|RIP: 0010' || true; } | \
                tail -n 2000 > "$bundle/journal-prev-boot-faults.txt"; } < "$fifo" &
            fpid=$!
            { sudo -n /usr/bin/journalctl -b -1 -o short-precise --no-pager 2>/dev/null || true; } | \
                tee "$fifo" | tail -n 800 > "$bundle/journal-prev-boot-tail.txt" || true
            wait "$fpid" 2>/dev/null || true
            rm -f "$fifo"
        fi
    fi
    BUNDLE_NOTE="$note"

    # Kernel panic records (root-only; via the installed helper)
    local pstore_bin="/usr/local/bin/fd-pstore-dump"
    if [ -x "$pstore_bin" ] && sudo -n "$pstore_bin" "$bundle" >/dev/null 2>&1; then
        echo "diag-report: pstore records preserved in bundle" >> "$FD_LOGS/diag_events.log"
    else
        ls -la /var/lib/systemd/pstore /sys/fs/pstore \
            > "$bundle/pstore-listing-unprivileged.txt" 2>/dev/null || true
    fi
}

# ---- 1. The crash bundle FIRST: it holds what cannot be re-read later ----
# (the crashed boot's journal sits at -2 after the next reboot, out of reach
# of the pinned sudoers rule) and must not wait for the analysis or for the
# notification daemon.
newest_bundle() {   # [required phase text]
    local d b=""
    for d in "$FD_ARCHIVE/crash_${SESSION_ID:-$BOOT_ID}_"*; do
        [ -d "$d" ] || continue
        if [ -n "${1:-}" ]; then grep -qF "bundle phase:       $1" "$d/MANIFEST.txt" 2>/dev/null || continue; fi
        b="$d"
    done
    echo "$b"
}
case "$BUNDLE_MODE" in
    segments)
        bundle_new_dir
        bundle_snapshot
        bundle_manifest "$BUNDLE_PHASE_PENDING"
        echo "diag-report: crash bundle (segments) -> $BUNDLE_DIR" >> "$FD_LOGS/diag_events.log"
        exit 0 ;;
    only)
        BUNDLE_DIR=$(newest_bundle "$BUNDLE_PHASE_PENDING")
        if [ -n "$BUNDLE_DIR" ]; then
            bundle_journal_pstore
        else
            bundle_new_dir; bundle_snapshot; bundle_journal_pstore
        fi
        bundle_manifest "complete"
        echo "diag-report: crash bundle ready (analysis deferred) -> $BUNDLE_DIR" >> "$FD_LOGS/diag_events.log"
        exit 0 ;;
    skip)
        BUNDLE_DIR=$(newest_bundle) ;;
esac
if [ -z "$BUNDLE_DIR" ]; then
    bundle_new_dir; bundle_snapshot; bundle_journal_pstore
    bundle_manifest "complete"
    echo "diag-report: crash bundle -> $BUNDLE_DIR" >> "$FD_LOGS/diag_events.log"
fi

# Generate quick analysis
# shellcheck disable=SC2086
"$SCRIPT_DIR/diag-analyze.sh" $SESSION_ARG --quick --output "$REPORT_FILE" 2>/dev/null || {
    display_id="${SESSION_ID:-$BOOT_ID}"
    echo "diag-report: analysis failed for $display_id" >&2
    # Generate a minimal report even if analysis fails
    cat > "$REPORT_FILE" <<MINEOF
CRASH DETECTED — $display_id
═══════════════════════════════════
The previous session ended abnormally.
No detailed analysis was possible (logs may be empty).

Check logs manually in: $FD_LOGS
Run: $SCRIPT_DIR/diag-analyze.sh $SESSION_ARG
MINEOF
}

# Attach the report to the bundle right away (before any notification wait)
[ -z "$BUNDLE_DIR" ] || cp -p "$REPORT_FILE" "$BUNDLE_DIR/" 2>/dev/null || true

# Read top finding for notification (sed reads all input: no SIGPIPE under pipefail)
TOP_FINDING=$({ grep -A1 "HIGH\|MEDIUM" "$REPORT_FILE" 2>/dev/null || true; } | sed -n '1,2p' | tr '\n' ' ')
[ -n "${TOP_FINDING// /}" ] || TOP_FINDING="Unknown cause"

# The notification daemon may not be up yet right after login: wait a little.
wait_for_notifications() {
    local tries="${FD_NOTIFY_WAIT:-30}" i
    command -v busctl > /dev/null 2>&1 || return 0
    [ -n "${DBUS_SESSION_BUS_ADDRESS:-}${XDG_RUNTIME_DIR:-}" ] || return 0
    for ((i = 0; i < tries; i++)); do
        busctl --user status org.freedesktop.Notifications > /dev/null 2>&1 && return 0
        sleep 1
    done
    return 0
}
wait_for_notifications || true
notify_user \
    "System freeze detected" \
    "Previous session (${STARTED_AT}) ended abnormally."$'\n'"Top finding: $TOP_FINDING"$'\n'"Full report: $REPORT_FILE" \
    "critical" || true

echo "diag-report: crash summary generated -> $REPORT_FILE" >> "$FD_LOGS/diag_events.log"
