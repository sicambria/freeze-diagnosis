#!/bin/bash
# diag-analyze.sh — post-freeze / live analysis
# Usage: diag-analyze.sh [OPTIONS]
#   --session <id>  Analyze specific session (unique per login, no overwrite)
#   --boot <id>     Analyze the newest session recorded for a boot ID
#   --current       Analyze currently running session (windows end "now")
#   --quick         Non-interactive 1-page summary (no raw excerpts)
#   --gpu-only      Kernel + GPU (+ thermal) findings only
#   --memory-only   Kernel + OOM + memory findings only
#   --output <file> Write report to file
#   --interactive   Force interactive mode
#   (no args)       Interactive menu
#
# Notes:
#  - Every evidence window is anchored to the freeze time of the analysed
#    session (the last heartbeat it wrote), never to "now", so a crash can be
#    analysed days later. Only --current uses "now".
#  - Privileged journal reads use the exact sudo commands pinned in the
#    sudoers template; time filtering happens here, in bash.
#  - GPU power anomaly detection, process trigger analysis and same-boot crash
#    correlation are kept from v2.

# Strict mode only when executed; sourcing (tests) must not alter the caller.
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    set -euo pipefail
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/diag.conf"
source "$FD_LIB/lib_common.sh"

ANALYZE_SESSION=""
ANALYZE_BOOT=""
ANALYZE_CURRENT=false
QUICK_MODE=false
GPU_ONLY=false
MEMORY_ONLY=false
OUTPUT_FILE=""
INTERACTIVE_MODE=false
HAD_ARGS=false
CURRENT_BOOT="${CURRENT_BOOT:-}"
crashed=""
session_file=""
FREEZE_TS=0

# Evidence window (seconds) for dmesg/journal lines before the freeze, and
# slack after it (lines logged while the machine was dying).
EVIDENCE_WINDOW="${FD_EVIDENCE_WINDOW:-7200}"
EVIDENCE_SLACK=30

usage() {
    sed -n '2,13p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//' >&2
}

# ---- Argument parsing ----
need_value() {
    # need_value <option> [value...]
    if [ $# -lt 2 ] || [[ "$2" == --* ]]; then
        echo "Option $1 requires a value" >&2
        usage
        exit 1
    fi
}

parse_args() {
    while [ $# -gt 0 ]; do
        case "$1" in
            --session) need_value "$@"; ANALYZE_SESSION="$2"; shift 2 ;;
            --boot) need_value "$@"; ANALYZE_BOOT="$2"; shift 2 ;;
            --current) ANALYZE_CURRENT=true; shift ;;
            --quick) QUICK_MODE=true; INTERACTIVE_MODE=false; shift ;;
            --gpu-only) GPU_ONLY=true; shift ;;
            --memory-only) MEMORY_ONLY=true; shift ;;
            --output) need_value "$@"; OUTPUT_FILE="$2"; shift 2 ;;
            --interactive) INTERACTIVE_MODE=true; shift ;;
            -h|--help) usage; exit 0 ;;
            *) echo "Unknown option: $1" >&2; exit 1 ;;
        esac
    done
}

# ---- Small helpers ----

# Leading integer of a possibly fractional epoch ("1700000000.25" -> 1700000000)
epoch_int() {
    local v="${1:-}"
    v="${v%%.*}"
    [[ "$v" =~ ^[0-9]+$ ]] && echo "$v"
    return 0
}

# "12.34" -> 1234 (hundredths). Fails (rc 1) on non-numeric input.
to_centi() {
    local v="${1:-}" i f
    i="${v%%.*}"
    if [[ "$v" == *.* ]]; then f="${v#*.}"; else f="0"; fi
    f="${f}00"; f="${f:0:2}"
    [[ "$i" =~ ^[0-9]+$ && "$f" =~ ^[0-9]+$ ]] || return 1
    echo $((10#$i * 100 + 10#$f))
}

# Directories that may hold segments for the analysed session: the live log
# dir, then its crash bundle (bundles keep pre-crash segments after pruning).
evidence_dirs() {
    echo "$FD_LOGS"
    if [ -n "${ANALYZE_SESSION:-}" ] && [ -n "${FD_ARCHIVE:-}" ]; then
        local b
        for b in "$FD_ARCHIVE/crash_${ANALYZE_SESSION}_"*/segments; do
            [ -d "$b" ] && echo "$b"
        done
    fi
    return 0
}

# Segment files of <stream> that can hold data in [freeze-window, freeze]:
# modified no earlier than the window start and not started after the freeze
# (segment names carry their UTC start time). Oldest first, capped at <max>.
segment_files() {
    local stream="$1" freeze_ts="${2:-}" window="${3:-300}" max="${4:-6}" d
    [ -n "$freeze_ts" ] || freeze_ts=$(ts_epoch)
    local lower=$((freeze_ts - window - 60)) upper_stamp
    TZ=UTC printf -v upper_stamp '%(%Y%m%d_%H%M%S)T' "$((freeze_ts + EVIDENCE_SLACK))"
    local dirs=()
    mapfile -t dirs < <(evidence_dirs)
    for d in "${dirs[@]}"; do
        [ -d "$d" ] || continue
        find "$d" -maxdepth 1 -name "${stream}_????????_??????.log" \
            -newermt "@$lower" -printf '%T@ %p\n' 2>/dev/null || true
    done | sort -n | awk -v upper="$upper_stamp" '{
        p = $0; sub(/^[^ ]+ /, "", p)
        n = p; sub(/.*\//, "", n)
        stamp = substr(n, length(n) - 18, 15)
        if (stamp > upper) next
        if (!(n in seen)) { seen[n] = 1; print p }
    }' | head -n "$max"
}

# Kept name: segments of one stream relevant to a freeze (oldest first).
recent_stream_files() {
    segment_files "$1" "${2:-}" "${3:-300}" "${4:-6}"
}

# Epoch of a captured dmesg/journal line, or nothing. Understands
#   D: 2026-06-12T10:00:00,123456+02:00 ...   (dmesg --time-format iso)
#   J: 2026-06-12T10:00:00+0200 host ...      (journalctl short-iso)
#   Jun 12 10:00:00.123456 host kernel: ...   (short-precise; year from hint)
line_epoch() {
    local line="$1" hint="$2" tok e year mon day tm
    # Receive time appended by the collector beats the kernel's own stamp
    # (which drifts after suspend)
    if [[ "$line" =~ @rcv=([0-9]+)(\.[0-9]+)?$ ]]; then
        echo "${BASH_REMATCH[1]}"
        return 0
    fi
    line="${line#D: }"; line="${line#J: }"
    tok="${line%% *}"
    if [[ "$tok" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T ]]; then
        tok="${tok/,/.}"
        e=$(date -d "$tok" +%s 2>/dev/null) || return 0
        echo "$e"
    elif [[ "$line" =~ ^([A-Z][a-z]{2})\ +([0-9]{1,2})\ ([0-9]{2}:[0-9]{2}:[0-9]{2}) ]]; then
        mon="${BASH_REMATCH[1]}"; day="${BASH_REMATCH[2]}"; tm="${BASH_REMATCH[3]}"
        year=$(date -d "@$hint" +%Y 2>/dev/null) || return 0
        e=$(date -d "$mon $day $tm $year" +%s 2>/dev/null) || return 0
        # A date far after the freeze means the line is from the year before
        if [ "$e" -gt $((hint + 86400)) ]; then
            e=$(date -d "$mon $day $tm $((year - 1))" +%s 2>/dev/null) || return 0
        fi
        echo "$e"
    fi
    return 0
}

# stdin -> stdout: keep lines inside [freeze-window, freeze+slack].
# Lines without a parseable timestamp are kept (they come from a segment that
# was already selected by modification time).
filter_lines_by_window() {
    local freeze_ts="$1" window="$2" line e
    while IFS= read -r line; do
        e=$(line_epoch "$line" "$freeze_ts")
        if [ -z "$e" ] || { [ "$e" -ge $((freeze_ts - window)) ] && [ "$e" -le $((freeze_ts + EVIDENCE_SLACK)) ]; }; then
            printf '%s\n' "${line% @rcv=*}"
        fi
    done
}

# grep over the segments of one stream around the freeze (no time filtering of
# individual lines — see grep_dmesg for that).
#   grep_logs <pattern> [freeze_ts] [window] [ci|cs] [stream]
grep_logs() {
    local pattern="$1" freeze_ts="${2:-}" window="${3:-$EVIDENCE_WINDOW}"
    local mode="${4:-ci}" stream="${5:-*}" f opts="-ahE"
    [ "$mode" = cs ] || opts="-ahiE"
    while IFS= read -r f; do
        [ -n "$f" ] || continue
        grep $opts -- "$pattern" "$f" 2>/dev/null || true
    done < <(segment_files "$stream" "$freeze_ts" "$window" 24)
    return 0
}

# Kernel (dmesg stream) lines matching <pattern> inside the evidence window.
# Captured kernel command lines are excluded: they repeat parameter names
# (nvme_core..., amdgpu.lockup_timeout...) that look like errors.
#   grep_dmesg <pattern> [freeze_ts] [window] [ci|cs]
grep_dmesg() {
    local pattern="$1" freeze_ts="${2:-}" window="${3:-$EVIDENCE_WINDOW}" mode="${4:-ci}"
    [ -n "$freeze_ts" ] || freeze_ts=$(ts_epoch)
    # Window filter first, then keep the newest matches: later (out of window)
    # matches must never push in-window evidence out of the tail.
    grep_logs "^D: .*($pattern)" "$freeze_ts" "$window" "$mode" dmesg | \
        { grep -aiv 'command line:' || true; } | \
        filter_lines_by_window "$freeze_ts" "$window" | tail -n 400
    return 0
}

# ---- Journal access (pinned sudo commands only) ----
# Index of <boot_id> in `journalctl --list-boots` (0 = current, -1 = previous),
# empty when unknown or sudo is unavailable.
journal_boot_index() {
    local want="${1//-/}" idx id rest
    command -v sudo &>/dev/null || return 0
    if [ -n "$want" ]; then
        while read -r idx id rest; do
            [[ "$idx" =~ ^-?[0-9]+$ ]] || continue
            if [ "${id//-/}" = "$want" ]; then
                echo "$idx"
                return 0
            fi
        done < <(sudo -n /usr/bin/journalctl --list-boots --no-pager 2>/dev/null || true)
    fi
    if [ -n "$want" ] && [ "$want" = "${CURRENT_BOOT//-/}" ]; then
        echo 0
    fi
    return 0
}

# Kernel messages of <boot_id> from the journal (raw lines). Only the current
# and the previous boot are reachable with the pinned commands.
journal_boot_lines() {
    local boot="${1:-}" idx
    idx=$(journal_boot_index "$boot")
    case "$idx" in
        0)  sudo -n /usr/bin/journalctl -k -b 0 -o short-iso --no-pager 2>/dev/null | { grep -a ' kernel: ' || true; } ;;
        -1) sudo -n /usr/bin/journalctl -b -1 -o short-precise --no-pager 2>/dev/null | { grep -a ' kernel: ' || true; } ;;
    esac
    return 0
}

