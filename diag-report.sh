#!/bin/bash
# diag-report.sh — auto-run crash summary at login
# This is called by diag-start.sh when a crashed session is detected.
# Usage: diag-report.sh --session <session_id> | --boot <boot_id> [--quiet]
# Generates a quick summary and sends a desktop notification.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
source "$SCRIPT_DIR/diag.conf"
source "$FD_LIB/lib_common.sh"

SESSION_ID=""
BOOT_ID=""
QUIET=false

while [ $# -gt 0 ]; do
    case "$1" in
        --session) SESSION_ID="${2:-}"; shift 2 || shift ;;
        --boot) BOOT_ID="${2:-}"; shift 2 || shift ;;
        --quiet) QUIET=true; shift ;;
        *) echo "Usage: diag-report.sh --session <session_id> | --boot <boot_id> [--quiet]"; exit 1 ;;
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

REPORT_FILE="$FD_REPORTS/crash_$(ts_dt).txt"
mkdir -p "$FD_REPORTS" "$FD_ARCHIVE"

# Find session file and read what the marker records about the crashed session
SESSION_FILE=$(find_session_file "${SESSION_ID:-$BOOT_ID}" 2>/dev/null) || SESSION_FILE=""
STARTED_AT="unknown"
CRASH_BOOT=""
if [ -n "$SESSION_FILE" ]; then
    STARTED_AT=$(json_field "$SESSION_FILE" started_at)
    CRASH_BOOT=$(json_field "$SESSION_FILE" boot_id)
fi
[ -n "$STARTED_AT" ] || STARTED_AT="unknown"
[ -n "$CRASH_BOOT" ] || CRASH_BOOT=$(session_id_to_boot "${SESSION_ID:-$BOOT_ID}")

# Mark the session as crashed BEFORE the slow analysis, so a restart while we
# are still working cannot detect and report the same crash again. The marker
# keeps started_at/boot_id, which are read above already.
mark_session_crashed "${SESSION_ID:-$BOOT_ID}" || true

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

# ---- Preserve a crash bundle in archive/ (never pruned) ----
# Everything a later RCA needs, frozen at detection time: the crashed
# session's pre-crash segments + context snapshot, the crashed boot's
# journal tail and kernel-fault lines, pstore records, and the report.
preserve_crash_bundle() {
    local id="${SESSION_ID:-$BOOT_ID}"
    local bundle="$FD_ARCHIVE/crash_${id}_$(ts_dt)"
    mkdir -p "$bundle/segments"

    # Pre-crash segments: written since the crashed session started,
    # newest 300 files (the hours right before death are what matter;
    # a multi-day session must not balloon the bundle).
    local since="$STARTED_AT" f
    local -a files=()
    [ -n "$since" ] && [ "$since" != "unknown" ] || since="2 hours ago"
    # sed (not head) consumes all input, so sort never dies of SIGPIPE under pipefail
    mapfile -t files < <(find "$FD_LOGS" -maxdepth 1 -name '*.log' -newermt "$since" \
        -printf '%T@ %p\n' 2>/dev/null | sort -rn | sed -n '1,300p' | cut -d' ' -f2-) || true
    for f in "${files[@]}"; do
        cp -p "$f" "$bundle/segments/" 2>/dev/null || true
    done

    # Context snapshot of the crashed session (kernel/BIOS/boost posture)
    cp -p "$FD_LOGS/context_${id}.log" "$bundle/" 2>/dev/null || true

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
        ""|"-1") ;;                # matched -1, or unknown: fall back to the previous boot
        *)  note="crashed boot is at journal offset $offset; only -1 is readable via the pinned sudoers rule" ;;
    esac
    if [ -z "$note" ]; then
        { sudo -n /usr/bin/journalctl -b -1 -o short-precise --no-pager 2>/dev/null || true; } | \
            tail -n 800 > "$bundle/journal-prev-boot-tail.txt" || true
        { sudo -n /usr/bin/journalctl -b -1 -o short-precise --no-pager 2>/dev/null || true; } | \
            { grep -aE 'BUG:|Oops|general protection|soft lockup|hung task|double fault|stack guard|invalid opcode|machine check|MCE|segfault|amdgpu.*(ERROR|timeout|reset|fault)|RIP: 0010' || true; } \
            > "$bundle/journal-prev-boot-faults.txt" || true
    fi

    # Kernel panic records (root-only; via the installed helper)
    local pstore_bin="/usr/local/bin/fd-pstore-dump"
    if [ -x "$pstore_bin" ] && sudo -n "$pstore_bin" "$bundle" >/dev/null 2>&1; then
        echo "diag-report: pstore records preserved in bundle" >> "$FD_LOGS/diag_events.log"
    else
        ls -la /var/lib/systemd/pstore /sys/fs/pstore \
            > "$bundle/pstore-listing-unprivileged.txt" 2>/dev/null || true
    fi

    # The analysis report + session marker
    cp -p "$REPORT_FILE" "$bundle/" 2>/dev/null || true
    [ -z "$SESSION_FILE" ] || cp -p "$SESSION_FILE" "$bundle/" 2>/dev/null || true

    {
        echo "crash bundle for session: $id"
        echo "session started_at: $STARTED_AT"
        echo "crashed boot_id:    ${CRASH_BOOT:-unknown}"
        echo "bundle created:     $(ts_iso)"
        echo "created by boot:    $(current_boot_id)"
        [ -z "$note" ] || echo "journal note:       $note"
    } > "$bundle/MANIFEST.txt"
    sync_file "$bundle/MANIFEST.txt"

    echo "diag-report: crash bundle -> $bundle" >> "$FD_LOGS/diag_events.log"
}
preserve_crash_bundle

echo "diag-report: crash summary generated -> $REPORT_FILE" >> "$FD_LOGS/diag_events.log"
