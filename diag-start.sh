#!/bin/bash
# diag-start.sh — freeze-diag launcher / installer
# Usage:
#   diag-start.sh                Launch collectors (called by systemd or manually)
#   diag-start.sh --install      One-time setup: sudoers, systemd enable, start
#   diag-start.sh --help         Show usage

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
source "$SCRIPT_DIR/diag.conf"

# ---- Handle --install before sourcing lib_common (avoids PID lock conflict) ----
if [ "${1:-}" = "--install" ]; then
    echo ""
    echo "╔══════════════════════════════════════════════════╗"
    echo "║      FREEZE DIAGNOSIS — ONE-TIME INSTALLER      ║"
    echo "╚══════════════════════════════════════════════════╝"
    echo ""

    # Run as the normal user: the user systemd manager, $HOME and the sudoers
    # entry all belong to this account. Privileged steps call sudo themselves.
    if [ "$(id -u)" -eq 0 ]; then
        echo "  [FAIL] Do not run --install with sudo or as root."
        echo "         Run it as your normal user; it asks for sudo only where needed."
        exit 1
    fi
    TARGET_USER="$(id -un)"
    if ! [[ "$TARGET_USER" =~ ^[a-z_][a-z0-9_-]*$ ]]; then
        echo "  [FAIL] Unsupported user name for sudoers: $TARGET_USER"
        exit 1
    fi

    # The root pstore helper drops privileges with util-linux setpriv.
    if [ ! -x "${FD_SETPRIV_BIN:-/usr/bin/setpriv}" ]; then
        echo "  [FAIL] ${FD_SETPRIV_BIN:-/usr/bin/setpriv} not found (package util-linux)."
        echo "         fd-pstore-dump requires it; install util-linux and re-run --install."
        exit 1
    fi

    # The unit's ExecStart carries this directory as an executable path, where
    # systemd does no $-expansion and rejects quotes and backslashes outright.
    case "$SCRIPT_DIR" in
        *[\$\"\\]*|*$'\n'*)
            echo "  [FAIL] The install directory contains a character the systemd unit cannot hold:"
            echo "         \$  \"  \\  or a newline. Move the toolkit to a plain path and re-run --install."
            echo "         ($SCRIPT_DIR)"
            exit 1 ;;
    esac

    # sudo works from cached credentials, or we have a terminal to ask on.
    # The shipped sudoers drop-in pins exact commands, so a bare probe such as
    # "sudo -n true" says nothing about it; "sudo -v" only asks for credentials.
    HAVE_SUDO=0
    if sudo -n -v 2>/dev/null || { [ -t 0 ] && sudo -v; }; then HAVE_SUDO=1; fi

    SYSTEMD_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user"
    SUDOERS_SRC="$SCRIPT_DIR/sudoers-freeze-diag"
    SUDOERS_DST="/etc/sudoers.d/freeze-diag"
    SERVICE_SRC="$SCRIPT_DIR/freeze-diag.service"
    SERVICE_DST="$SYSTEMD_DIR/freeze-diag.service"

    # ---- Step 1: Install sudoers ----
    echo "── Step 1/4: sudoers drop-in ──"
    if [ "$HAVE_SUDO" -eq 1 ]; then
        SUDOERS_TMP="$(mktemp)"
        trap 'rm -f "$SUDOERS_TMP"' EXIT
        sed "s/<USERNAME>/$TARGET_USER/g" "$SUDOERS_SRC" > "$SUDOERS_TMP"
        # The installed file is root-only (0440): compare as root. A copy with
        # the unsubstituted placeholder differs, so it is replaced.
        if sudo cmp -s "$SUDOERS_TMP" "$SUDOERS_DST" 2>/dev/null; then
            echo "  [SKIP] Already installed: $SUDOERS_DST"
        else
            echo "  Installing $SUDOERS_DST for user $TARGET_USER ..."
            # Stage under a dotted name (sudo ignores it), validate the root-owned
            # copy, then rename into place: no window to swap the file after checking.
            STAGE="/etc/sudoers.d/.freeze-diag.new"
            if sudo install -m 0440 -o root -g root "$SUDOERS_TMP" "$STAGE" \
                && sudo visudo -cf "$STAGE" > /dev/null \
                && sudo mv -f "$STAGE" "$SUDOERS_DST"; then
                echo "  [OK] Installed. Allows passwordless: dmesg, journalctl, tee debug_mask"
            else
                sudo rm -f "$STAGE" || true
                echo "  [FAIL] sudoers install or validation failed; nothing changed."
            fi
        fi
    else
        echo "  [WARN] sudo required but not available."
        echo "         Re-run this installer from a terminal, or as root:"
        echo "         t=\$(mktemp) && sed 's/<USERNAME>/$TARGET_USER/' $(printf '%q' "$SUDOERS_SRC") > \"\$t\" \\"
        echo "           && visudo -cf \"\$t\" && install -m 0440 \"\$t\" $SUDOERS_DST"
    fi

    # ---- Install pstore dump helper (root-owned) ----
    PSTORE_SRC="$SCRIPT_DIR/bin/fd-pstore-dump"
    PSTORE_DST="/usr/local/bin/fd-pstore-dump"   # fixed: must match the sudoers rule
    if [ -f "$PSTORE_SRC" ]; then
        if cmp -s "$PSTORE_SRC" "$PSTORE_DST" 2>/dev/null; then
            echo "  [SKIP] pstore helper up-to-date: $PSTORE_DST"
        elif [ "$HAVE_SUDO" -eq 1 ]; then
            if sudo install -m 0755 -o root -g root "$PSTORE_SRC" "$PSTORE_DST"; then
                echo "  [OK] Installed $PSTORE_DST (panic records become harvestable)"
            else
                echo "  [FAIL] Could not install $PSTORE_DST; panic records will not be harvested."
            fi
        else
            echo "  [WARN] Could not install $PSTORE_DST (needs sudo). Run manually:"
            echo "         sudo install -m 0755 -o root -g root $(printf '%q' "$PSTORE_SRC") $PSTORE_DST"
        fi
    fi

    # Verify the drop-in works. Cached credentials are dropped only now, after
    # every privileged step, so this tests the NOPASSWD rule itself.
    sudo -k 2>/dev/null || true
    if sudo -n /usr/bin/dmesg --time-format iso > /dev/null 2>&1; then
        echo "  [OK] sudo dmesg works — kernel log capture enabled"
    else
        echo "  [INFO] sudo dmesg not available — kernel capture will be disabled"
        echo "         (collectors still run fine without it)"
    fi
    echo ""

    # ---- Step 2: Install systemd user service ----
    echo "── Step 2/4: systemd user service ──"
    mkdir -p "$SYSTEMD_DIR"

    # Point the unit at the directory this script runs from. Only % needs
    # escaping (as %%): $, " and \ were refused above. Spaces work because the
    # unit quotes the executable. Done with bash expansion rather than sed so
    # that & and | in the path cannot corrupt the replacement.
    shopt -u patsub_replacement 2>/dev/null || true
    UNIT_DIR="${SCRIPT_DIR//%/%%}"
    UNIT_TEXT="$(cat "$SERVICE_SRC"; echo x)"
    UNIT_TEXT="${UNIT_TEXT%x}"
    SERVICE_TMP="$(mktemp)"
    printf '%s' "${UNIT_TEXT//%h\/.local\/share\/freeze-diag/$UNIT_DIR}" > "$SERVICE_TMP"
    SERVICE_SRC="$SERVICE_TMP"

    if [ -f "$SERVICE_DST" ]; then
        if cmp -s "$SERVICE_SRC" "$SERVICE_DST" 2>/dev/null; then
            echo "  [SKIP] Already installed and up-to-date: $SERVICE_DST"
        else
            echo "  Updating $SERVICE_DST ..."
            cp "$SERVICE_SRC" "$SERVICE_DST"
            echo "  [OK] Updated"
        fi
    else
        echo "  Installing $SERVICE_DST ..."
        cp "$SERVICE_SRC" "$SERVICE_DST"
        echo "  [OK] Installed"
    fi
    rm -f "$SERVICE_TMP"
    echo ""

    # ---- Step 3: Reload and enable ----
    echo "── Step 3/4: enable and start ──"
    if ! systemctl --user daemon-reload; then
        echo "  [FAIL] Cannot reach the systemd user manager (no user session bus?)."
        echo "         Log in through a normal session and re-run --install, or run the"
        echo "         collectors directly: bash $(printf '%q' "$SCRIPT_DIR/diag-start.sh")"
        exit 1
    fi

    if systemctl --user is-enabled freeze-diag.service > /dev/null 2>&1; then
        echo "  [SKIP] Service already enabled"
    elif systemctl --user enable freeze-diag.service; then
        echo "  [OK] Service enabled — auto-starts at login"
    else
        echo "  [FAIL] Could not enable freeze-diag.service"
        exit 1
    fi

    if systemctl --user is-active freeze-diag.service > /dev/null 2>&1; then
        echo "  [SKIP] Service already running"
    elif systemctl --user start freeze-diag.service; then
        echo "  [OK] Service started — collectors are now running"
    else
        echo "  [FAIL] Could not start freeze-diag.service"
        exit 1
    fi
    echo ""

    # ---- Step 4: Verification ----
    echo "── Step 4/4: verify ──"
    sleep "${FD_INSTALL_VERIFY_WAIT:-2}"
    if systemctl --user is-active freeze-diag.service > /dev/null 2>&1; then
        echo "  [OK] freeze-diag.service is ACTIVE"
        echo ""
        echo "  Log files: $FD_LOGS"
        echo "  Live view: tail -f $FD_LOGS/diag_events.log"
        echo "  Analysis:  $SCRIPT_DIR/diag-analyze.sh"
    else
        echo "  [FAIL] Service did not start. Check:"
        echo "         journalctl --user -u freeze-diag.service -n 30"
    fi
    echo ""
    echo "══════════════════════════════════════════════════"
    echo "Install complete. System is now monitoring."
    echo "══════════════════════════════════════════════════"
    echo ""
    exit 0
fi

# ---- Handle --uninstall ----
if [ "${1:-}" = "--uninstall" ]; then
    PURGE_LOGS=false
    [ "${2:-}" = "--purge" ] && PURGE_LOGS=true

    if [ "$(id -u)" -eq 0 ]; then
        echo "[FAIL] Do not run --uninstall with sudo or as root; run it as your normal user."
        exit 1
    fi

    echo ""
    echo "╔══════════════════════════════════════════════════╗"
    echo "║       FREEZE DIAGNOSIS — UNINSTALLER           ║"
    echo "╚══════════════════════════════════════════════════╝"
    echo ""

    SYSTEMD_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user"
    SUDOERS_DST="/etc/sudoers.d/freeze-diag"
    PSTORE_DST="/usr/local/bin/fd-pstore-dump"
    SERVICE_DST="$SYSTEMD_DIR/freeze-diag.service"
    SERVICE_NAME="freeze-diag.service"

    # ---- Step 1: Stop service ----
    echo "── Step 1/4: stop service ──"
    if systemctl --user is-active "$SERVICE_NAME" > /dev/null 2>&1; then
        systemctl --user stop "$SERVICE_NAME" || true
        echo "  [OK] Service stopped"
    else
        echo "  [SKIP] Service not running"
    fi
    # Collectors started by hand (no service) would be orphaned once their
    # pidfiles are deleted below, so stop them properly first.
    if compgen -G "$FD_PID_DIR/freeze-diag-*.pid" > /dev/null; then
        bash "$SCRIPT_DIR/diag-stop.sh" > /dev/null 2>&1 || true
    fi

    # ---- Step 2: Disable and remove service ----
    echo "── Step 2/4: disable and remove systemd unit ──"
    if systemctl --user is-enabled "$SERVICE_NAME" > /dev/null 2>&1; then
        systemctl --user disable "$SERVICE_NAME" 2>/dev/null || true
        echo "  [OK] Service disabled"
    else
        echo "  [SKIP] Service not enabled"
    fi
    systemctl --user daemon-reload 2>/dev/null || true

    if [ -f "$SERVICE_DST" ]; then
        rm -f "$SERVICE_DST"
        echo "  [OK] Removed $SERVICE_DST"
    else
        echo "  [SKIP] Service file not found"
    fi
    echo ""

    # ---- Step 3: Remove sudoers + root helper ----
    # /etc/sudoers.d can be mode 0750 (root-only) on some distributions, so a
    # plain "[ -f ]" as the user cannot tell whether the drop-in exists. Always
    # attempt the removal with the user's own (interactive) sudo instead.
    echo "── Step 3/4: remove sudoers drop-in and root helper ──"
    if sudo -n -v 2>/dev/null || { [ -t 0 ] && sudo -v; }; then
        if sudo rm -f "$SUDOERS_DST" "/etc/sudoers.d/.freeze-diag.new" "$PSTORE_DST"; then
            echo "  [OK] Removed $SUDOERS_DST and the pstore helper $PSTORE_DST"
        else
            echo "  [FAIL] Removal with sudo failed; remove them manually as root:"
            echo "         rm -f $SUDOERS_DST $(printf '%q' "$PSTORE_DST")"
        fi
    else
        echo "  [WARN] sudo required but not available."
        echo "         Run manually as root:"
        echo "         rm -f $SUDOERS_DST $(printf '%q' "$PSTORE_DST")"
    fi
    echo ""

    # ---- Step 4: Optional log purge ----
    echo "── Step 4/4: log files ──"
    if [ "$PURGE_LOGS" = true ]; then
        echo "  Removing logs, sessions, archives, and reports ..."
        # Delete only the tool's own data directories: each must sit strictly
        # inside FD_ROOT and must not be FD_ROOT, $HOME or / themselves.
        for d in "$FD_LOGS" "$FD_ARCHIVE" "$FD_REPORTS"; do
            case "$d" in
                ""|"/"|"$HOME"|"$HOME/"|"$FD_ROOT"|"$FD_ROOT/")
                    echo "  [SKIP] Refusing to delete unsafe path: '$d'"; continue ;;
                "$FD_ROOT"/*) rm -rf -- "$d" ;;
                *) echo "  [SKIP] Not inside $FD_ROOT, left alone: $d" ;;
            esac
        done
        rmdir "$FD_ROOT" 2>/dev/null || true
        echo "  [OK] Logs purged"
    else
        if [ -d "$FD_LOGS" ] && ls "$FD_LOGS"/*.log > /dev/null 2>&1; then
            echo "  [SKIP] Logs preserved at $FD_LOGS"
            echo "         To remove them: $0 --uninstall --purge"
        else
            echo "  [SKIP] No logs to remove"
        fi
    fi

    # Clean runtime files (pidfiles, restart counters, session id, lock files)
    rm -f "$FD_PID_DIR"/freeze-diag-*.pid "$FD_PID_DIR"/freeze-diag-restart-*.count \
          "$FD_PID_DIR"/freeze-diag-session.id "$FD_PID_DIR"/freeze-diag-*.lock 2>/dev/null || true
    echo ""
    echo "══════════════════════════════════════════════════"
    echo "Uninstall complete."
    if [ "$PURGE_LOGS" = false ]; then
        echo ""
        echo "The install directory remains at:"
        echo "  $SCRIPT_DIR"
        echo "Remove it manually when ready:"
        echo "  rm -rf $(printf '%q' "$SCRIPT_DIR")"
    fi
    echo "══════════════════════════════════════════════════"
    echo ""
    exit 0
fi

if [ "${1:-}" = "--help" ] || [ "${1:-}" = "-h" ]; then
    echo "Usage: diag-start.sh [--install | --uninstall | --help | (no args)]"
    echo ""
    echo "  (no args)     Launch all collectors (called by systemd)"
    echo "  --install     One-time setup: sudoers, systemd enable, start"
    echo "  --uninstall   Stop service, remove sudoers + systemd unit"
    echo "  --uninstall --purge  Also delete all logs and reports"
    echo "  --help        Show this message"
    echo ""
    echo "After install, manages itself via systemd:"
    echo "  systemctl --user status freeze-diag"
    echo "  systemctl --user stop   freeze-diag"
    echo "  systemctl --user start  freeze-diag"
    echo ""
    echo "Manual analysis after a freeze:"
    echo "  $SCRIPT_DIR/diag-analyze.sh            (interactive)"
    echo "  $SCRIPT_DIR/diag-analyze.sh --current --quick"
    exit 0
fi

# ---- Runtime directory: private to this user, never someone else's ----
# (A shared sticky directory such as /tmp is accepted as-is.)
source "$FD_LIB/lib_common.sh"
# The lib's ensure_runtime_dir (0700, refuses symlinks/foreign owners) is used
# when present; the inline fallback keeps this script working with an older lib.
if declare -F ensure_runtime_dir > /dev/null; then
    ensure_runtime_dir "$FD_PID_DIR" || {
        echo "diag-start: cannot use FD_PID_DIR $FD_PID_DIR (owned by another user?); refusing to start" >&2
        exit 1
    }
elif [ ! -d "$FD_PID_DIR" ]; then
    mkdir -p -m 0700 "$FD_PID_DIR"
elif [ ! -O "$FD_PID_DIR" ] && [ ! -k "$FD_PID_DIR" ]; then
    echo "diag-start: FD_PID_DIR $FD_PID_DIR is owned by another user; refusing to start" >&2
    exit 1
fi

# ---- Unique session identifier (preserved across SIGKILL detection) ----
SESSION_ID=$(generate_session_id)
export SESSION_ID
CURRENT_BOOT=$(current_boot_id)

mkdir -p "$FD_LOGS/sessions" "$FD_ARCHIVE" "$FD_REPORTS"

# ---- Prevent duplicate instances (flock, survives orphans) ----
MAIN_LOCKFILE="$FD_PID_DIR/freeze-diag-main.lock"
flock_instance_guard "$MAIN_LOCKFILE"
MAIN_PIDFILE="$FD_PID_DIR/freeze-diag-main.pid"
write_pidfile "$MAIN_PIDFILE"
# Persist SESSION_ID so diag-stop.sh can read it
echo "$SESSION_ID" > "$FD_PID_DIR/freeze-diag-session.id" 2>/dev/null || true

# ---- Process helpers ----
# True when the pid exists and is not a zombie (kill -0 succeeds on zombies).
proc_alive() {
    local pid="${1:-}" st
    [ -n "$pid" ] && [ -r "/proc/$pid/stat" ] || return 1
    { st=$(<"/proc/$pid/stat"); } 2>/dev/null || return 1
    st="${st##*) }"
    [ "${st:0:1}" != "Z" ]
}

# Send a signal to a collector and everything it started (sudo dmesg -w,
# journalctl -f, sleeps). Collectors are launched with setsid, so their pid is
# also their process group id. Falls back to the direct children otherwise.
signal_collector_tree() {
    local sig="$1" pid="$2" st pgrp
    [ -n "$pid" ] || return 0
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

declare -A CPID=()          # collector name -> pid launched by this supervisor
declare -A CSCRIPT=()       # collector name -> script path
declare -A RESTARTS=()      # collector name -> restarts so far (this session)
declare -A GAVE_UP=()       # collector name -> 1 once the restart limit is hit
MAX_RESTARTS="${FD_MAX_RESTARTS:-5}"

json_field() {
    grep -o "\"$2\": *\"[^\"]*\"" "$1" 2>/dev/null | head -1 | cut -d'"' -f4 || true
}

# Atomically (tmp + rename) mark our own session marker as stopped. A marker
# that is not "running" (e.g. already "crashed") is left alone.
mark_own_session_stopped() {
    local sf started bid
    sf=$(find_session_file "$SESSION_ID" 2>/dev/null) || return 0
    [ -f "$sf" ] || return 0
    [ "$(json_field "$sf" status)" = "running" ] || return 0
    started=$(json_field "$sf" started_at)
    bid=$(json_field "$sf" boot_id)
    cat > "$sf.tmp.$$" <<SESSIONEOF
{
  "boot_id": "${bid:-$CURRENT_BOOT}",
  "session_id": "$SESSION_ID",
  "started_at": "${started:-unknown}",
  "status": "stopped",
  "stopped_at": "$(date --iso-8601=seconds)"
}
SESSIONEOF
    mv -f "$sf.tmp.$$" "$sf"
}

# True when pid is a live process that still runs a freeze-diag collector
# (a reaped or recycled pid never matches).
is_live_collector() {
    local pid="${1:-}" cmd
    proc_alive "$pid" || return 1
    cmd=$(tr '\0' ' ' < "/proc/$pid/cmdline" 2>/dev/null) || return 1
    [[ "$cmd" == *collector_* ]]
}

stop_all_collectors() {
    local name pid i alive
    local -a live=()
    # Only collectors still running as such: never a pid that was reaped or
    # given up on (it may have been recycled by an unrelated process).
    for name in "${!CPID[@]}"; do
        [ -z "${GAVE_UP[$name]:-}" ] || continue
        is_live_collector "${CPID[$name]}" && live+=("$name")
    done
    for name in "${live[@]}"; do signal_collector_tree TERM "${CPID[$name]}"; done
    for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15; do
        alive=0
        for name in "${live[@]}"; do
            proc_alive "${CPID[$name]}" && alive=1
        done
        [ "$alive" -eq 0 ] && break
        sleep 0.2
    done
    for name in "${live[@]}"; do
        pid="${CPID[$name]}"
        is_live_collector "$pid" && signal_collector_tree KILL "$pid"
        wait "$pid" 2>/dev/null || true
        # Remove the pidfile only if it is still ours
        [ "$(cat "$FD_PID_DIR/freeze-diag-$name.pid" 2>/dev/null || true)" = "$pid" ] \
            && rm -f "$FD_PID_DIR/freeze-diag-$name.pid"
    done
    return 0
}

SHUTTING_DOWN=0
SUPERVISOR_PID=$$
trap_cleanup() {
    local rc=$?
    # Subshells ($(...), <(...), ( ... ) &) inherit this EXIT trap: only the supervisor itself cleans up.
    [ "$BASHPID" = "$SUPERVISOR_PID" ] || return 0
    [ "$SHUTTING_DOWN" -eq 0 ] || return 0
    SHUTTING_DOWN=1
    trap - EXIT TERM INT
    [ -z "${sleeper:-}" ] || kill "$sleeper" 2>/dev/null || true
    echo "[$(date --iso-8601=seconds)] diag-start: shutting down (exit=$rc)" >> "$FD_LOGS/diag_events.log"
    stop_all_collectors
    # Mark this session as stopped so crash detection doesn't false-fire
    mark_own_session_stopped || true
    rm -f "$MAIN_PIDFILE"
    exit "$rc"
}
trap trap_cleanup EXIT
trap 'exit 143' TERM
trap 'exit 130' INT

# ---- Session housekeeping ----
echo "[$(ts_iso)] diag-start: boot=$CURRENT_BOOT session=$SESSION_ID pid=$$" >> "$FD_LOGS/diag_events.log"

# Write unique session marker (never overwrites previous crash data)
write_session_marker "running" "$SESSION_ID"

# ---- Boot context snapshot (once per session) ----
# Captures the platform state every post-crash RCA needs but no periodic
# collector records: kernel, cmdline, BIOS/microcode, boost, panic posture.
write_context_snapshot() {
    local ctx="$FD_LOGS/context_${SESSION_ID}.log"
    {
        echo "=== CONTEXT $(ts_iso) session=$SESSION_ID boot=$CURRENT_BOOT ==="
        echo "--- KERNEL ---"
        uname -a
        echo "cmdline: $(cat /proc/cmdline 2>/dev/null)"
        echo "tainted: $(cat /proc/sys/kernel/tainted 2>/dev/null)"
        echo "--- PLATFORM ---"
        for k in product_name board_name bios_version bios_date; do
            echo "$k: $(cat "/sys/class/dmi/id/$k" 2>/dev/null)"
        done
        echo "model: $(grep -m1 '^model name' /proc/cpuinfo 2>/dev/null | cut -d: -f2-)"
        echo "microcode: $(grep -m1 '^microcode' /proc/cpuinfo 2>/dev/null | cut -d: -f2-)"
        echo "memtotal: $(grep -m1 MemTotal /proc/meminfo 2>/dev/null)"
        echo "--- CPU FREQ POSTURE ---"
        echo "boost: $(cat /sys/devices/system/cpu/cpufreq/boost 2>/dev/null)"
        echo "amd_pstate: $(cat /sys/devices/system/cpu/amd_pstate/status 2>/dev/null)"
        echo "governor: $(cat /sys/devices/system/cpu/cpufreq/policy0/scaling_governor 2>/dev/null)"
        echo "max_khz: $(cat /sys/devices/system/cpu/cpufreq/policy0/scaling_max_freq 2>/dev/null)"
        echo "idle_driver: $(cat /sys/devices/system/cpu/cpuidle/current_driver 2>/dev/null) / $(cat /sys/devices/system/cpu/cpuidle/current_governor 2>/dev/null) states=$(cat /sys/devices/system/cpu/cpu0/cpuidle/state*/name 2>/dev/null | tr '\n' ',')"
        echo "power_supplies: $(cat /sys/class/power_supply/*/type 2>/dev/null | sort | uniq -c | tr -s ' \n' ' ')"
        echo "--- PANIC POSTURE (sysctl) ---"
        sysctl kernel.panic kernel.panic_on_oops kernel.panic_on_warn \
               kernel.softlockup_panic kernel.hardlockup_panic kernel.hung_task_panic \
               kernel.hung_task_timeout_secs kernel.watchdog_thresh 2>/dev/null
        echo "panic_arm_until: $(cat "${FD_PANIC_STATE:-/var/lib/freeze-diag/panic-arm.until}" 2>/dev/null)"
        pat=$(${FD_SYSTEMCTL:-systemctl} is-active freeze-diag-panic-arm.service 2>/dev/null || true)
        echo "panic_arm_timer: ${pat:-unknown}"
        echo "--- AMDGPU MODULE PARAMS ---"
        for p in gpu_recovery lockup_timeout; do
            echo "$p: $(cat "/sys/module/amdgpu/parameters/$p" 2>/dev/null)"
        done
        echo "--- MODULES ---"
        lsmod 2>/dev/null | head -40
        echo "=== END CONTEXT ==="
    } > "$ctx" 2>/dev/null || true
    sync_file "$ctx"
}
write_context_snapshot