# Kernel journal lines of the analysed boot matching <pattern> in the window.
#   journalctl_k <pattern> [freeze_ts] [window] [ci|cs]
journalctl_k() {
    local pattern="$1" freeze_ts="${2:-}" window="${3:-$EVIDENCE_WINDOW}" mode="${4:-ci}"
    local opts="-aE"
    [ -n "$freeze_ts" ] || freeze_ts=$(ts_epoch)
    [ "$mode" = cs ] || opts="-aiE"
    journal_boot_lines "${ANALYZE_BOOT:-$CURRENT_BOOT}" | \
        { grep $opts -- "$pattern" || true; } | { grep -aiv 'command line:' || true; } | \
        filter_lines_by_window "$freeze_ts" "$window" | tail -n 300
    return 0
}

# Kept for callers: 'since' string for a window start (display only).
journalctl_since_window() {
    local freeze_ts="$1" margin_sec="${2:-300}"
    local start_epoch=$((freeze_ts - margin_sec))
    date -d "@$start_epoch" '+%Y-%m-%d %H:%M' 2>/dev/null || echo "1 hour ago"
}

# ---- Session helpers ----
session_field() {
    # session_field <file> <key>
    grep -o "\"$2\": *\"[^\"]*\"" "$1" 2>/dev/null | head -1 | cut -d'"' -f4 || true
}

# Smallest session start epoch strictly greater than <start> (0 if none).
next_session_start() {
    local start="$1" f n e best=0
    for f in "$FD_LOGS/sessions/"*.session; do
        [ -f "$f" ] || continue
        [ -L "$f" ] && continue
        n="${f##*/}"; n="${n%.session}"
        [[ "$n" =~ _([0-9]+)$ ]] || continue
        e="${BASH_REMATCH[1]}"
        if [ "$e" -gt "$start" ] && { [ "$best" -eq 0 ] || [ "$e" -lt "$best" ]; }; then
            best="$e"
        fi
    done
    echo "$best"
}

# Newest crashed session (status crashed, or running with a dead PID).
latest_crashed_session() {
    local f fname st pid epoch best="" best_epoch=-1 dead
    for f in "$FD_LOGS/sessions/"*.session; do
        [ -f "$f" ] || continue
        [ -L "$f" ] && continue
        fname=$(basename "$f" .session)
        st=$(session_field "$f" status)
        dead=false
        if [ "$st" = "crashed" ]; then
            dead=true
        elif [ "$st" = "running" ]; then
            pid=$(grep -o '"pid": *[0-9]*' "$f" 2>/dev/null | head -1 | cut -d: -f2 | tr -d ' ' || true)
            if [ -n "$pid" ] && ! kill -0 "$pid" 2>/dev/null; then dead=true; fi
        fi
        [ "$dead" = true ] || continue
        epoch=0
        if [[ "$fname" =~ _([0-9]+)$ ]]; then epoch="${BASH_REMATCH[1]}"; fi
        if [ "$epoch" -gt "$best_epoch" ]; then
            best_epoch="$epoch"
            best="$fname"
        fi
    done
    echo "$best"
}

# ---- Freeze time ----
# For a session: the last heartbeat it wrote. Heartbeats at or after the next
# session's start (or the crash detection time) belong to the recovery boot
# and are ignored, which also covers short stalls earlier in the segment.
# Without a session: the newest heartbeat overall (live analysis).
find_freeze_time() {
    local session_id="${1:-}"
    local last_ts=0

    if [ -n "$session_id" ] && [[ "$session_id" =~ _([0-9]+)$ ]]; then
        local session_start="${BASH_REMATCH[1]}"
        local cutoff=0 sf detected detected_epoch nxt
        sf=$(find_session_file "$session_id" 2>/dev/null) || sf=""
        if [ -n "$sf" ] && [ -f "$sf" ]; then
            detected=$(session_field "$sf" detected_at)
            if [ -n "$detected" ]; then
                detected_epoch=$(date -d "$detected" +%s 2>/dev/null || echo 0)
                [ "$detected_epoch" -gt 0 ] && cutoff=$detected_epoch
            fi
        fi
        nxt=$(next_session_start "$session_start")
        if [ "$nxt" -gt 0 ] && { [ "$cutoff" -eq 0 ] || [ $((nxt - 1)) -lt "$cutoff" ]; }; then
            cutoff=$((nxt - 1))
        fi

        # Candidate segments by mtime (a segment of this session was last
        # written no later than one segment length after the cutoff).
        local seglen="${FD_HEARTBEAT_SEGMENT:-600}" candidates f
        local -a find_args=(-maxdepth 1 -name 'heartbeat_*.log' -newermt "@$((session_start - seglen - 100))")
        [ "$cutoff" -gt 0 ] && find_args+=(! -newermt "@$((cutoff + seglen + 100))")
        candidates=$(find "$FD_LOGS" "${find_args[@]}" -printf '%T@ %p\n' 2>/dev/null | sort -rn | cut -d' ' -f2- || true)
        # Live segments may be pruned: heartbeat copies in the session's crash
        # bundles (diag-report) are the next best source.
        local b bundle_candidates=""
        if [ -n "${FD_ARCHIVE:-}" ]; then
            for b in "$FD_ARCHIVE/crash_${session_id}_"*/segments; do
                [ -d "$b" ] || continue
                bundle_candidates+=$(find "$b" -maxdepth 1 -name 'heartbeat_*.log' -printf '%T@ %p\n' 2>/dev/null | sort -rn | cut -d' ' -f2- || true)
                bundle_candidates+=$'\n'
            done
        fi
        candidates+="${candidates:+$'\n'}${bundle_candidates}"
        local line ts
        while IFS= read -r f; do
            [ -f "$f" ] || continue
            while IFS= read -r line; do
                ts=$(epoch_int "${line%% *}")
                [ -n "$ts" ] || continue
                [ "$ts" -ge "$session_start" ] || continue
                if [ "$cutoff" -gt 0 ] && [ "$ts" -gt "$cutoff" ]; then continue; fi
                [ "$ts" -gt "$last_ts" ] && last_ts=$ts
            done < <(tail -n 700 "$f" 2>/dev/null)
            # Newest candidate that yielded anything is enough
            [ "$last_ts" -gt 0 ] && break
        done <<< "$candidates"
        echo "$last_ts"
        return 0
    fi

    # Default: latest heartbeat (current/live analysis). Segment names embed
    # sortable timestamps — only the newest file matters.
    local newest tail_line ts
    newest=$(ls -1 "$FD_LOGS"/heartbeat_*.log 2>/dev/null | sort | tail -1 || true)
    if [ -n "$newest" ]; then
        while IFS= read -r tail_line; do
            ts=$(epoch_int "${tail_line%% *}")
            [ -n "$ts" ] && last_ts=$ts
        done < <(tail -n 3 "$newest" 2>/dev/null)
    fi
    echo "$last_ts"
}

# ---- Scoring ----
SCORE_GPU=0
SCORE_OOM=0
SCORE_NVME=0
SCORE_MEM=0
SCORE_THERMAL=0
SCORE_LEAK=0
SCORE_KERNEL=0
GPU_POWER_ANOMALY=0
PROCESS_TRIGGER=""
KERNEL_EVIDENCE=""
PSTORE_INFO=""
CPU_FREQ_INFO=""
POWER_INFO=""
MCE_NEXT_BOOT=""   # "" = not checked, "none" = checked and clean, else the lines
CONTEXT_INFO=""
THERMAL_INFO=""
CONTEXT_NOTE=""
PANIC_POSTURE=""   # panic-on-event settings armed in the analysed session
PANIC_NOTE=""      # set when a panic follows an event those settings escalate
PANIC_EXPIRY=""    # epoch at which freeze-diag restores safe values ("" = none recorded)
PANIC_TIMER=""     # state of its expiry timer when the session started ("" = not recorded)
GPU_EVIDENCE=""
OOM_EVIDENCE=""
NVME_EVIDENCE=""

reset_analysis_state() {
    SCORE_GPU=0; SCORE_OOM=0; SCORE_NVME=0; SCORE_MEM=0
    SCORE_THERMAL=0; SCORE_LEAK=0; SCORE_KERNEL=0
    GPU_POWER_ANOMALY=0; PROCESS_TRIGGER=""
    KERNEL_EVIDENCE=""; PSTORE_INFO=""; CPU_FREQ_INFO=""; CONTEXT_INFO=""; MCE_NEXT_BOOT=""; POWER_INFO=""
    THERMAL_INFO=""; CONTEXT_NOTE=""; PANIC_POSTURE=""; PANIC_NOTE=""; PANIC_EXPIRY=""; PANIC_TIMER=""
    GPU_EVIDENCE=""; OOM_EVIDENCE=""; NVME_EVIDENCE=""
}

# ---- Kernel fault analysis (the 2026-06 RCA killer category) ----
# Scans the captured dmesg stream AND the kernel journal of the analysed boot
# for oops/GPF/lockup/MCE signatures. Case-sensitive and anchored to the
# kernel's own wording: a case-insensitive "Oops"/"BUG:" also matches
# whoopsie and "debug:" in userspace logs.
KERNEL_FAULT_PATTERN='Oops[: -]|BUG: |kernel BUG at|general protection fault|double fault|invalid opcode:|soft lockup - CPU|Kernel panic|[Mm]achine [Cc]heck|mce: \[Hardware Error\]|mce:.*(error|bank)|RIP: 0010:|hard LOCKUP|rcu.* detected stall|self-detected stall|blocked for more than'

analyze_kernel_faults() {
    local freeze_ts="$1"
    local matches jmatches
    matches=$(grep_dmesg "$KERNEL_FAULT_PATTERN" "$freeze_ts" "$EVIDENCE_WINDOW" cs | { grep -v 'MCE: In-kernel' || true; })

    # The decisive lines usually live in the journal of the crashed boot
    # (this is how the bit-flip GPF was found).
    jmatches=$(journalctl_k "$KERNEL_FAULT_PATTERN" "$freeze_ts" "$EVIDENCE_WINDOW" cs | \
        { grep -v 'MCE: In-kernel' || true; } | tail -n 40)
    if [ -n "$jmatches" ]; then
        matches+="${matches:+$'\n'}[journal]"$'\n'"$jmatches"
    fi

    if echo "$matches" | grep -qE 'general protection fault|Oops|BUG: |kernel BUG at|double fault|[Mm]achine [Cc]heck|mce: \[Hardware Error\]|Kernel panic|hard LOCKUP'; then
        SCORE_KERNEL=4
    elif echo "$matches" | grep -qE 'soft lockup|blocked for more than|invalid opcode|detected stall|self-detected stall'; then
        SCORE_KERNEL=3
    fi
    KERNEL_EVIDENCE="$matches"
}

# Hardware reset reason the next boot reported (AMD), as saved in the crash
# bundle by diag-report.sh. Prints nothing when there is none.
reset_reason_info() {
    [ -n "${ANALYZE_SESSION:-}" ] && [ -n "${FD_ARCHIVE:-}" ] || return 0
    local f
    for f in "$FD_ARCHIVE/crash_${ANALYZE_SESSION}_"*/reset-reason.txt; do
        [ -r "$f" ] || continue
        sed -n '1s/.*Previous system reset reason //p' "$f"
        return 0
    done
}

# Machine-check / EDAC lines the NEXT boot reported about the crashed one (CPU
# error registers can survive the reset). Saved in the crash bundle by
# diag-report.sh: absent file = not checked, empty file = checked, none found.
# Plain call (sets globals): real [Hardware Error] lines raise the kernel
# score; corrected-only lines raise it to 3 at most. Raise-only.
analyze_mce_next_boot() {
    MCE_NEXT_BOOT=""
    [ -n "${ANALYZE_SESSION:-}" ] && [ -n "${FD_ARCHIVE:-}" ] || return 0
    local f lines="" t=0
    for f in "$FD_ARCHIVE/crash_${ANALYZE_SESSION}_"*/mce-next-boot.txt; do
        [ -r "$f" ] || continue
        lines=$(head -n 50 "$f" 2>/dev/null || true)
        if [ -z "$lines" ]; then MCE_NEXT_BOOT="none"; return 0; fi
        MCE_NEXT_BOOT="$lines"
        # corrected-only (never "Uncorrected") caps at 3; anything else is 4
        if [ -z "$(printf '%s\n' "$lines" | grep -avE '(^|[^n])[Cc]orrected|\<CE\>' || true)" ]; then t=3; else t=4; fi
        [ "$SCORE_KERNEL" -ge "$t" ] || SCORE_KERNEL=$t
        KERNEL_EVIDENCE+="${KERNEL_EVIDENCE:+$'\n'}[next-boot machine check] ${lines//$'\n'/$'\n'[next-boot machine check] }"
        return 0
    done
}

# ---- pstore: kernel panic records ----
# One kernel dump is split into part files, each headed "Oops#1 Part10" or
# "Panic#2 Part3" (higher part = older text). systemd-pstore may spread the
# parts over several directories, and the crash bundle holds a second copy.
PSTORE_DECISIVE_PATTERN='Kernel panic - not syncing|RIP: 0010:|CR2:|BUG:|Comm:|general protection fault|Oops: '