# Panic-on-event settings can reboot the machine on survivable events: say so
# in the event log (journal) and the desktop at every start while they are armed.
warn_panic_armed() {
    local k v armed="" u msg
    for k in softlockup_panic hung_task_panic panic_on_oops; do
        [ -r "${FD_PROC_SYS:-/proc/sys}/kernel/$k" ] || continue
        v=$(cat "${FD_PROC_SYS:-/proc/sys}/kernel/$k" 2>/dev/null || true)
        [ "$v" = 1 ] && armed+="${armed:+ }kernel.$k"
    done
    [ -n "$armed" ] || return 0
    u=$(cat "${FD_PANIC_STATE:-/var/lib/freeze-diag/panic-arm.until}" 2>/dev/null || true)
    if [[ "$u" =~ ^[0-9]+$ ]] && [ "$u" -gt "$(date +%s)" ] \
        && ${FD_SYSTEMCTL:-systemctl} is-active --quiet freeze-diag-panic-arm.service >/dev/null 2>&1; then
        msg="armed until $(date -d "@$u" '+%Y-%m-%d %H:%M'), then restored automatically"
    else
        msg="armed with NO working expiry (timer not running): it stays until you change it"
    fi
    msg="panic-on-event ($armed) $msg. A survivable lockup/oops will reboot the machine. Safe values: bash $FD_ROOT/diag-harden.sh --relax-panic"
    echo "[$(ts_iso)] diag-start: WARNING: $msg" >> "$FD_LOGS/diag_events.log"
    command -v notify-send >/dev/null 2>&1 && notify-send -u normal "freeze-diag: panic-on-event is armed" "$msg" >/dev/null 2>&1 || true
    return 0
}
warn_panic_armed