# Adds one dump (its part files as "part<TAB>path" arguments) to PSTORE_INFO
# and, when readable text names a fault, to the caller's `evidence`.
pstore_add_record() {
    local label="$1" mt="$2" entry f hdr text="" hits when
    shift 2
    local -a files=()
    while IFS=$'\t' read -r _ f; do files+=("$f"); done \
        < <(printf '%s\n' "$@" | sort -t $'\t' -k1,1nr)
    for f in "${files[@]}"; do
        [ -r "$f" ] || continue
        hdr=""; IFS= read -r hdr 2>/dev/null < "$f" || true
        # no newline added: a line cut at a part boundary is rejoined
        if [[ "$hdr" =~ ^[A-Za-z]+#[0-9]+\ Part[0-9]+ ]]; then
            text+=$(tail -n +2 "$f" 2>/dev/null | tr -d '\0'; echo .)
        else
            text+=$(head -c 1048576 "$f" 2>/dev/null | tr -d '\0'; echo .)
        fi
        text=${text%.}
    done
    when=$(date -d "@$mt" '+%F %T' 2>/dev/null || echo "$mt")
    PSTORE_INFO+="  $when  $label  (${#files[@]} file(s), ${files[0]%/*})"
    [ -r "${files[0]}" ] || PSTORE_INFO+="  [root-only]"
    PSTORE_INFO+=$'\n'

    # Strip printk prefixes so the repeats within one dump collapse.
    hits=$(printf '%s\n' "$text" | { grep -aE "$PSTORE_DECISIVE_PATTERN" || true; })
    [ -n "$hits" ] || hits=$(printf '%s\n' "$text" | { grep -aE "$KERNEL_FAULT_PATTERN" || true; })
    [ -n "$hits" ] || return 0
    hits=$(printf '%s\n' "$hits" | sed -E 's/^(<[0-9]+>)?(\[[ 0-9.]+\] ?)?//' | awk '!seen[$0]++' | tail -n 8)
    evidence+="${evidence:+$'\n'}[pstore $label @ $when] ${hits//$'\n'/$'\n'[pstore $label @ $when] }"
}

# Lists each dump near the freeze once and surfaces its decisive lines as
# kernel-fault evidence. Root-only records are listed but cannot be read
# (fd-pstore-dump copies them into the crash bundle).
analyze_pstore() {
    local freeze_ts="$1" f mt hdr id key part evidence=""
    local -a dirs=() group=()
    local -A copy=()
    PSTORE_INFO=""
    # FD_PSTORE_DIRS (space separated) overrides the system locations (tests).
    read -r -a dirs <<< "${FD_PSTORE_DIRS:-/var/lib/systemd/pstore /sys/fs/pstore}"
    if [ -n "${ANALYZE_SESSION:-}" ] && [ -n "${FD_ARCHIVE:-}" ]; then
        dirs+=("$FD_ARCHIVE/crash_${ANALYZE_SESSION}_"*/pstore.*/copy-*)
    fi
    # The same record file seen twice (live and bundle) counts once; the
    # readable copy wins. dmesg.txt only repeats the parts beside it.
    while IFS=$'\t' read -r mt f; do
        mt=${mt%.*}
        # Records written within 1h before .. 24h after the freeze
        [ "$mt" -ge $((freeze_ts - 3600)) ] && [ "$mt" -le $((freeze_ts + 86400)) ] || continue
        key="${f##*/}@$mt"
        if [ -z "${copy[$key]:-}" ] || { [ ! -r "${copy[$key]}" ] && [ -r "$f" ]; }; then
            copy[$key]="$f"
        fi
    done < <(find "${dirs[@]}" -type f ! -name dmesg.txt -printf '%T@\t%p\n' 2>/dev/null || true)
    [ "${#copy[@]}" -gt 0 ] || return 0

    # Group by header into dumps. A time gap or a repeated part number means
    # another crash that happens to carry the same header.
    local label="" last_mt=0 first_mt=0 seen=" " k m p path
    while IFS=$'\t' read -r k m p path; do
        if [ "${#group[@]}" -gt 0 ] && { [ "$k" != "$label" ] || [ $((m - last_mt)) -gt 60 ] || [[ "$seen" == *" $p "* ]]; }; then
            pstore_add_record "$label" "$first_mt" "${group[@]}"
            group=(); seen=" "
        fi
        [ "${#group[@]}" -gt 0 ] || first_mt=$m
        label="$k"; last_mt=$m; seen+="$p "
        group+=("$p"$'\t'"$path")
    done < <(
        for key in "${!copy[@]}"; do
            f="${copy[$key]}"; mt="${key##*@}"; hdr=""
            [ ! -r "$f" ] || IFS= read -r hdr 2>/dev/null < "$f" || true
            if [[ "$hdr" =~ ^([A-Za-z]+#[0-9]+)\ Part([0-9]+) ]]; then
                id="${BASH_REMATCH[1]}"; part="${BASH_REMATCH[2]}"
            elif [[ "${f##*/}" =~ -efi_pstore-[0-9]{10}([0-9]{2})([0-9]{3})$ ]]; then
                # unreadable: part and dump number are encoded in the name
                id="dump#$((10#${BASH_REMATCH[2]}))"; part=$((10#${BASH_REMATCH[1]}))
            else
                id="${f##*/}"; part=0
            fi
            printf '%s\t%s\t%s\t%s\n' "$id" "$mt" "$part" "$f"
        done | sort -t $'\t' -k1,1 -k2,2n
    )
    pstore_add_record "$label" "$first_mt" "${group[@]}"

    if [ -n "$evidence" ]; then
        SCORE_KERNEL=4
        # first, so journal matches cannot push it out of the report
        KERNEL_EVIDENCE="$evidence${KERNEL_EVIDENCE:+$'\n'$KERNEL_EVIDENCE}"
    elif [ "$SCORE_KERNEL" -lt 3 ]; then
        SCORE_KERNEL=3   # a panic record exists even if no text was captured
    fi
}

# ---- Power supply before death (fast stream: ac=/bat=/vbat_mv=/pbat_mw=/usbN=) ----
# Source changes (mains or a USB-C port going on/off, PD contract change),
# lowest battery voltage, discharge power (only meaningful while Discharging).
analyze_power() {
    POWER_INFO=""
    local freeze_ts="$1" window=120 f fields ts age field v
    local n=0 changes="" prev_src="" src bat_last="?" bat_ts=-1 vmin=999999 pmax=-1 ac="" u="" vbat="" pbat="" st=""
    for f in $(recent_stream_files fast "$freeze_ts" "$window"); do
        while IFS='|' read -ra fields; do
            ts=$(epoch_int "${fields[0]:-}")
            [ -n "$ts" ] || continue
            age=$((freeze_ts - ts))
            (( age >= 0 && age <= window )) || continue
            ac=""; u=""; vbat=""; pbat=""; st=""
            for field in "${fields[@]}"; do
                case "$field" in
                    ac=*)      ac=${field#ac=} ;;
                    bat=*)     st=${field#bat=} ;;
                    vbat_mv=*) vbat=${field#vbat_mv=} ;;
                    pbat_mw=*) pbat=${field#pbat_mw=} ;;
                    usb[0-9]*=*) u+="${field%%=*}:${field#*=} " ;;
                esac
            done
            [ -n "$ac$u$st" ] || continue
            n=$((n + 1))
            src="ac=$ac ${u% }"
            if [ -n "$prev_src" ] && [ "$src" != "$prev_src" ]; then
                changes+="    $(date -d "@$ts" '+%T' 2>/dev/null): ${prev_src} -> ${src}"$'\n'
            fi
            prev_src=$src
            [[ "$vbat" =~ ^[0-9]+$ ]] && [ "$vbat" -gt 0 ] && [ "$vbat" -lt "$vmin" ] && vmin=$vbat
            if [ "$st" = "Discharging" ] && [[ "$pbat" =~ ^[0-9]+$ ]] && [ "$pbat" -gt "$pmax" ]; then pmax=$pbat; fi
            if [ "$ts" -ge "$bat_ts" ]; then bat_ts=$ts; bat_last="$st ($src)"; fi
        done < "$f"
    done
    [ "$n" -gt 0 ] || return 0
    POWER_INFO="  samples=$n in last ${window}s | last: $bat_last"
    [ "$vmin" -eq 999999 ] || POWER_INFO+=" | min battery ${vmin}mV"
    if [ "$pmax" -ge 0 ]; then POWER_INFO+=" | max discharge ${pmax}mW"; else POWER_INFO+=" | discharge power n/a (not discharging)"; fi
    if [ -n "$changes" ]; then
        POWER_INFO+=$'\n'"  power source changes:"$'\n'"${changes%$'\n'}"
    else
        POWER_INFO+=$'\n'"  no power source change in the window"
    fi
}

# ---- CPU frequency posture before death (cpu stream) ----
analyze_cpu_freq() {
    local freeze_ts="$1" window=120
    local n=0 max_seen=0 boost_last="?" taint_last="?" nhi_max=0 f
    local boost_ts=-1 taint_ts=-1 fields ts age field v
    local idle_t_deep=0 idle_t_all=0 idle_seen=0 deep_names=0 dt_c idle_f pair nm ut
    for f in $(recent_stream_files cpu "$freeze_ts" "$window"); do
        while IFS='|' read -ra fields; do
            ts=$(epoch_int "${fields[0]:-}")
            [ -n "$ts" ] || continue
            age=$((freeze_ts - ts))
            (( age >= 0 && age <= window )) || continue
            for field in "${fields[@]}"; do
                case "$field" in
                    fmax=*)  v=${field#fmax=}
                             [ "$v" -gt "$max_seen" ] 2>/dev/null && max_seen=$v ;;
                    nhi=*)   v=${field#nhi=}
                             [ "$v" -gt "$nhi_max" ] 2>/dev/null && nhi_max=$v ;;
                    boost=*) if [ "$ts" -ge "$boost_ts" ]; then boost_last=${field#boost=}; boost_ts=$ts; fi ;;
                    taint=*) if [ "$ts" -ge "$taint_ts" ]; then taint_last=${field#taint=}; taint_ts=$ts; fi ;;
                    dt=*)    v=${field#dt=}; dt_c=""
                             # hundredths of a second; resume gaps (s2idle time is not counted) are skipped
                             [[ "$v" =~ ^([0-9]+)\.([0-9]+)$ ]] && dt_c=$((10#${BASH_REMATCH[1]} * 100 + 10#${BASH_REMATCH[2]:0:2})) ;;
                    idle=*)  idle_f=${field#idle=} ;;
                esac
            done
            if [ -n "${idle_f:-}" ] && [ -n "${dt_c:-}" ] && [ "$dt_c" -le 1000 ]; then
                idle_seen=1
                for pair in ${idle_f//,/ }; do
                    nm=${pair%%:*}; ut=${pair##*/}
                    [[ "$ut" =~ ^[0-9]+$ ]] || continue
                    idle_t_all=$((idle_t_all + ut))
                    case "$nm" in POLL|C1) ;; *) idle_t_deep=$((idle_t_deep + ut)); deep_names=1 ;; esac
                done
            fi
            idle_f=""; dt_c=""
            n=$((n + 1))
        done < "$f"
    done
    if [ "$n" -gt 0 ]; then
        CPU_FREQ_INFO="  samples=$n in last ${window}s | peak core freq ${max_seen}MHz | max cores >90% fmax: $nhi_max | boost=$boost_last | tainted=$taint_last"
        if [ "$idle_seen" -eq 1 ]; then
            if [ "$deep_names" -eq 0 ]; then
                CPU_FREQ_INFO+=$'\n'"  idle states: deep C-states (C2+) not present (disabled?)"
            elif [ "$idle_t_all" -gt 0 ]; then
                CPU_FREQ_INFO+=$'\n'"  idle time in deep C-states (C2+): $((idle_t_deep * 100 / idle_t_all))% of idle time"
            fi
        fi
    fi
}

# ---- Panic posture: settings that turn survivable events into panics ----
# Read from the session's context snapshot (sysctl `key = value` lines and
# the cmdline). hardlockup_panic is left out: a hard lockup is a real hang.
panic_posture_from_context() {
    local ctx="$1" k v cmd w
    PANIC_POSTURE=""; PANIC_EXPIRY=""; PANIC_TIMER=""
    for k in softlockup_panic hung_task_panic panic_on_oops panic_on_warn; do
        v=$(grep -a -m1 "^kernel\.$k = " "$ctx" 2>/dev/null || true)
        [ "${v##*= }" = 1 ] && PANIC_POSTURE+="${PANIC_POSTURE:+ }kernel.$k=1"
    done
    v=$(grep -a -m1 '^panic_arm_until: ' "$ctx" 2>/dev/null || true)
    v=${v##*: }
    [[ "$v" =~ ^[0-9]+$ ]] && PANIC_EXPIRY="$v"
    v=$(grep -a -m1 '^panic_arm_timer: ' "$ctx" 2>/dev/null || true)
    PANIC_TIMER=${v##*: }
    cmd=$(grep -a -m1 '^cmdline' "$ctx" 2>/dev/null || true)
    for w in oops=panic panic_on_warn=1 softlockup_panic=1 hung_task_panic=1; do
        case " $cmd " in *" $w "*) PANIC_POSTURE+="${PANIC_POSTURE:+ }cmdline:$w" ;; esac
    done
    return 0
}

# Plain call (sets PANIC_NOTE) after analyze_kernel_faults: a "Kernel panic"
# preceded by the very event an armed setting escalates is self-inflicted.
analyze_panic_posture() {
    local freeze_ts="${1:-}"
    PANIC_NOTE=""
    [ -n "$PANIC_POSTURE" ] || return 0
    # The snapshot is taken at session start: a recorded expiry before the
    # freeze means the settings were already restored and cannot be the cause.
    if [ -n "$freeze_ts" ] && [ -n "$PANIC_EXPIRY" ] && [ "$PANIC_EXPIRY" -lt "$freeze_ts" ] \
        && { [ -z "$PANIC_TIMER" ] || [ "$PANIC_TIMER" = active ]; }; then
        PANIC_NOTE="  Armed at session start but restored automatically at $(date -d "@$PANIC_EXPIRY" '+%Y-%m-%d %H:%M'), before this freeze: not the cause."
        return 0
    fi
    printf '%s\n' "$KERNEL_EVIDENCE" | grep -aqF 'Kernel panic' || return 0
    local pair
    for pair in 'hung_task_panic=1|blocked for more than|a hung task (D-state > timeout)' \
                'softlockup_panic=1|soft lockup - CPU|a soft lockup' \
                'panic_on_oops=1|Oops[: -]|a kernel oops'; do
        [[ "$PANIC_POSTURE" == *"${pair%%|*}"* ]] || continue
        pair=${pair#*|}
        printf '%s\n' "$KERNEL_EVIDENCE" | grep -aqE "${pair%%|*}" || continue
        PANIC_NOTE+="${PANIC_NOTE:+$'\n'}  The panic followed ${pair#*|} that an armed setting escalates: likely self-inflicted, the event itself may have been survivable."
    done
}

# ---- Context snapshot of the analyzed session ----
load_context() {
    local id="${ANALYZE_SESSION:-}" ctx="" b
    CONTEXT_NOTE=""; PANIC_POSTURE=""
    if [ -n "$id" ]; then
        ctx="$FD_LOGS/context_${id}.log"
        if [ ! -f "$ctx" ]; then
            ctx=""
            for b in "${FD_ARCHIVE:-/nonexistent}/crash_${id}_"*/context_"${id}".log; do
                [ -f "$b" ] && { ctx="$b"; break; }
            done
        fi
    else
        ctx=$(ls -1t "$FD_LOGS"/context_*.log 2>/dev/null | head -1 || true)
    fi
    if [ -n "$ctx" ] && [ -f "$ctx" ]; then
        CONTEXT_INFO=$(grep -aE '^(Linux|cmdline|bios_version|bios_date|microcode|boost|governor|tainted|amd_pstate|idle_driver|power_supplies)' "$ctx" 2>/dev/null | sed 's/^/  /' || true)
        panic_posture_from_context "$ctx"
    elif [ -n "$id" ]; then
        CONTEXT_NOTE="  (no context snapshot recorded for this session)"
    fi
    return 0
}

# NOTE: analyze_gpu/oom/nvme set their SCORE_* and *_EVIDENCE globals
# directly. They must be called as plain statements, never in $(...) —
# a subshell would silently discard the scores (that exact bug shipped
# in v2: GPU/OOM/NVMe severity always displayed NONE).

GPU_PATTERN='amdgpu.*ring.*timeout|amdgpu.*fence.*timeout|amdgpu.*GPU fault|amdgpu.*guilty|amdgpu.*reset|drm.*atomic.*check.*fail|drm.*timed out'

analyze_gpu() {
    local freeze_ts="$1"
    local matches count
    matches=$(grep_dmesg "$GPU_PATTERN" "$freeze_ts")
    count=$(echo "$matches" | grep -c . 2>/dev/null || true)
    count=${count:-0}

    # If the dmesg stream has nothing, fall back to the kernel journal of the
    # analysed boot (persists across GPU recovery).
    if [ "$count" -eq 0 ]; then
        local jmatches jcount
        jmatches=$(journalctl_k "$GPU_PATTERN" "$freeze_ts")
        jcount=$(echo "$jmatches" | grep -c . 2>/dev/null || true)
        jcount=${jcount:-0}
        if [ "$jcount" -gt 0 ]; then
            matches="$jmatches"
            count=$jcount
        fi
    fi

    if [ "$count" -gt 2 ]; then
        SCORE_GPU=4
    elif [ "$count" -gt 0 ]; then
        SCORE_GPU=3
    fi

    # Also check for GPU power anomaly (high power at low utilization = hang signature)
    analyze_gpu_power_anomaly "$freeze_ts"

    GPU_EVIDENCE="$matches"
}

# Hang signature: sustained high power draw at low utilisation. Needs at
# least 3 consecutive samples above 4 W per busy-% AND an absolute power
# above idle (an idle APU reports whole-SoC power, so 5 W at 1% busy is
# normal there).
GPU_ANOMALY_MIN_RUN=3
GPU_ANOMALY_MIN_WATTS=20
GPU_ANOMALY_MAX_BUSY=50

analyze_gpu_power_anomaly() {
    local freeze_ts="$1"
    local window=120 run=0 best_run=0 highest_x100=0
    local f fields ts age busy power field pc ratio_x100

    for f in $(recent_stream_files gpu "$freeze_ts" "$window"); do
        while IFS='|' read -ra fields; do
            ts=$(epoch_int "${fields[0]:-}")
            [ -n "$ts" ] || continue
            age=$((freeze_ts - ts))
            (( age >= 0 && age <= window )) || continue
            busy=""; power=""
            for field in "${fields[@]}"; do
                case "$field" in
                    busy=*) busy=${field#busy=} ;;
                    power=*) power=${field#power=} ;;
                esac
            done
            busy="${busy%%.*}"
            if [[ "$busy" =~ ^[0-9]+$ ]] && [ "$busy" -gt 0 ] && [ "$busy" -le "$GPU_ANOMALY_MAX_BUSY" ] \
                && pc=$(to_centi "$power") \
                && [ "$pc" -ge $((GPU_ANOMALY_MIN_WATTS * 100)) ] && [ "$pc" -gt $((400 * busy)) ]; then
                run=$((run + 1))
                ratio_x100=$((pc / busy))
                [ "$ratio_x100" -gt "$highest_x100" ] && highest_x100=$ratio_x100
                [ "$run" -gt "$best_run" ] && best_run=$run
            else
                run=0
            fi
        done < "$f"
    done

    if [ "$best_run" -ge "$GPU_ANOMALY_MIN_RUN" ]; then
        GPU_POWER_ANOMALY=$(printf '%d.%02d' $((highest_x100 / 100)) $((highest_x100 % 100)))
        if [ "$SCORE_GPU" -lt 3 ]; then
            SCORE_GPU=3
        fi
    fi
}

analyze_process_triggers() {
    local freeze_ts="$1"
    local window=120
    local evidence=""
    local -A early_pids=() late_pids=() late_names=()
    local early_seen=false
    local xorg_early_rss=0 xorg_late_rss=0
    local f fields ts age field top3_field xpss_val proc procs pid pname

    for f in $(recent_stream_files fast "$freeze_ts" "$window"); do
        while IFS='|' read -ra fields; do
            ts=$(epoch_int "${fields[0]:-}")
            [ -n "$ts" ] || continue
            age=$((freeze_ts - ts))
            (( age >= 0 && age <= window )) || continue
            top3_field=""; xpss_val=""
            for field in "${fields[@]}"; do
                case "$field" in
                    xpss=*) xpss_val=${field#xpss=} ;;
                    top3=*) top3_field=${field#top3=} ;;
                esac
            done
            [[ "$xpss_val" =~ ^[0-9]+$ ]] || xpss_val=""
            # Mark early vs late samples (oldest sample in the window = early)
            if [ "$age" -gt $((window / 2)) ] && [ "$early_seen" = false ]; then
                early_seen=true
                if [ -n "$xpss_val" ]; then
                    xorg_early_rss=$xpss_val
                fi
                if [ -n "$top3_field" ]; then
                    IFS=';' read -ra procs <<< "$top3_field"
                    for proc in "${procs[@]}"; do
                        [ -z "$proc" ] && continue
                        pid="${proc%%,*}"
                        [ -n "$pid" ] && early_pids["$pid"]=1
                    done
                fi
            elif [ "$age" -le $((window / 2)) ]; then
                if [ -n "$xpss_val" ] && [ "$xpss_val" -gt "$xorg_late_rss" ]; then
                    xorg_late_rss=$xpss_val
                fi
                if [ -n "$top3_field" ]; then
                    IFS=';' read -ra procs <<< "$top3_field"
                    for proc in "${procs[@]}"; do
                        [ -z "$proc" ] && continue
                        pid="${proc%%,*}"
                        pname="${proc#*,}"
                        pname="${pname%%,*}"
                        [ -n "$pid" ] && late_pids["$pid"]=1
                        [ -n "$pid" ] && [ -n "$pname" ] && late_names["$pid"]="$pname"
                    done
                fi
            fi
        done < "$f"
    done

    # Find newly appeared processes
    local new_procs=""
    for pid in "${!late_pids[@]}"; do
        [ -n "$pid" ] || continue
        [ "$early_seen" = true ] || break   # nothing to compare against
        if [ -z "${early_pids[$pid]:-}" ]; then
            pname="${late_names[$pid]:-$pid}"
            [ -n "$new_procs" ] && new_procs+=", "
            new_procs+="$pname(pid=$pid)"
        fi
    done

    if [ -n "$new_procs" ]; then
        evidence+="  Processes newly at top-3 RSS in last 60s: $new_procs"$'\n'
    fi

    # Xorg RSS jump
    if [ "$xorg_early_rss" -gt 0 ] && [ "$xorg_late_rss" -gt 0 ]; then
        local xorg_delta=$((xorg_late_rss - xorg_early_rss))
        if [ "$xorg_delta" -gt 20000 ]; then
            evidence+="  Xorg RSS jumped ${xorg_delta}KB in last 60s ($xorg_early_rss -> $xorg_late_rss)"$'\n'
        fi
    fi

    # Per-process RSS growth from watchdog in last 5 minutes
    local -A watchdog_rss_early=() watchdog_rss_late=() watchdog_pname=()
    local wpid wrss wname
    for f in $(recent_stream_files watchdog "$freeze_ts" 300); do
        while IFS='|' read -ra fields; do
            ts=$(epoch_int "${fields[0]:-}")
            [ -n "$ts" ] || continue
            age=$((freeze_ts - ts))
            (( age >= 0 && age <= 300 )) || continue
            wpid=""; wrss=""; wname=""
            for field in "${fields[@]}"; do
                case "$field" in
                    pid=*) wpid=${field#pid=} ;;
                    rss=*) wrss=${field#rss=} ;;
                    target=*) wname=${field#target=} ;;
                esac
            done
            [ -z "$wpid" ] && continue
            if [ "$age" -gt 150 ] && [ -z "${watchdog_rss_early[$wpid]:-}" ]; then
                watchdog_rss_early["$wpid"]=$wrss
                watchdog_pname["$wpid"]=$wname
            elif [ "$age" -le 150 ]; then
                watchdog_rss_late["$wpid"]=$wrss      # oldest-first walk: last write is the newest sample
                watchdog_pname["$wpid"]=$wname
            fi
        done < "$f"
    done

    local leak_procs="" early late e_int l_int delta
    for pid in "${!watchdog_rss_late[@]}"; do
        [ -n "$pid" ] || continue
        early=${watchdog_rss_early[$pid]:-0}
        late=${watchdog_rss_late[$pid]:-0}
        e_int=${early%.*}; l_int=${late%.*}
        [[ "$e_int" =~ ^[0-9]+$ && "$l_int" =~ ^[0-9]+$ ]] || continue
        if [ "$e_int" -gt 0 ] && [ "$l_int" -gt 0 ]; then
            delta=$((l_int - e_int))
            if [ "$delta" -gt 20 ]; then
                pname="${watchdog_pname[$pid]:-pid=$pid}"
                [ -n "$leak_procs" ] && leak_procs+=", "
                leak_procs+="${pname}(+${delta}MB RSS)"
            fi
        fi
    done

    if [ -n "$leak_procs" ]; then
        evidence+="  RSS growth >20MB: $leak_procs"$'\n'
    fi

    PROCESS_TRIGGER="$evidence"
    return 0
}

analyze_oom() {
    local freeze_ts="$1"
    local matches count
    matches=$(grep_dmesg "Out of memory|invoked oom-killer|Killed process" "$freeze_ts")
    count=$(echo "$matches" | grep -c . 2>/dev/null || true)
    count=${count:-0}
    if [ "$count" -gt 0 ]; then
        SCORE_OOM=4
    fi
    OOM_EVIDENCE="$matches"
}

analyze_nvme() {
    local freeze_ts="$1"
    local matches count
    # Anchored on the driver prefix ("nvme0:", "nvme nvme0:", "nvme0n1:"):
    # a bare "nvme.*timeout" also matched kernel command lines naming
    # nvme_core.* next to amdgpu.lockup_timeout.
    matches=$(grep_dmesg "nvme[^ ]*: .*(I/O error|abort|timeout|\bfault|controller (is )?(down|reset))" "$freeze_ts")
    count=$(echo "$matches" | grep -c . 2>/dev/null || true)
    count=${count:-0}
    if [ "$count" -gt 0 ]; then
        SCORE_NVME=3
    fi
    NVME_EVIDENCE="$matches"
}

analyze_memory_pressure() {
    local freeze_ts="$1"
    local psi_evidence="" swap_evidence="" swap_seen=false
    local f fields ts age field psimf swapf swapt swapc

    for f in $(recent_stream_files fast "$freeze_ts" 300); do
        while IFS='|' read -ra fields; do
            ts=$(epoch_int "${fields[0]:-}")
            [ -n "$ts" ] || continue
            age=$((freeze_ts - ts))
            (( age >= 0 && age <= 300 )) || continue
            psimf=""; swapf=""; swapt=""; swapc=""
            for field in "${fields[@]}"; do
                case "$field" in
                    psimf=*) psimf=${field#psimf=} ;;
                    swapf=*) swapf=${field#swapf=} ;;
                    swapt=*) swapt=${field#swapt=} ;;
                    swapc=*) swapc=${field#swapc=} ;;
                esac
            done
            psimf="${psimf%%.*}"; swapf="${swapf%%.*}"; swapt="${swapt%%.*}"; swapc="${swapc%%.*}"
            if [[ "$psimf" =~ ^[0-9]+$ ]] && [ "$psimf" -gt 80 ]; then
                psi_evidence+="psi_mem_full=$psimf at ts=$ts"$'\n'
            fi
            # A machine without swap always reports swapf=0: only count low
            # swap when swap exists (swapt>0 if recorded, otherwise any
            # sample that ever showed free or cached swap).
            if [[ "$swapt" =~ ^[0-9]+$ ]]; then
                [ "$swapt" -gt 0 ] && swap_seen=true
            elif { [[ "$swapf" =~ ^[0-9]+$ ]] && [ "$swapf" -gt 0 ]; } || { [[ "$swapc" =~ ^[0-9]+$ ]] && [ "$swapc" -gt 0 ]; }; then
                swap_seen=true
            fi
            if [[ "$swapf" =~ ^[0-9]+$ ]] && [ "$swapf" -lt 100 ]; then
                swap_evidence+="swap_free_mb=$swapf at ts=$ts"$'\n'
            fi
        done < "$f"
    done

    if [ -n "$psi_evidence" ]; then
        SCORE_MEM=3
    elif [ "$swap_seen" = true ] && [ -n "$swap_evidence" ]; then
        SCORE_MEM=3
    fi
}

analyze_thermal() {
    local freeze_ts="$1"
    local max_gpu=0 max_cpu=0 f fields ts age field gtemp ctemp
    for f in $(recent_stream_files fast "$freeze_ts" 300); do
        while IFS='|' read -ra fields; do
            ts=$(epoch_int "${fields[0]:-}")
            [ -n "$ts" ] || continue
            age=$((freeze_ts - ts))
            (( age >= 0 && age <= 300 )) || continue
            gtemp=0; ctemp=0
            for field in "${fields[@]}"; do
                case "$field" in
                    gtemp=*) gtemp=${field#gtemp=} ;;
                    ctemp=*) ctemp=${field#ctemp=} ;;
                esac
            done
            gtemp=${gtemp%%.*}; ctemp=${ctemp%%.*}
            [[ "$gtemp" =~ ^[0-9]+$ ]] && [ "$gtemp" -gt "$max_gpu" ] && max_gpu=$gtemp
            [[ "$ctemp" =~ ^[0-9]+$ ]] && [ "$ctemp" -gt "$max_cpu" ] && max_cpu=$ctemp
        done < "$f"
    done
    THERMAL_INFO=""
    if [ "$max_gpu" -gt 95 ]; then
        THERMAL_INFO+="GPU ${max_gpu}°C "
    fi
    if [ "$max_cpu" -gt 95 ]; then
        THERMAL_INFO+="CPU ${max_cpu}°C "
    fi
    if [ -n "$THERMAL_INFO" ]; then SCORE_THERMAL=3; fi
}

analyze_leak() {
    local freeze_ts="$1"
    if [ -n "$PROCESS_TRIGGER" ]; then
        if echo "$PROCESS_TRIGGER" | grep -q "RSS growth >20MB"; then
            SCORE_LEAK=3
        fi
    fi
}

# ---- Same-boot crash correlation ----
check_same_boot_crashes() {
    local boot_id="$1"
    local current_session="$2"
    local crash_count=0
    local sessions_list=""

    # Get this session's start time for ordering
    local cur_start="" cur_sf
    if [ -n "$current_session" ]; then
        cur_sf=$(find_session_file "$current_session" 2>/dev/null) || cur_sf=""
        if [ -n "$cur_sf" ]; then
            cur_start=$(session_field "$cur_sf" started_at)
        fi
    fi

    local f fname bid st f_start detected
    for f in "$FD_LOGS/sessions/"*.session; do
        [ -f "$f" ] || continue
        [ -L "$f" ] && continue
        fname=$(basename "$f" .session)
        bid=$(session_field "$f" boot_id)
        st=$(session_field "$f" status)
        if [ "$bid" = "$boot_id" ] && [ "$st" = "crashed" ] && [ "$fname" != "$current_session" ]; then
            # Only count crashes that occurred before this session started
            f_start=$(session_field "$f" started_at)
            if [ -z "$cur_start" ] || [ -z "$f_start" ] || [[ "$f_start" < "$cur_start" ]]; then
                crash_count=$((crash_count + 1))
                detected=$(session_field "$f" detected_at)
                [ -n "$detected" ] && sessions_list+="    $detected  $fname"$'\n'
            fi
        fi
    done
    if [ "$crash_count" -gt 0 ]; then
        echo "$crash_count|$sessions_list"
    fi
    return 0
}

# ---- Report generation ----
severity_label() {
    case "$1" in
        4) echo "HIGH" ;;
        3) echo "MEDIUM" ;;
        2) echo "LOW" ;;
        *) echo "NONE" ;;
    esac
}

severity_blocks() {
    case "$1" in
        4) echo -e "\e[31m████\e[0m" ;;
        3) echo -e "\e[33m███ \e[0m" ;;
        2) echo -e "\e[32m██  \e[0m" ;;
        *) echo "█   " ;;
    esac
}

# Last 10 lines of <stream> written by the analysed session before the freeze.
# Segments are window-aligned, so a recovery boot may append to the crashed
# session's file: lines are bounded by their own timestamps (leading epoch,
# "=== SNAPSHOT <epoch>" header or "@rcv=<epoch>" suffix), not by file edges.
# Lines without a timestamp follow the decision of the line before them.
excerpt_lines() {
    local stream="$1" freeze_ts="$2" lo=0 f
    if [[ "${ANALYZE_SESSION:-}" =~ _([0-9]+)$ ]]; then lo="${BASH_REMATCH[1]}"; fi
    local -a files=()
    while IFS= read -r f; do
        [ -n "$f" ] && files+=("$f")
    done < <(segment_files "$stream" "$freeze_ts" 900 6)
    [ "${#files[@]}" -gt 0 ] || return 0
    cat -- "${files[@]}" 2>/dev/null | awk -v lo="$lo" -v hi="$((freeze_ts + EVIDENCE_SLACK))" '
        BEGIN { keep = 1 }
        {
            e = -1
            if (match($0, /@rcv=[0-9]+/)) e = substr($0, RSTART + 5, RLENGTH - 5) + 0
            else if (match($0, /^=== SNAPSHOT [0-9]+/)) e = substr($0, 14, RLENGTH - 13) + 0
            else if (match($0, /^[0-9]+/) && RLENGTH >= 6) e = substr($0, 1, RLENGTH) + 0
            if (e >= 0) keep = (e >= lo && e <= hi)
            if (keep) { buf[n % 10] = $0; n++ }
        }
        END { for (i = (n > 10 ? n - 10 : 0); i < n; i++) print buf[i % 10] }'
}

generate_report() {
    local freeze_ts="$1"
    local report_file="$2"

    reset_analysis_state

    local ftime_str
    ftime_str=$(date -d "@$freeze_ts" --iso-8601=seconds 2>/dev/null || echo "$freeze_ts")

    # Plain calls (NOT $(...)): these set SCORE_* and *_EVIDENCE globals;
    # a subshell would discard the scores.
    analyze_gpu "$freeze_ts"
    analyze_oom "$freeze_ts"
    analyze_nvme "$freeze_ts"
    local gpu_evidence="$GPU_EVIDENCE" oom_evidence="$OOM_EVIDENCE" nvme_evidence="$NVME_EVIDENCE"
    analyze_memory_pressure "$freeze_ts"
    analyze_thermal "$freeze_ts"
    analyze_process_triggers "$freeze_ts"
    analyze_leak "$freeze_ts"
    analyze_kernel_faults "$freeze_ts"
    analyze_pstore "$freeze_ts"
    analyze_mce_next_boot
    analyze_cpu_freq "$freeze_ts"
    analyze_power "$freeze_ts"
    load_context
    analyze_panic_posture "$freeze_ts"

    local same_boot_info
    same_boot_info=$(check_same_boot_crashes "${ANALYZE_BOOT:-$CURRENT_BOOT}" "${ANALYZE_SESSION:-}")

    # Section visibility (both focus flags together mean "everything")
    local show_gpu=true show_oom=true show_nvme=true show_mem=true
    local show_thermal=true show_leak=true show_trigger=true
    if [ "$GPU_ONLY" = true ] && [ "$MEMORY_ONLY" = false ]; then
        show_oom=false; show_nvme=false; show_mem=false; show_leak=false; show_trigger=false
    elif [ "$MEMORY_ONLY" = true ] && [ "$GPU_ONLY" = false ]; then
        show_gpu=false; show_nvme=false; show_thermal=false
    fi
    local ev_lines=5
    [ "$QUICK_MODE" = true ] && ev_lines=3

    {
        echo "FREEZE DIAGNOSIS REPORT — $ftime_str"
        echo "═══════════════════════════════════════════════"
        local session_label="${ANALYZE_SESSION:-${ANALYZE_BOOT:-$CURRENT_BOOT}}"
        echo "Session: $session_label"
        echo "Freeze at: $ftime_str"
        local reset_reason; reset_reason=$(reset_reason_info)
        [ -z "$reset_reason" ] || echo "Hardware reset reason (next boot): $reset_reason"
        case "$MCE_NEXT_BOOT" in
            "") ;;
            none) echo "Machine-check lines (next boot): none reported" ;;
            *)  echo "Machine-check lines (next boot): $(printf '%s\n' "$MCE_NEXT_BOOT" | wc -l) line(s)"
                printf '%s\n' "$MCE_NEXT_BOOT" | head -3 | sed 's/^/  /' ;;
        esac
        if [ -n "$same_boot_info" ]; then
            local crash_count="${same_boot_info%%|*}"
            local crash_list="${same_boot_info#*|}"
            echo "Same-boot crashes: $crash_count previous crash(es) in this boot"
            while IFS= read -r l; do echo "  $l"; done <<< "$crash_list"
        fi
        if [ -n "$CONTEXT_INFO" ]; then
            echo "SESSION CONTEXT (kernel / firmware / freq posture)"
            echo "$CONTEXT_INFO"
        elif [ -n "$CONTEXT_NOTE" ]; then
            echo "SESSION CONTEXT"
            echo "$CONTEXT_NOTE"
        fi
        if [ -n "$PANIC_POSTURE" ]; then
            echo "PANIC POSTURE: armed (can turn survivable events into panics): $PANIC_POSTURE"
            [ -z "$PANIC_NOTE" ] || echo "$PANIC_NOTE"
            if [ -n "$PANIC_EXPIRY" ] && { [ -z "$PANIC_TIMER" ] || [ "$PANIC_TIMER" = active ]; }; then
                # PANIC_NOTE already says so when the expiry preceded the freeze
                [ "$PANIC_EXPIRY" -lt "${freeze_ts:-0}" ] || \
                    echo "  freeze-diag restores safe values automatically at $(date -d "@$PANIC_EXPIRY" '+%Y-%m-%d %H:%M')."
            else
                echo "  NO working expiry (none recorded or its timer was not running): these settings stay until changed."
            fi
            echo "  Recommended safe values: 0 for each (log the event, keep running)."
            echo "  Run: bash diag-harden.sh --relax-panic   (sysctls; cmdline options need a GRUB edit)"
            echo "  Keep them armed only while deliberately capturing a freeze."
        fi
        echo ""

        echo "FINDINGS (severity: ████ HIGH  ███ MEDIUM  ██ LOW  █ NONE)"
        echo ""

        # Kernel faults first — if present they reclassify everything else
        echo "$(severity_blocks "$SCORE_KERNEL") KERNEL FAULT ($(severity_label "$SCORE_KERNEL"))"
        if [ -n "$KERNEL_EVIDENCE" ]; then
            echo "$KERNEL_EVIDENCE" | head -30 | while IFS= read -r l; do echo "  $l"; done
            echo "  NOTE: oops/GPF/lockup lines are kernel-level faults that"
            echo "  userspace cannot cause — suspect kernel bug or hardware"
            echo "  (repeated single-bit pointer corruption across kernels = HW)."
        else
            echo "  No kernel oops/GPF/lockup/MCE evidence captured."
        fi
        if [ -n "$PSTORE_INFO" ]; then
            echo "  Panic records (pstore) near this freeze:"
            printf '%s' "$PSTORE_INFO"
            if [[ "$PSTORE_INFO" == *"[root-only]"* ]]; then
                echo "  (root-only records are copied into archive/ crash bundles when fd-pstore-dump is installed)"
            fi
        fi
        echo ""

        # CPU frequency posture at death
        if [ -n "$CPU_FREQ_INFO" ]; then
            echo "CPU FREQ BEFORE FREEZE (transient/boost forensics)"
            echo "$CPU_FREQ_INFO"
            echo ""
        fi

        if [ -n "$POWER_INFO" ]; then
            echo "POWER BEFORE FREEZE (supply/charger forensics)"
            echo "$POWER_INFO"
            echo ""
        fi

        # GPU
        if [ "$show_gpu" = true ]; then
            echo "$(severity_blocks "$SCORE_GPU") GPU HANG ($(severity_label "$SCORE_GPU"))"
            if [ -n "$gpu_evidence" ]; then
                echo "$gpu_evidence" | tail -n "$ev_lines" | while IFS= read -r l; do echo "  $l"; done
            fi
            if [ "$GPU_POWER_ANOMALY" != 0 ]; then
                echo "  GPU power anomaly: ${GPU_POWER_ANOMALY}W per % busy (threshold >4.0, sustained)"
            fi
            if [ -z "$gpu_evidence" ] && [ "$GPU_POWER_ANOMALY" = 0 ]; then
                echo "  No GPU fault evidence in dmesg or journal."
            fi
            echo ""
        fi

        # OOM
        if [ "$show_oom" = true ]; then
            echo "$(severity_blocks "$SCORE_OOM") OOM ($(severity_label "$SCORE_OOM"))"
            if [ -n "$oom_evidence" ]; then
                echo "$oom_evidence" | tail -n "$ev_lines" | while IFS= read -r l; do echo "  $l"; done
            else
                echo "  No OOM killer activity in dmesg or journal."
            fi
            echo ""
        fi

        # NVMe
        if [ "$show_nvme" = true ]; then
            echo "$(severity_blocks "$SCORE_NVME") NVMe ($(severity_label "$SCORE_NVME"))"
            if [ -n "$nvme_evidence" ]; then
                echo "$nvme_evidence" | tail -n "$ev_lines" | while IFS= read -r l; do echo "  $l"; done
            else
                echo "  No NVMe errors in dmesg or journal."
            fi
            echo ""
        fi

        # Memory pressure
        if [ "$show_mem" = true ]; then
            echo "$(severity_blocks "$SCORE_MEM") MEMORY PRESSURE ($(severity_label "$SCORE_MEM"))"
            if [ "$SCORE_MEM" -gt 0 ]; then
                echo "  High memory pressure before freeze (PSI / swap)."
            else
                echo "  Normal memory pressure leading to freeze."
            fi
            echo ""
        fi

        # Thermal
        if [ "$show_thermal" = true ]; then
            echo "$(severity_blocks "$SCORE_THERMAL") THERMAL ($(severity_label "$SCORE_THERMAL"))"
            if [ "$SCORE_THERMAL" -gt 0 ]; then
                echo "  Temperature exceeded 95°C before freeze: ${THERMAL_INFO% }"
            else
                echo "  Temperatures within safe range."
            fi
            echo ""
        fi

        # Process leak
        if [ "$show_leak" = true ]; then
            echo "$(severity_blocks "$SCORE_LEAK") PROCESS LEAK ($(severity_label "$SCORE_LEAK"))"
            if [ "$SCORE_LEAK" -gt 0 ]; then
                echo "  Process RSS growth detected (see trigger analysis below)."
            else
                echo "  No significant memory leak detected."
            fi
            echo ""
        fi

        # Process trigger analysis
        if [ "$show_trigger" = true ] && [ -n "$PROCESS_TRIGGER" ]; then
            echo "PROCESS TRIGGER ANALYSIS (60s window before freeze)"
            echo "───────────────────────────────────────────────────"
            echo -n "$PROCESS_TRIGGER"
            echo ""
        fi

        # Raw excerpts (not in the 1-page quick summary)
        if [ "$QUICK_MODE" != true ]; then
            echo "RAW LOG EXCERPTS (last 10 lines each stream)"
            echo "─────────────────────────────────────────────"
            local stream lf
            for stream in heartbeat fast cpu gpu watchdog detailed dmesg; do
                echo "--- $stream ---"
                lf=$(excerpt_lines "$stream" "$freeze_ts")
                if [ -n "$lf" ]; then
                    printf '%s\n' "$lf"
                else
                    echo "(no logs)"
                fi
                echo ""
            done
        fi

        echo "Full report saved to: $report_file"
    } > "$report_file"
}