# ---- Crash detection ----
# A "running" marker belongs to a crashed session unless its supervisor is
# provably still alive: same boot AND the pid is a live diag-start process.
# A pid that merely exists (recycled by an unrelated process, or reused after a
# reboot) does not count.
detect_crashed_sessions() {
    local f sid status pid bid cmd
    for f in "$FD_LOGS/sessions/"*.session; do
        [ -f "$f" ] || continue
        [ -L "$f" ] && continue
        sid=$(basename "$f" .session)
        [ "$sid" = "$SESSION_ID" ] && continue
        status=$(json_field "$f" status)
        [ "$status" = "running" ] || continue
        bid=$(json_field "$f" boot_id)
        pid=$(grep -o '"pid": *[0-9]*' "$f" 2>/dev/null | head -1 | cut -d: -f2 | tr -d ' ' || true)
        if [ -n "$bid" ] && [ "$bid" = "$CURRENT_BOOT" ] && [ -n "$pid" ] && proc_alive "$pid"; then
            cmd=$(tr '\0' ' ' < "/proc/$pid/cmdline" 2>/dev/null || true)
            [[ "$cmd" == *diag-start* ]] && continue
        fi
        echo "$sid"
    done
}

# ---- Launch collectors ----
COLLECTORS=(
    "heartbeat:$FD_LIB/collector_heartbeat.sh"
    "fast:$FD_LIB/collector_fast.sh"
    "gpu:$FD_LIB/collector_gpu.sh"
    "cpu:$FD_LIB/collector_cpu.sh"
    "watchdog:$FD_LIB/collector_watchdog.sh"
    "detailed:$FD_LIB/collector_detailed.sh"
    "dmesg:$FD_LIB/collector_dmesg.sh"
)

# Each collector runs in its own session/process group (setsid) with the main
# lock fd closed, so the whole group (including sudo dmesg -w / journalctl -f)
# can be signalled together and nothing outlives the supervisor holding locks.
launch_collector() {
    local name="$1" script="$2"
    if command -v setsid > /dev/null 2>&1; then
        setsid bash "$script" 200>&- &
    else
        bash "$script" 200>&- &
    fi
    CPID[$name]=$!
}

# A previous supervisor that died by SIGKILL leaves its setsid collectors
# running, still holding their locks. The main lock is ours, so a collector
# named by a pidfile in OUR runtime dir is such an orphan: stop its process
# group before launching, or the new collectors would exit on the lock and be
# mistaken for crashes. Validated by command line (the collector's own script)
# and ownership; pidfiles are never deleted here.
reap_orphan_collectors() {
    local entry name pf pid cmd i found=0
    local -a pids=()
    local -a pfiles=()
    for entry in "${COLLECTORS[@]}"; do pfiles+=("$FD_PID_DIR/freeze-diag-${entry%%:*}.pid"); done
    # Pidfiles of older releases (/tmp, the old XDG location): same checks, own files only
    mapfile -t -O "${#pfiles[@]}" pfiles < <(fd_legacy_pidfiles)
    for pf in "${pfiles[@]}"; do
        name="${pf##*/freeze-diag-}"; name="${name%.pid}"
        [ -f "$pf" ] || continue
        pid=$(cat "$pf" 2>/dev/null || true)
        [[ "$pid" =~ ^[0-9]+$ ]] && [ "$pid" != "$$" ] || continue
        proc_alive "$pid" && [ -O "/proc/$pid" ] || continue
        cmd=$(tr '\0' ' ' < "/proc/$pid/cmdline" 2>/dev/null) || continue
        [[ "$cmd" == *"collector_${name}.sh"* ]] || continue
        [[ " ${pids[*]:-} " == *" $pid "* ]] || pids+=("$pid")
    done
    for pid in "${pids[@]}"; do
        echo "[$(ts_iso)] diag-start: stopping orphan collector pid=$pid from a previous supervisor" >> "$FD_LOGS/diag_events.log"
        signal_collector_tree TERM "$pid"; found=1
    done
    [ "$found" -eq 1 ] || return 0
    for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15; do
        found=0
        for pid in "${pids[@]}"; do proc_alive "$pid" && found=1; done
        [ "$found" -eq 0 ] && break
        sleep 0.2
    done
    for pid in "${pids[@]}"; do
        if proc_alive "$pid"; then signal_collector_tree KILL "$pid"; fi
    done
    return 0
}