# ---- Target resolution and analysis run ----
# Resolves ANALYZE_* into a concrete session/boot and FREEZE_TS.
# Returns 1 (after printing why) when there is nothing to analyse.
resolve_target() {
    local sf="" detected_fallback
    session_file=""
    FREEZE_TS=0

    if [ "$ANALYZE_CURRENT" = true ]; then
        ANALYZE_SESSION=""
        ANALYZE_BOOT="$CURRENT_BOOT"
    else
        if [ -n "$ANALYZE_SESSION" ]; then
            :
        elif [ -n "$ANALYZE_BOOT" ]; then
            ANALYZE_SESSION="$ANALYZE_BOOT"
        else
            crashed=$(latest_crashed_session)
            if [ -z "$crashed" ]; then
                echo "No crashed session found. Use --current for live analysis or --session <id>." >&2
                return 1
            fi
            ANALYZE_SESSION="$crashed"
        fi
        # A bare boot id resolves to that boot's newest session
        sf=$(find_session_file "$ANALYZE_SESSION" 2>/dev/null) || sf=""
        if [ -n "$sf" ]; then
            session_file="$sf"
            ANALYZE_SESSION=$(basename "$sf" .session)
        fi
        ANALYZE_BOOT=$(session_id_to_boot "$ANALYZE_SESSION")
        if [ -z "$sf" ]; then
            if [[ ! "$ANALYZE_SESSION" =~ _[0-9]+$ ]]; then
                if [ "$ANALYZE_SESSION" = "$CURRENT_BOOT" ]; then
                    ANALYZE_CURRENT=true
                    ANALYZE_SESSION=""
                else
                    echo "No session recorded for boot $ANALYZE_SESSION." >&2
                    return 1
                fi
            fi
            echo "Warning: no session marker found — using all available logs." >&2
        fi
    fi

    if [ "$ANALYZE_CURRENT" = true ]; then
        if [ "$(find_freeze_time "")" -eq 0 ]; then
            echo "No heartbeat logs found. Ensure collectors are running." >&2
            return 1
        fi
        FREEZE_TS=$(ts_epoch)
        return 0
    fi

    FREEZE_TS=$(find_freeze_time "$ANALYZE_SESSION")
    # Fallback: when pre-crash logs are purged, use session marker detected_at
    if [ -z "$FREEZE_TS" ] || [ "$FREEZE_TS" -eq 0 ]; then
        FREEZE_TS=0
        if [ -n "$session_file" ] && [ -f "$session_file" ]; then
            detected_fallback=$(session_field "$session_file" detected_at)
            if [ -n "$detected_fallback" ]; then
                FREEZE_TS=$(date -d "$detected_fallback" +%s 2>/dev/null || echo 0)
                if [ "$FREEZE_TS" -ne 0 ]; then
                    echo "Warning: pre-crash data purged — using detection time." >&2
                    # Detection happens in the recovery boot: never anchor the
                    # windows past the start of the next session.
                    local nxt=0
                    if [[ "$ANALYZE_SESSION" =~ _([0-9]+)$ ]]; then
                        nxt=$(next_session_start "${BASH_REMATCH[1]}")
                    fi
                    if [ "$nxt" -gt 0 ] && [ "$FREEZE_TS" -ge "$nxt" ]; then
                        FREEZE_TS=$((nxt - 1))
                    fi
                fi
            fi
        fi
        if [ "$FREEZE_TS" -eq 0 ]; then
            echo "No heartbeat logs found. Ensure collectors are running." >&2
            return 1
        fi
    fi
    return 0
}