# ---- Crash path ----
# Order matters: after a freeze the collectors must be recording again within
# a second or two, yet the crash bundle must still hold the crashed session's
# complete pre-crash data.
#   1. mark each crashed session (detected_at is written before anything else)
#   2. stop orphan collectors (they would keep appending to the old segments)
#   3. copy the old segments/context/marker/events log into the bundle
#      (diag-report --segments-only: fast, no sudo)
#   4. launch the collectors (below)
#   5. one background job per start adds the journal + pstore (slow, sudo) to
#      the same bundle, then runs the analysis and notification
mapfile -t CRASHED_SESSIONS < <(detect_crashed_sessions | sort)
for cs in "${CRASHED_SESSIONS[@]}"; do
    echo "[$(ts_iso)] diag-start: CRASHED session detected: $cs" >> "$FD_LOGS/diag_events.log"
    # Mark crashed right away so a quick restart cannot report the same crash twice.
    mark_session_crashed "$cs" || true
done
reap_orphan_collectors
for cs in "${CRASHED_SESSIONS[@]}"; do
    bash "$SCRIPT_DIR/diag-report.sh" --session "$cs" --segments-only \
        >> "$FD_LOGS/diag_events.log" 2>&1 200>&- || true
done

# True when another process still holds the collector's instance lock.
collector_lock_held() {
    ! ( flock -n 9 ) 9>"$FD_PID_DIR/freeze-diag-$1.lock" 2>/dev/null
}

for entry in "${COLLECTORS[@]}"; do
    name="${entry%%:*}"
    script="${entry##*:}"
    if [ -x "$script" ] || [ -f "$script" ]; then
        CSCRIPT[$name]="$script"
        if collector_lock_held "$name"; then
            GAVE_UP[$name]=1
            echo "[$(ts_iso)] diag-start: $name: another instance holds its lock, not launching" >> "$FD_LOGS/diag_events.log"
            continue
        fi
        launch_collector "$name" "$script"
        echo "[$(ts_iso)] diag-start: launched $name (pid=${CPID[$name]})" >> "$FD_LOGS/diag_events.log"
    else
        echo "[$(ts_iso)] diag-start: SKIP $name - script not found: $script" >> "$FD_LOGS/diag_events.log"
    fi
done

echo "[$(ts_iso)] diag-start: all collectors launched (${#CPID[@]} total)" >> "$FD_LOGS/diag_events.log"

# Journal + pstore for the bundle, analysis and notification: slow and
# privileged, so they run in the background (not waited for, nothing blocks
# the collectors). Per session, strictly in order: --bundle-only extends the
# bundle made above (never re-selecting segments), then --skip-bundle.
if [ "${#CRASHED_SESSIONS[@]}" -gt 0 ]; then
    (
        trap - EXIT TERM INT     # the subshell must not run the supervisor's cleanup
        for cs in "${CRASHED_SESSIONS[@]}"; do
            if command -v timeout > /dev/null 2>&1; then
                timeout "${FD_BUNDLE_TIMEOUT:-45}" bash "$SCRIPT_DIR/diag-report.sh" --session "$cs" --bundle-only \
                    >> "$FD_LOGS/diag_events.log" 2>&1 || true
            else
                bash "$SCRIPT_DIR/diag-report.sh" --session "$cs" --bundle-only \
                    >> "$FD_LOGS/diag_events.log" 2>&1 || true
            fi
            bash "$SCRIPT_DIR/diag-report.sh" --session "$cs" --skip-bundle \
                >> "$FD_LOGS/diag_events.log" 2>&1 || true
        done
    ) 200>&- > /dev/null 2>&1 &
fi

# ---- Monitor children, restart if they die ----
# Children are tracked by the pids this supervisor launched (their own
# pidfiles are removed by their EXIT traps, so they say nothing about death).
SUPERVISE_INTERVAL="${FD_SUPERVISE_INTERVAL:-10}"
while true; do
    # Wake on the interval, or as soon as any child exits; a trapped TERM/INT
    # interrupts "wait" immediately instead of waiting out a foreground sleep.
    sleep "$SUPERVISE_INTERVAL" 200>&- &
    sleeper=$!
    { wait -n; } 2>/dev/null || true
    kill "$sleeper" 2>/dev/null || true
    { wait "$sleeper"; } 2>/dev/null || true
    sleeper=""

    # Check if we should still be running
    if [ ! -f "$MAIN_PIDFILE" ]; then
        echo "[$(ts_iso)] diag-start: PID file removed, exiting" >> "$FD_LOGS/diag_events.log"
        break
    fi

    for name in "${!CPID[@]}"; do
        [ -z "${GAVE_UP[$name]:-}" ] || continue
        cpid="${CPID[$name]}"
        proc_alive "$cpid" && continue

        { wait "$cpid"; } 2>/dev/null || true    # reap the zombie
        signal_collector_tree KILL "$cpid"       # leftover sudo/dmesg/journalctl holding locks
        RC=$(( ${RESTARTS[$name]:-0} + 1 ))
        RESTARTS[$name]=$RC
        echo "[$(ts_iso)] diag-start: $name died (pid=$cpid), restart #$RC" >> "$FD_LOGS/diag_events.log"
        if [ "$RC" -le "$MAX_RESTARTS" ]; then
            # Remove the pidfile only if it still names the dead collector
            [ "$(cat "$FD_PID_DIR/freeze-diag-$name.pid" 2>/dev/null || true)" = "$cpid" ] \
                && rm -f "$FD_PID_DIR/freeze-diag-$name.pid"
            sleep "${FD_RESTART_DELAY:-1}" 200>&-
            if collector_lock_held "$name"; then
                GAVE_UP[$name]=1
                unset 'CPID[$name]'
                echo "[$(ts_iso)] diag-start: $name: another instance holds its lock, not restarting" >> "$FD_LOGS/diag_events.log"
                continue
            fi
            launch_collector "$name" "${CSCRIPT[$name]}"
            echo "[$(ts_iso)] diag-start: restarted $name (pid=${CPID[$name]})" >> "$FD_LOGS/diag_events.log"
        else
            GAVE_UP[$name]=1
            unset 'CPID[$name]'      # reaped: its pid must never be signalled again
            echo "[$(ts_iso)] diag-start: $name exceeded restart limit ($RC), giving up" >> "$FD_LOGS/diag_events.log"
        fi
    done
done