run_analysis() {
    resolve_target || return 1
    local report_file="${OUTPUT_FILE:-$FD_REPORTS/report_$(ts_dt).txt}"
    mkdir -p "$(dirname "$report_file")" 2>/dev/null || true
    generate_report "$FREEZE_TS" "$report_file"
    echo ""
    cat "$report_file"
    return 0
}

# ---- Interactive menu ----
reset_selection() {
    ANALYZE_SESSION=""
    ANALYZE_BOOT=""
    ANALYZE_CURRENT=false
    GPU_ONLY=false
    MEMORY_ONLY=false
    QUICK_MODE=false
    OUTPUT_FILE=""
}

interactive_menu() {
    clear 2>/dev/null || true
    echo "╔══════════════════════════════════════════╗"
    echo "║       FREEZE DIAGNOSIS — ANALYZER       ║"
    echo "╚══════════════════════════════════════════╝"
    echo ""
    echo "  [1] Auto-detect and analyze last crash"
    echo "  [2] List all recorded sessions"
    echo "  [3] Analyze specific session"
    echo "  [4] Quick GPU hang check (current session)"
    echo "  [5] Quick memory pressure check (current)"
    echo "  [6] Full report (current session)"
    echo "  [q] Quit"
    echo ""

    local choice=""
    read -r -p "  Choice: " choice || { echo ""; exit 0; }
    case "$choice" in
        1)
            ANALYZE_CURRENT=false
            local latest
            latest=$(latest_crashed_session)
            if [ -z "$latest" ]; then
                echo "  No crashed session found. Run with --current for live analysis."
                read -r -p "  Press Enter to continue..." || exit 0
            else
                ANALYZE_SESSION="$latest"
                ANALYZE_BOOT=$(session_id_to_boot "$latest")
                echo "  Analyzing session: $latest"
            fi
            ;;
        2)
            echo "  Recorded sessions (* = current boot):"
            local s fname status started bid marker
            for s in "$FD_LOGS/sessions/"*.session; do
                [ -f "$s" ] || continue
                [ -L "$s" ] && continue
                fname=$(basename "$s" .session)
                status=$(session_field "$s" status)
                started=$(session_field "$s" started_at)
                bid=$(session_field "$s" boot_id)
                marker=" "
                [ "$bid" = "$CURRENT_BOOT" ] && marker="*"
                echo "  $marker $fname  $status  $started"
            done
            read -r -p "  Press Enter to continue..." || exit 0
            ;;
        3)
            ANALYZE_CURRENT=false
            read -r -p "  Enter session_id (or boot_id): " ANALYZE_SESSION || exit 0
            ANALYZE_BOOT=$(session_id_to_boot "$ANALYZE_SESSION")
            ;;
        4)
            ANALYZE_CURRENT=true
            GPU_ONLY=true
            QUICK_MODE=true
            ;;
        5)
            ANALYZE_CURRENT=true
            MEMORY_ONLY=true
            QUICK_MODE=true
            ;;
        6)
            ANALYZE_CURRENT=true
            ;;
        q|Q)
            echo "  Goodbye."
            exit 0
            ;;
        *)
            echo "  Invalid choice."
            read -r -p "  Press Enter..." || exit 0
            ;;
    esac
    return 0
}

interactive_loop() {
    while true; do
        interactive_menu
        # Nothing selected (list sessions, errors, invalid key): back to the menu
        if [ -n "$ANALYZE_SESSION" ] || [ -n "$ANALYZE_BOOT" ] || [ "$ANALYZE_CURRENT" = true ]; then
            run_analysis || true
            echo ""
            read -r -p "Press Enter to continue..." || exit 0
        fi
        reset_selection
    done
}

# ---- Main execution ----
main() {
    if [ $# -gt 0 ]; then HAD_ARGS=true; fi
    parse_args "$@"
    CURRENT_BOOT=$(current_boot_id)

    if [ "$HAD_ARGS" = false ] || [ "$INTERACTIVE_MODE" = true ]; then
        INTERACTIVE_MODE=true
        interactive_loop
    else
        run_analysis || exit 1
    fi
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi
