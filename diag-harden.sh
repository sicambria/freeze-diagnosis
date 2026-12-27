#!/bin/bash
# diag-harden.sh — kernel parameter hardening for freeze-prone systems
# Applies amdgpu, NVMe, and kernel panic settings that prevent hanging
# during GPU lockups on AMD Phoenix (Radeon 780M) laptops.
#
# Usage:
#   diag-harden.sh --status                          Show current kernel params
#   diag-harden.sh --enable-amdgpu-recovery          Fix GPU lockup timeout + recovery
#   diag-harden.sh --disable-nvme-power-save          Fix NVMe latency on power transitions
#   diag-harden.sh --panic-on-lockup [--panic-days=N] [--confirm-panic]
#                                                     Kernel panics instead of hanging; the lockup/hung-task/oops
#                                                     panics are TIME-LIMITED (default 7, max 30 days) and need your confirmation
#   diag-harden.sh --disable-deep-cstates              Fix Ryzen deep C-state/SMM lockups
#   diag-harden.sh --fix-all                          Apply all four above
#   diag-harden.sh --dry-run                          Show what --fix-all would do, no changes
#
# Targeted experiments (NOT part of --fix-all; apply one at a time):
#   diag-harden.sh --disable-cpu-boost                 Turbo boost off now + persist (HW marginality mitigation)
#   diag-harden.sh --enable-cpu-boost                  Restore the previous turbo boost state, remove persistence
#   diag-harden.sh --enable-iommu-strict               GRUB iommu.strict=1 (rogue-DMA corruption becomes visible IO_PAGE_FAULTs)
#   diag-harden.sh --relax-panic                       Revert panic-on-lockup posture (after system proven stable)
#
#   diag-harden.sh --help                             Show this message
#
# Testing hooks (all default to the real system paths): FD_GRUB_FILE,
# FD_SYSCTL_FILE, FD_SYSCTL_FILE_LEGACY, FD_SYSCTL_CONF, FD_PROC_SYS,
# FD_PROC_CMDLINE, FD_GRUB_DROPIN_DIR, FD_BOOST_PATH, FD_BOOST_UNIT, FD_BOOST_STATE, FD_SYSTEMCTL,
# FD_PANIC_UNIT, FD_PANIC_STATE, FD_PANIC_SCRIPT, FD_PANIC_ARM_DAYS,
# FD_SUDO (command prefix used for privileged operations; empty = run directly).

# Strict mode only when executed; sourcing (tests) must not alter the caller.
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    set -euo pipefail
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/diag.conf"

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
CYAN='\033[0;36m'
BOLD='\033[1m'
NC='\033[0m' # No Color

header() {
    echo ""
    echo -e "${CYAN}╔══════════════════════════════════════════════════╗${NC}"
    echo -e "${CYAN}║${NC}  ${BOLD}$*${NC}"
    echo -e "${CYAN}╚══════════════════════════════════════════════════╝${NC}"
    echo ""
}

ok()   { echo -e "  ${GREEN}[OK]${NC} $*"; }
info() { echo -e "  ${YELLOW}[INFO]${NC} $*"; }
warn() { echo -e "  ${RED}[WARN]${NC} $*"; }
cmd()  { echo -e "  ${BOLD}\$${NC} $*"; }

# ---- Paths (overridable for tests) ----
GRUB_FILE="${FD_GRUB_FILE:-/etc/default/grub}"
# grub-mkconfig sources /etc/default/grub.d/*.cfg after the main file. When the
# main file is overridden for tests, its sibling "<file>.d" is used by default.
if [ -n "${FD_GRUB_DROPIN_DIR:-}" ]; then GRUB_DROPIN_DIR="$FD_GRUB_DROPIN_DIR"
elif [ -n "${FD_GRUB_FILE:-}" ]; then GRUB_DROPIN_DIR="${FD_GRUB_FILE}.d"
else GRUB_DROPIN_DIR="/etc/default/grub.d"; fi
SYSCTL_FILE="${FD_SYSCTL_FILE:-/etc/sysctl.d/99-zz-freeze-diag.conf}"
# Older releases wrote 99-freeze.conf, which sorts before Debian's
# 99-sysctl.conf and was overridden by it; its entries are migrated.
SYSCTL_FILE_LEGACY="${FD_SYSCTL_FILE_LEGACY:-/etc/sysctl.d/99-freeze.conf}"
SYSCTL_CONF="${FD_SYSCTL_CONF:-/etc/sysctl.conf}"
PROC_SYS="${FD_PROC_SYS:-/proc/sys}"
PROC_CMDLINE="${FD_PROC_CMDLINE:-/proc/cmdline}"
BOOST_PATH="${FD_BOOST_PATH:-/sys/devices/system/cpu/cpufreq/boost}"
BOOST_UNIT="${FD_BOOST_UNIT:-/etc/systemd/system/disable-cpu-boost.service}"
BOOST_STATE="${FD_BOOST_STATE:-/var/lib/freeze-diag/cpu-boost.prior}"
SYSTEMCTL="${FD_SYSTEMCTL:-systemctl}"
# Panic-on-event settings that can reboot the machine on survivable events are
# armed only for a limited time, enforced by a root-owned unit + script.
PANIC_UNIT="${FD_PANIC_UNIT:-/etc/systemd/system/freeze-diag-panic-arm.service}"
PANIC_STATE="${FD_PANIC_STATE:-/var/lib/freeze-diag/panic-arm.until}"
PANIC_SCRIPT="${FD_PANIC_SCRIPT:-/var/lib/freeze-diag/panic-arm.sh}"
PANIC_MAX_DAYS=30
# kdump-tools sets kernel.panic_on_oops=1 every time it loads its crash kernel,
# after sysctl.d is applied; a unit drop-in puts it back to 0.
KDUMP_CONFIG="${FD_KDUMP_CONFIG:-/usr/sbin/kdump-config}"
KDUMP_DROPIN="${FD_KDUMP_DROPIN:-/etc/systemd/system/kdump-tools.service.d/no-oops-panic.conf}"
# Normalise a day count to 1..PANIC_MAX_DAYS (leading zeros are decimal);
# prints it, or fails when it is not such a number.
panic_days_norm() {
    local d="$1"
    [[ "$d" =~ ^[0-9]{1,4}$ ]] || return 1
    d=$((10#$d))
    [ "$d" -ge 1 ] && [ "$d" -le "$PANIC_MAX_DAYS" ] || return 1
    echo "$d"
}
PANIC_ARM_DAYS=$(panic_days_norm "${FD_PANIC_ARM_DAYS:-7}") || PANIC_ARM_DAYS=7
PANIC_CONFIRMED=false
PANIC_TIMED_KEYS=(kernel.softlockup_panic kernel.hung_task_panic kernel.panic_on_oops)

GRUB_UPDATED=false
GRUB_MANUAL=()          # params that could not be written (no /etc/default/grub)
SYSCTL_ENTRIES=()       # "key=value" entries to persist
GRUB_BACKUP_DONE=false
GRUB_LINES=()
GRUB_DROPIN_LINES=()    # lines of the drop-in files, in grub-mkconfig order
GRUB_DROPIN_FILES=()
GRUB_DROPIN_WARNED=false

# ---- Privilege helpers ----
# FD_SUDO set (even empty) wins; root runs directly; everyone else uses sudo.
run_root() {
    local prefix
    if [ -n "${FD_SUDO+x}" ]; then
        prefix="$FD_SUDO"
    elif [ "$(id -u)" -eq 0 ]; then
        prefix=""
    else
        prefix="sudo"
    fi
    if [ -n "$prefix" ]; then
        $prefix "$@"
    else
        "$@"
    fi
}

check_sudo() {
    # Test/root runs bypass the probe
    if [ -n "${FD_SUDO+x}" ] || [ "$(id -u)" -eq 0 ]; then
        return 0
    fi
    if sudo -n true 2>/dev/null; then
        return 0
    fi
    # Not passwordless: ask once interactively instead of refusing
    if [ -t 0 ] && sudo -v; then
        return 0
    fi
    warn "This command needs sudo (passwordless, or run it from a terminal)."
    info "Try: sudo $0 ${1:-}"
    exit 1
}

# Write <src> to <dest> as root, atomically (stage next to dest, then rename).
install_root_file() {
    local src="$1" dest="$2" mode="${3:-0644}"
    local stage="${dest}.freeze-diag.new.$$"
    run_root install -m "$mode" "$src" "$stage" || return 1
    if ! run_root mv -f "$stage" "$dest"; then
        run_root rm -f "$stage" 2>/dev/null || true
        return 1
    fi
}

make_tmp() {
    mktemp "${TMPDIR:-/tmp}/fd-harden.XXXXXX"
}

# ---- GRUB: parsing ----
# /etc/default/grub is shell syntax. Values are parsed (never interpolated
# into sed) so quotes, '/', '&', comments and self-references survive.

# Parse the text after "VAR=". Sets G_QUOTE (", ' or empty), G_CONTENT, G_REST.
# Returns 1 for an unterminated quote.
grub_parse_value() {
    local v="$1" body i ch esc=0
    G_QUOTE=""; G_CONTENT=""; G_REST=""
    case "$v" in
        \"*)
            body="${v:1}"
            for ((i = 0; i < ${#body}; i++)); do
                ch="${body:i:1}"
                if [ "$esc" = 1 ]; then esc=0
                elif [ "$ch" = '\' ]; then esc=1
                elif [ "$ch" = '"' ]; then
                    G_QUOTE='"'; G_CONTENT="${body:0:i}"; G_REST="${body:i+1}"
                    return 0
                fi
            done
            return 1 ;;
        \'*)
            body="${v:1}"
            if [[ "$body" == *\'* ]]; then
                G_QUOTE="'"; G_CONTENT="${body%%\'*}"; G_REST="${body#*\'}"
                return 0
            fi
            return 1 ;;
        *)
            # unquoted: ends at whitespace or a comment
            G_CONTENT="${v%%[[:space:]#]*}"
            G_REST="${v#"$G_CONTENT"}"
            return 0 ;;
    esac
}

# Load the GRUB file into GRUB_LINES. Returns 1 when absent/unreadable.
grub_load() {
    GRUB_LINES=()
    GRUB_DROPIN_LINES=()
    GRUB_DROPIN_FILES=()
    [ -f "$GRUB_FILE" ] || return 1
    local df
    for df in "$GRUB_DROPIN_DIR"/*.cfg; do
        [ -f "$df" ] || continue
        GRUB_DROPIN_FILES+=("$df")
        if [ -r "$df" ]; then
            mapfile -t -O "${#GRUB_DROPIN_LINES[@]}" GRUB_DROPIN_LINES < "$df"
        else
            mapfile -t -O "${#GRUB_DROPIN_LINES[@]}" GRUB_DROPIN_LINES < <(run_root cat "$df")
        fi
    done
    if [ -r "$GRUB_FILE" ]; then
        mapfile -t GRUB_LINES < "$GRUB_FILE"
    else
        mapfile -t GRUB_LINES < <(run_root cat "$GRUB_FILE")
    fi
    return 0
}

grub_var_name() {
    case "$1" in
        DEFAULT) echo "GRUB_CMDLINE_LINUX_DEFAULT" ;;
        LINUX)   echo "GRUB_CMDLINE_LINUX" ;;
        *)       echo "GRUB_CMDLINE_LINUX_${1}" ;;
    esac
}

# Index of the last live (uncommented) assignment of <var>, or empty.
grub_last_assign() {
    local var="$1" i re last=""
    re="^[[:space:]]*(export[[:space:]]+)?${var}=(.*)\$"
    for i in "${!GRUB_LINES[@]}"; do
        [[ "${GRUB_LINES[i]}" =~ $re ]] && last="$i"
    done
    echo "$last"
}

# Effective value of <var>: assignments applied in order, "$VAR"/"${VAR}"
# self-references resolved against the previous value.
grub_effective() {
    local var="$1" acc="" i re c
    re="^[[:space:]]*(export[[:space:]]+)?${var}=(.*)\$"
    local -a all=("${GRUB_LINES[@]}" "${GRUB_DROPIN_LINES[@]}")
    for i in "${!all[@]}"; do
        [[ "${all[i]}" =~ $re ]] || continue
        grub_parse_value "${BASH_REMATCH[2]}" || continue
        c="$G_CONTENT"
        c="${c//\$\{$var\}/$acc}"
        c="${c//\$$var/$acc}"
        acc="$c"
    done
    printf '%s' "$acc"
}

# Warn (once per run) about drop-ins that assign a cmdline variable without
# appending to its previous value: they silently discard everything set in the
# main file, including the parameters this tool writes. Drop-ins are never edited.
grub_dropin_warnings() {
    [ "$GRUB_DROPIN_WARNED" = true ] && return 0
    GRUB_DROPIN_WARNED=true
    local df line var re
    for df in "${GRUB_DROPIN_FILES[@]}"; do
        while IFS= read -r line; do
            for var in GRUB_CMDLINE_LINUX_DEFAULT GRUB_CMDLINE_LINUX; do
                re="^[[:space:]]*(export[[:space:]]+)?${var}=(.*)\$"
                [[ "$line" =~ $re ]] || continue
                if [[ "${BASH_REMATCH[2]}" != *"\$${var}"* && "${BASH_REMATCH[2]}" != *"\${${var}}"* ]]; then
                    warn "$df assigns ${var} without \$${var}: it overrides $GRUB_FILE, so parameters written there have no effect. Edit that drop-in (it is not modified by this tool)."
                fi
            done
        done < "$df" 2>/dev/null || true
    done
    return 0
}

# Compat: effective cmdline of DEFAULT / LINUX straight from the file.
read_grub_cmdline() {
    grub_load || return 0
    grub_effective "$(grub_var_name "${1:-DEFAULT}")"
}

# Last occurrence of <key> across GRUB_CMDLINE_LINUX then _DEFAULT (the
# kernel honours the last one; DEFAULT is emitted after LINUX). Prints
# "<value>|<VAR>" and returns 0, or returns 1. A bare flag has value "".
grub_effective_value() {
    local key="$1" which var t found=1 out="" w
    local -a toks
    for which in LINUX DEFAULT; do
        var=$(grub_var_name "$which")
        read -ra toks <<< "$(grub_effective "$var")"
        for t in "${toks[@]}"; do
            if [ "$t" = "$key" ]; then out="|$var"; found=0
            elif [[ "$t" == "$key="* ]]; then out="${t#*=}|$var"; found=0
            fi
        done
    done
    [ "$found" -eq 0 ] && printf '%s' "$out"
    return "$found"
}

# True when <param> (key=value or bare key) is what the kernel will see.
grub_param_effective() {
    local param="$1" key="${1%%=*}" want="" cur
    [[ "$param" == *=* ]] && want="${param#*=}"
    cur=$(grub_effective_value "$key") || return 1
    [ "${cur%%|*}" = "$want" ]
}

has_grub_param() {
    # has_grub_param <DEFAULT|LINUX> <token>: exact token in one variable
    local line w
    line=$(read_grub_cmdline "$1")
    for w in $line; do
        [ "$w" = "$2" ] && return 0
    done
    return 1
}

has_grub_key_with_value() {
    local line w
    line=$(read_grub_cmdline "$1")
    for w in $line; do
        case "$w" in "$2="*) return 0 ;; esac
    done
    return 1
}

grub_key_value() {
    local line w
    line=$(read_grub_cmdline "$1")
    for w in $line; do
        case "$w" in "$2="*) echo "${w#*=}"; return 0 ;; esac
    done
    return 1
}

# ---- GRUB: editing (in memory, then one atomic write) ----

# Remove every token equal to <key> or <key>=* from <content>.
grub_content_without_key() {
    local content="$1" key="$2" out="" t
    local -a toks
    read -ra toks <<< "$content"
    for t in "${toks[@]}"; do
        if [ "$t" = "$key" ] || [[ "$t" == "$key="* ]]; then continue; fi
        out+="${out:+ }$t"
    done
    printf '%s' "$out"
}

# Rewrite the last assignment of <var> with new content, keeping its
# prefix, quoting style and trailing comment. Creates the line if missing.
# usage: grub_set_content <var> <new-content>
grub_set_content() {
    local var="$1" new="$2" idx re prefix q
    idx=$(grub_last_assign "$var")
    if [ -z "$idx" ]; then
        GRUB_LINES+=("${var}=\"${new}\"")
        return 0
    fi
    re="^([[:space:]]*(export[[:space:]]+)?)${var}=(.*)\$"
    [[ "${GRUB_LINES[idx]}" =~ $re ]] || return 1
    prefix="${BASH_REMATCH[1]}"
    grub_parse_value "${BASH_REMATCH[3]}" || return 1
    q="${G_QUOTE:-\"}"
    GRUB_LINES[idx]="${prefix}${var}=${q}${new}${q}${G_REST}"
}

# Current content of the last assignment line (raw, before self-ref resolution)
grub_line_content() {
    local var="$1" idx re
    idx=$(grub_last_assign "$var")
    [ -n "$idx" ] || { printf ''; return 0; }
    re="^[[:space:]]*(export[[:space:]]+)?${var}=(.*)\$"
    [[ "${GRUB_LINES[idx]}" =~ $re ]] || return 1
    grub_parse_value "${BASH_REMATCH[2]}" || return 1
    printf '%s' "$G_CONTENT"
}

# A token we are willing to write: no quotes, backslashes, or expansions.
grub_token_safe() {
    [[ "$1" =~ ^[A-Za-z0-9_.:,=+@%/-]+$ ]]
}

grub_backup() {
    [ "$GRUB_BACKUP_DONE" = true ] && return 0
    # Nanoseconds plus a counter: never overwrite an earlier (pristine) backup.
    local backup n=0 stamp
    stamp=$(date +%Y%m%d-%H%M%S.%N)
    backup="${GRUB_FILE}.freeze-diag.${stamp}"
    while [ -e "$backup" ]; do n=$((n + 1)); backup="${GRUB_FILE}.freeze-diag.${stamp}-$n"; done
    if run_root cp -p -n "$GRUB_FILE" "$backup" && [ -e "$backup" ]; then
        ok "Backup: ${BOLD}$backup${NC}"
        GRUB_BACKUP_DONE=true
        return 0
    fi
    warn "Could not back up $GRUB_FILE; refusing to edit it."
    return 1
}

# Write GRUB_LINES back atomically.
grub_write() {
    local tmp dest mode
    tmp=$(make_tmp) || return 1
    printf '%s\n' "${GRUB_LINES[@]}" > "$tmp"
    dest=$(readlink -f "$GRUB_FILE" 2>/dev/null || echo "$GRUB_FILE")
    mode=$(stat -c %a "$dest" 2>/dev/null || echo 644)
    if install_root_file "$tmp" "$dest" "$mode"; then
        rm -f "$tmp"
        return 0
    fi
    rm -f "$tmp"
    return 1
}

# Hint for regenerating the boot configuration on this distribution.
grub_update_hint() {
    if command -v update-grub &>/dev/null; then
        echo "sudo update-grub"
    elif command -v grub2-mkconfig &>/dev/null; then
        if [ -d /boot/grub2 ] || [ ! -d /boot/grub ]; then
            echo "sudo grub2-mkconfig -o /boot/grub2/grub.cfg"
        else
            echo "sudo grub2-mkconfig -o /boot/grub/grub.cfg"
        fi
    elif command -v grub-mkconfig &>/dev/null; then
        echo "sudo grub-mkconfig -o /boot/grub/grub.cfg"
    else
        echo "regenerate your bootloader configuration"
    fi
}

# usage: add_grub_params <DEFAULT|LINUX> <description> <param>...
# Each param (key=value or bare flag) replaces any other value of the same key
# in BOTH GRUB_CMDLINE_LINUX and GRUB_CMDLINE_LINUX_DEFAULT, then is appended
# to the target variable.
add_grub_params() {
    local which="$1" desc="$2"
    shift 2
    local params=("$@")
    local target_var
    target_var=$(grub_var_name "$which")

    info "Adding to ${BOLD}${target_var}${NC}: ${desc}"

    if grub_load; then
        grub_dropin_warnings
    else
        warn "$GRUB_FILE not found (systemd-boot, kernelstub or another bootloader?)."
        info "Add these kernel parameters with your bootloader's own tooling: ${params[*]}"
        GRUB_MANUAL+=("${params[@]}")
        return 0
    fi

    local p key old v content newc changed=false
    for p in "${params[@]}"; do
        if ! grub_token_safe "$p"; then
            warn "Refusing unsafe parameter: $p"
            return 1
        fi
        if grub_param_effective "$p"; then
            ok "Already effective: ${BOLD}$p${NC}"
            continue
        fi
        key="${p%%=*}"
        if old=$(grub_effective_value "$key"); then
            info "Replacing existing ${BOLD}${key}${NC} (${key}=${old%%|*} in ${old##*|})"
        fi
        for v in "$(grub_var_name LINUX)" "$(grub_var_name DEFAULT)"; do
            [ -n "$(grub_last_assign "$v")" ] || continue
            content=$(grub_line_content "$v") || { warn "Cannot parse $v in $GRUB_FILE; edit it manually."; return 1; }
            newc=$(grub_content_without_key "$content" "$key")
            [ "$newc" = "$content" ] || grub_set_content "$v" "$newc"
        done
        info "Adding: ${BOLD}$p${NC}"
        content=$(grub_line_content "$target_var") || { warn "Cannot parse $target_var in $GRUB_FILE; edit it manually."; return 1; }
        grub_set_content "$target_var" "${content:+$content }$p"
        changed=true
    done

    if [ "$changed" = false ]; then
        ok "All params already effective in $GRUB_FILE"
        return 0
    fi

    # Verify the in-memory result before touching the file
    for p in "${params[@]}"; do
        if ! grub_param_effective "$p"; then
            warn "Internal check failed for $p; $GRUB_FILE left untouched (a drop-in in $GRUB_DROPIN_DIR may override it)."
            return 1
        fi
    done

    grub_backup || return 1
    if ! grub_write; then
        warn "Writing $GRUB_FILE failed; the backup is intact."
        return 1
    fi
    # Re-read what is on disk
    grub_load
    for p in "${params[@]}"; do
        if ! grub_param_effective "$p"; then
            warn "After writing, ${p} is not effective in $GRUB_FILE (check drop-ins in $GRUB_DROPIN_DIR); restore from the backup."
            return 1
        fi
    done
    ok "Updated ${BOLD}${target_var}=\"$(grub_effective "$target_var")\"${NC}"
    GRUB_UPDATED=true
}

# ---- Sysctl helpers ----

sysctl_path() {
    echo "$PROC_SYS/${1//.//}"
}

sysctl_exists() {
    [ -e "$(sysctl_path "$1")" ]
}

read_sysctl_val() {
    local p v=""
    p=$(sysctl_path "$1")
    if [ -r "$p" ]; then
        v=$(cat "$p" 2>/dev/null || true)
        v="${v//$'\t'/ }"
    fi
    printf '%s\n' "$v"
}

# Apply live and remember for persistence. Keys the running kernel does not
# have (no CONFIG_HARDLOCKUP_DETECTOR, ...) are skipped with a warning.
set_sysctl_key() {
    local key="$1" expected="$2" desc="$3"
    local current
    info "${desc}"
    if ! sysctl_exists "$key"; then
        warn "${BOLD}${key}${NC} is not available on this kernel — skipped"
        return 0
    fi
    current=$(read_sysctl_val "$key" | head -1)
    cmd "sysctl -w ${key}=${expected}"
    if [ "$current" = "$expected" ]; then
        ok "${BOLD}${key}${NC} already = ${expected}"
    else
        echo -e "    Current: ${YELLOW}${current}${NC} → ${GREEN}${expected}${NC}"
        if run_root sysctl -w "${key}=${expected}" > /dev/null 2>&1 \
            && [ "$(read_sysctl_val "$key" | head -1)" = "$expected" ]; then
            ok "${BOLD}${key}${NC} set to ${expected}"
        else
            warn "Could not set ${key} (value is still $(read_sysctl_val "$key" | head -1)); not persisting it"
            return 0
        fi
    fi
    SYSCTL_ENTRIES+=("${key}=${expected}")
}

# Read "key = value" lines of a sysctl file into the assoc array named $2.
sysctl_read_file() {
    local file="$1" line k v
    [ -r "$file" ] || return 0
    while IFS= read -r line; do
        line="${line%%#*}"
        [[ "$line" == *=* ]] || continue
        k="${line%%=*}"; v="${line#*=}"
        k="${k//[[:space:]]/}"
        v="${v#"${v%%[![:space:]]*}"}"; v="${v%"${v##*[![:space:]]}"}"
        [ -n "$k" ] && SYSCTL_PERSISTED["$k"]="$v"
    done < "$file"
}

# Persist SYSCTL_ENTRIES: merge with the entries this tool already manages
# (or migrates from the legacy file) and rewrite the file whole, atomically.
# Replacing instead of appending keeps toggles (panic <-> relax) from
# growing the file or leaving stale values behind.
install_sysctl_file() {
    [ "${#SYSCTL_ENTRIES[@]}" -gt 0 ] || return 0
    local -A SYSCTL_PERSISTED=()
    local e k
    sysctl_read_file "$SYSCTL_FILE_LEGACY"
    sysctl_read_file "$SYSCTL_FILE"
    for e in "${SYSCTL_ENTRIES[@]}"; do
        SYSCTL_PERSISTED["${e%%=*}"]="${e#*=}"
    done

    local tmp
    tmp=$(make_tmp) || return 1
    {
        echo "# Managed by freeze-diag diag-harden.sh — rewritten on every run."
        echo "# Named 99-zz-* so it sorts after distro defaults."
        for k in $(printf '%s\n' "${!SYSCTL_PERSISTED[@]}" | sort); do
            echo "${k}=${SYSCTL_PERSISTED[$k]}"
        done
    } > "$tmp"

    if [ -f "$SYSCTL_FILE" ] && cmp -s "$tmp" "$SYSCTL_FILE" && [ ! -e "$SYSCTL_FILE_LEGACY" ]; then
        ok "Sysctl entries already persisted in ${BOLD}$SYSCTL_FILE${NC}"
        rm -f "$tmp"
        return 0
    fi
    if install_root_file "$tmp" "$SYSCTL_FILE" 0644; then
        ok "Persisted to ${BOLD}$SYSCTL_FILE${NC}"
        if [ -e "$SYSCTL_FILE_LEGACY" ]; then
            run_root rm -f "$SYSCTL_FILE_LEGACY" && info "Migrated and removed legacy $SYSCTL_FILE_LEGACY"
        fi
    else
        warn "Could not write $SYSCTL_FILE"
    fi
    rm -f "$tmp"
    warn_sysctl_conf_conflicts
    return 0
}

# /etc/sysctl.conf is applied after every sysctl.d file and would silently
# undo the persisted values at boot.
warn_sysctl_conf_conflicts() {
    [ -r "$SYSCTL_CONF" ] || return 0
    local e k v line cur
    for e in "${SYSCTL_ENTRIES[@]}"; do
        k="${e%%=*}"; v="${e#*=}"
        cur=$(grep -E "^[[:space:]]*${k//./\\.}[[:space:]]*=" "$SYSCTL_CONF" 2>/dev/null | tail -1 || true)
        [ -n "$cur" ] || continue
        cur="${cur#*=}"
        cur="${cur#"${cur%%[![:space:]]*}"}"; cur="${cur%"${cur##*[![:space:]]}"}"
        if [ "$cur" != "$v" ]; then
            warn "$SYSCTL_CONF sets ${k}=${cur}, which overrides ${v} at boot — edit it."
        fi
    done
    return 0
}

# ---- Status display ----

cmdline_status() {
    local which="$1" label="$2" line
    line=$(read_grub_cmdline "$which")
    if [ -n "$line" ]; then
        echo -e "  ${CYAN}${label}${NC}: ${BOLD}${line}${NC}"
    else
        echo -e "  ${CYAN}${label}${NC}: (empty)"
    fi
}

HARDEN_GRUB_KEYS=(
    "amdgpu.lockup_timeout"
    "amdgpu.gpu_recovery"
    "nvme_core.default_ps_max_latency_us"
    "panic"
    "processor.max_cstate"
    "idle"
    "iommu.strict"
)

show_status() {
    header "System Hardening Status"

    grub_load && grub_dropin_warnings
    echo -e "${BOLD}Boot parameters (GRUB):${NC}"
    if [ -f "$GRUB_FILE" ]; then
        cmdline_status "DEFAULT" "GRUB_CMDLINE_LINUX_DEFAULT"
        cmdline_status "LINUX"   "GRUB_CMDLINE_LINUX"
    else
        info "$GRUB_FILE not present (different bootloader?)"
    fi

    local grp res val var
    for grp in "${HARDEN_GRUB_KEYS[@]}"; do
        if res=$(grub_effective_value "$grp"); then
            val="${res%%|*}"; var="${res##*|}"
            ok "${BOLD}${grp}${NC} → ${GREEN}${grp}=${val}${NC} (${var}, last occurrence wins)"
        else
            warn "${BOLD}${grp}${NC} → not set"
        fi
    done

    echo ""
    echo -e "${BOLD}Runtime sysctl settings:${NC}"

    local key panic_armed=false
    for key in kernel.softlockup_panic kernel.hardlockup_panic kernel.hung_task_panic kernel.panic_on_oops kernel.panic; do
        local want="1" timed=false
        [ "$key" = "kernel.panic" ] && want="10"
        case "$key" in kernel.softlockup_panic|kernel.hung_task_panic|kernel.panic_on_oops) timed=true; want="0" ;; esac
        if ! sysctl_exists "$key"; then
            info "${BOLD}${key}${NC} = (not available on this kernel)"
            continue
        fi
        val=$(read_sysctl_val "$key" | head -1)
        if [ "$timed" = true ] && [ "$val" = "1" ]; then
            panic_armed=true
            warn "${BOLD}${key}${NC} = ${RED}1${NC}  (ARMED: can reboot on a survivable event; safe value: 0)"
        elif [ "$val" = "$want" ]; then
            if [ "$timed" = true ]; then
                ok "${BOLD}${key}${NC} = ${GREEN}0${NC} (safe)"
            else
                ok "${BOLD}${key}${NC} = ${GREEN}${val}${NC}"
            fi
        elif [ -n "$val" ]; then
            warn "${BOLD}${key}${NC} = ${RED}${val}${NC}  (hardened value: ${want})"
        else
            warn "${BOLD}${key}${NC} = (unreadable)"
        fi
    done

    if [ -e "$KDUMP_CONFIG" ] && [ ! -e "$KDUMP_DROPIN" ]; then
        warn "kdump-tools sets panic_on_oops=1 at every boot. Fix: $0 --relax-panic"
    fi

    if [ "$panic_armed" = true ]; then
        local until_epoch
        until_epoch=$(panic_expiry)
        if [ -n "$until_epoch" ] && [ "$until_epoch" -gt "$(date +%s)" ] \
            && $SYSTEMCTL is-active --quiet freeze-diag-panic-arm.service > /dev/null 2>&1; then
            warn "Panic-on-event is armed until ${BOLD}$(date -d "@$until_epoch" '+%Y-%m-%d %H:%M')${NC}, then restored to safe values automatically."
        else
            warn "Panic-on-event is armed with ${RED}NO working expiry${NC}: it stays until changed (set outside freeze-diag, or the timer is not running)."
        fi
        info "Restore safe values now: $0 --relax-panic"
    fi

    echo ""
    echo -e "${BOLD}Runtime hardware posture:${NC}"
    local boost taint
    boost=$(cat "$BOOST_PATH" 2>/dev/null || echo "n/a")
    taint=$(cat "$PROC_SYS/kernel/tainted" 2>/dev/null || echo "n/a")
    if [ "$boost" = "0" ]; then
        ok "${BOLD}CPU turbo boost${NC} = ${GREEN}disabled${NC} (marginality mitigation active)"
    else
        info "${BOLD}CPU turbo boost${NC} = ${boost} (1 = enabled)"
    fi
    if $SYSTEMCTL is-enabled disable-cpu-boost.service > /dev/null 2>&1; then
        ok "boost-off persistence: ${GREEN}enabled${NC} (disable-cpu-boost.service)"
    fi
    if grep -qw 'iommu.strict=1' "$PROC_CMDLINE" 2>/dev/null; then
        ok "${BOLD}iommu.strict=1${NC} active this boot (DMA faults visible)"
    fi
    if [ "$taint" = "0" ] || [ "$taint" = "n/a" ]; then
        ok "${BOLD}kernel tainted${NC} = ${taint}"
    elif [ "$taint" = "64" ]; then
        ok "${BOLD}kernel tainted${NC} = 64 (TAINT_USER only — expected with amdgpu.gpu_recovery=1)"
    else
        warn "${BOLD}kernel tainted${NC} = ${taint} (decode: bit 7=DIE/oops fired, bit 9=warn fired, bit 6=user)"
    fi

    echo ""
    echo -e "${BOLD}Persistence files:${NC}"
    local f line shown=false
    for f in "$SYSCTL_FILE" "$SYSCTL_FILE_LEGACY"; do
        [ -f "$f" ] || continue
        shown=true
        echo -e "  ${CYAN}$f${NC}:"
        while IFS= read -r line; do
            echo "    $line"
        done < "$f"
    done
    [ "$shown" = true ] || info "$SYSCTL_FILE: not present"

    if [ -f "$GRUB_FILE" ]; then
        echo ""
        echo -e "${BOLD}Note:${NC} GRUB changes require ${YELLOW}$(grub_update_hint)${NC} + reboot to take effect."
        echo -e "      Sysctl changes are live immediately and persist via the sysctl.d file."

        # Detect GRUB configured but not active: check each token individually
        local missing="" res2 want tok cmdline
        cmdline=" $(cat "$PROC_CMDLINE" 2>/dev/null) "
        for grp in "${HARDEN_GRUB_KEYS[@]}"; do
            res2=$(grub_effective_value "$grp") || continue
            want="${res2%%|*}"
            if [ -n "$want" ]; then tok="${grp}=${want}"; else tok="$grp"; fi
            [[ "$cmdline" == *" $tok "* ]] || missing+="$tok "
        done
        if [ -n "$missing" ]; then
            echo ""
            warn "GRUB has params that are NOT active this boot: ${missing% }"
            info "The boot configuration was not regenerated after the last edit, or you have not rebooted."
            info "Run: ${BOLD}$(grub_update_hint) && sudo reboot${NC}"
        fi
    fi
}

# ---- Apply functions ----

apply_amdgpu_recovery() {
    header "Fix: AMD GPU Lockup Recovery"
    echo -e "  Prevents total system freeze when amdgpu encounters a"
    echo -e "  GPU ring fence timeout on Radeon 780M (Phoenix)."
    echo -e ""
    echo -e "  ${BOLD}amdgpu.lockup_timeout=10000${NC} — wait 10s before declaring lockup"
    echo -e "  ${BOLD}amdgpu.gpu_recovery=1${NC}         — attempt GPU reset on lockup"
    echo ""

    add_grub_params "DEFAULT" "AMD GPU lockup detection + recovery" \
        "amdgpu.lockup_timeout=10000" "amdgpu.gpu_recovery=1"
}

apply_nvme_power_save() {
    header "Fix: NVMe Power State Latency"
    echo -e "  Prevents NVMe drive from entering deep power states"
    echo -e "  that cause I/O latency spikes and potential controller hangs."
    echo -e ""
    echo -e "  ${BOLD}nvme_core.default_ps_max_latency_us=0${NC} — disable NVMe power saving"
    echo ""

    add_grub_params "DEFAULT" "NVMe power state latency fix" \
        "nvme_core.default_ps_max_latency_us=0"
}

apply_disable_deep_cstates() {
    header "Fix: Ryzen Deep C-State / SMM Lockup"
    echo -e "  Prevents total system freeze from deep CPU C-states on Ryzen."
    echo -e "  NMI watchdog can't fire if CPU is stuck in SMM or deep C-state."
    echo -e ""
    echo -e "  ${BOLD}processor.max_cstate=1${NC}  — limit to C1, no deep sleep"
    echo -e "  ${BOLD}idle=nomwait${NC}              — use HLT instead of buggy MWAIT"
    echo ""

    add_grub_params "LINUX" "Ryzen deep C-state lockup fix" \
        "processor.max_cstate=1" "idle=nomwait"
}

apply_disable_cpu_boost() {
    header "Experiment: Disable CPU Turbo Boost"
    echo -e "  Mitigation for suspected hardware marginality under boost-clock"
    echo -e "  transients (random single-bit corruption, memtest-clean RAM)."
    echo -e "  Applies immediately (no reboot) and persists via a systemd unit."
    echo -e "  Cost: peak single-core clock drops to base; sustained multicore"
    echo -e "  throughput barely changes."
    echo ""

    [ -e "$BOOST_PATH" ] || { warn "$BOOST_PATH not present on this system"; return 1; }

    # Remember what boost was before the first disable, so --enable-cpu-boost
    # restores it (the user may have had boost off for another reason).
    if [ ! -e "$BOOST_STATE" ]; then
        local prior tmp
        prior=$(cat "$BOOST_PATH" 2>/dev/null || echo 1)
        tmp=$(make_tmp)
        echo "$prior" > "$tmp"
        run_root mkdir -p "$(dirname "$BOOST_STATE")"
        if install_root_file "$tmp" "$BOOST_STATE" 0644; then
            info "Recorded previous boost state (${prior}) in $BOOST_STATE"
        else
            warn "Could not record the previous boost state; --enable-cpu-boost will set 1"
        fi
        rm -f "$tmp"
    fi

    echo 0 | run_root tee "$BOOST_PATH" > /dev/null
    ok "boost = $(cat "$BOOST_PATH" 2>/dev/null) (0 = disabled)"

    local unit_tmp
    unit_tmp=$(make_tmp)
    cat > "$unit_tmp" <<UNITEOF
[Unit]
Description=Disable CPU turbo boost (stability mitigation, freeze-diag harden)
After=multi-user.target

[Service]
Type=oneshot
ExecStart=/bin/sh -c 'echo 0 > ${BOOST_PATH}'

[Install]
WantedBy=multi-user.target
UNITEOF
    install_root_file "$unit_tmp" "$BOOST_UNIT" 0644
    rm -f "$unit_tmp"
    run_root $SYSTEMCTL daemon-reload
    run_root $SYSTEMCTL enable disable-cpu-boost.service > /dev/null 2>&1 || true
    ok "Persisted across reboots (disable-cpu-boost.service enabled)"
    info "Rollback: $0 --enable-cpu-boost"
}

apply_enable_cpu_boost() {
    header "Restore CPU Turbo Boost"
    local prior=1
    if [ -r "$BOOST_STATE" ]; then
        prior=$(cat "$BOOST_STATE" 2>/dev/null || echo 1)
        [[ "$prior" =~ ^[01]$ ]] || prior=1
    else
        info "No record of the previous state; assuming boost was on (1)."
    fi
    run_root $SYSTEMCTL disable disable-cpu-boost.service > /dev/null 2>&1 || true
    run_root rm -f "$BOOST_UNIT"
    run_root $SYSTEMCTL daemon-reload
    if [ -e "$BOOST_PATH" ]; then
        echo "$prior" | run_root tee "$BOOST_PATH" > /dev/null 2>&1 || true
    fi
    run_root rm -f "$BOOST_STATE"
    ok "boost = $(cat "$BOOST_PATH" 2>/dev/null || echo n/a) (restored to ${prior}); persistence removed"
}

apply_iommu_strict() {
    header "Experiment: Strict IOMMU (DMA fault visibility)"
    echo -e "  With lazy IOMMU, a misbehaving device (GPU, WiFi, NVMe) can DMA"
    echo -e "  into freed/foreign memory and silently corrupt the kernel —"
    echo -e "  indistinguishable from RAM bit flips. ${BOLD}iommu.strict=1${NC} makes"
    echo -e "  every such access an immediate, attributable AMD-Vi IO_PAGE_FAULT."
    echo -e "  Cost: a few % I/O overhead. Diagnostic posture, revert when done."
    echo ""

    add_grub_params "LINUX" "strict IOMMU TLB invalidation (DMA fault visibility)" \
        "iommu.strict=1"
}

# Expiry epoch of the current arming ("" when there is no valid record).
panic_expiry() {
    local u=""
    [ -r "$PANIC_STATE" ] && u=$(cat "$PANIC_STATE" 2>/dev/null || true)
    [[ "$u" =~ ^[0-9]+$ ]] && echo "$u"
    return 0
}

# Cancel the timed arming: stop and remove the unit, script and expiry record.
remove_panic_timer() {
    run_root $SYSTEMCTL disable --now freeze-diag-panic-arm.service > /dev/null 2>&1 || true
    run_root rm -f "$PANIC_UNIT" "$PANIC_STATE" "$PANIC_SCRIPT"
    run_root $SYSTEMCTL daemon-reload > /dev/null 2>&1 || true
    info "Time-limited panic arming removed"
}

# Warn, then ask the user to confirm. Returns 1 (and arms nothing) unless the
# user confirmed: by typing "arm" on a terminal, or with --confirm-panic.
confirm_panic_arm() {
    local hung
    hung=$(read_sysctl_val kernel.hung_task_timeout_secs | head -1)
    echo ""
    echo -e "  ${RED}${BOLD}Please read before arming panic-on-event${NC}"
    echo -e "  With these three settings on, the kernel ${BOLD}reboots the machine${NC} (after 10s) on:"
    echo -e "    - a soft lockup (a CPU stuck in the kernel)          ${BOLD}kernel.softlockup_panic${NC}"
    echo -e "    - a hung task (blocked more than ${hung:-60}s)               ${BOLD}kernel.hung_task_panic${NC}"
    echo -e "    - any kernel oops, even in a driver the system survives ${BOLD}kernel.panic_on_oops${NC}"
    echo -e "  These events are often harmless and pass on their own. Each reboot loses"
    echo -e "  unsaved work in open applications, and repeated events can cause reboot loops."
    echo -e "  It helps only while you are actively trying to capture a freeze."
    echo -e "  Safeguards: the arming ${BOLD}expires by itself${NC} (also across reboots) and safe"
    echo -e "  values (0) are restored; ${BOLD}$0 --status${NC} shows the expiry and"
    echo -e "  ${BOLD}$0 --relax-panic${NC} cancels it at any time."
    echo ""
    if [ "$PANIC_CONFIRMED" = true ]; then
        info "Confirmed with --confirm-panic: arming for ${PANIC_ARM_DAYS} day(s)."
        return 0
    fi
    if [ ! -t 0 ]; then
        warn "Not armed: this choice needs your confirmation."
        info "Run it from a terminal, or add ${BOLD}--confirm-panic${NC} [--panic-days=N] to confirm explicitly."
        return 1
    fi
    local d answer
    echo -ne "${BOLD}Arm for how many days? [1-${PANIC_MAX_DAYS}, default ${PANIC_ARM_DAYS}]${NC} "
    read -r d || d=""
    if [ -n "$d" ]; then
        if d=$(panic_days_norm "$d"); then
            PANIC_ARM_DAYS="$d"
        else
            info "Not a number from 1 to ${PANIC_MAX_DAYS}: not armed."
            return 1
        fi
    fi
    echo -ne "${BOLD}Type 'arm' to arm panic-on-event for ${PANIC_ARM_DAYS} day(s), anything else to skip:${NC} "
    read -r answer || answer=""
    if [ "$answer" != "arm" ]; then
        info "Not armed. Safe values stay in place."
        return 1
    fi
    return 0
}

# Entries a previous release persisted as 1 would keep the panic armed
# forever: rewrite them as 0 (live values are left alone).
demote_persisted_timed_keys() {
    local -A SYSCTL_PERSISTED=()
    local k
    sysctl_read_file "$SYSCTL_FILE_LEGACY"
    sysctl_read_file "$SYSCTL_FILE"
    for k in "${PANIC_TIMED_KEYS[@]}"; do
        if [ "${SYSCTL_PERSISTED[$k]:-}" = "1" ]; then
            SYSCTL_ENTRIES+=("${k}=0")
            info "${BOLD}${k}=1${NC} was persisted without expiry: persisting 0 instead"
        fi
    done
}

# Roll back a half-finished arming without touching the other queued sysctl
# entries: timer removed, live values back to 0, 0 persisted.
abort_panic_arm() {
    local key
    warn "$1"
    remove_panic_timer
    for key in "${PANIC_TIMED_KEYS[@]}"; do
        sysctl_exists "$key" || continue
        run_root sysctl -w "${key}=0" > /dev/null 2>&1 || true
        SYSCTL_ENTRIES+=("${key}=0")
    done
    info "Not armed; safe values restored."
    return 1
}

# Arm the three timed keys until now + PANIC_ARM_DAYS. The timer is installed
# and verified running BEFORE any live value is set, so an armed value never
# exists without an expiry. They are persisted as 0 and re-armed at boot by the
# unit, which also restores 0 at expiry.
arm_panic_timed() {
    if ! confirm_panic_arm; then
        demote_persisted_timed_keys
        return 1
    fi
    local key i until_epoch tmp script_body days unit_script
    case "${PANIC_STATE}${PANIC_SCRIPT}${PANIC_UNIT}" in
        *$'\n'*|*'"'*|*\\*)
            abort_panic_arm "Paths with a newline, double quote or backslash are not supported for the timer"
            return 1 ;;
    esac
    # systemd expands % and $ in ExecStart
    unit_script=${PANIC_SCRIPT//%/%%}; unit_script=${unit_script//\$/\$\$}
    days=$(panic_days_norm "$PANIC_ARM_DAYS") || days=7
    PANIC_ARM_DAYS="$days"
    until_epoch=$(( $(date +%s) + days * 86400 ))

    run_root mkdir -p "$(dirname "$PANIC_STATE")" "$(dirname "$PANIC_SCRIPT")"
    tmp=$(make_tmp)
    script_body=$(cat <<'SCRIPTEOF'
#!/bin/sh
# Managed by freeze-diag diag-harden.sh. Arms panic-on-event only until the
# expiry epoch in the state file (never more than 30 days from now, whatever
# the file says), then restores safe values and disables itself.
state=@STATE@
set_all() {
    for k in kernel.softlockup_panic kernel.hung_task_panic kernel.panic_on_oops; do
        sysctl -w "$k=$1" > /dev/null 2>&1 || true
    done
}
u=$(cat "$state" 2>/dev/null || echo 0)
case "$u" in ''|*[!0-9]*) u=0 ;; esac
max=$(( $(date +%s) + 30 * 86400 ))
[ "$u" -le "$max" ] || u=$max
now=$(date +%s)
if [ "$u" -gt "$now" ]; then
    set_all 1
    # Wall clock ends the arming at the recorded time; the boot-time clock
    # (/proc/uptime, includes suspend) bounds it too, so a wall-clock step
    # backwards cannot stretch it.
    { read -r up _ < /proc/uptime; } 2>/dev/null || up=0
    stop=$(( ${up%%.*} + u - now ))
    while [ "$(date +%s)" -lt "$u" ]; do
        { read -r up _ < /proc/uptime; } 2>/dev/null || break
        [ "${up%%.*}" -lt "$stop" ] || break
        sleep 30
    done
fi
set_all 0
rm -f "$state"
systemctl disable freeze-diag-panic-arm.service > /dev/null 2>&1 || true
SCRIPTEOF
)
    script_body="${script_body//@STATE@/"${PANIC_STATE@Q}"}"
    echo "$until_epoch" > "$tmp"
    install_root_file "$tmp" "$PANIC_STATE" 0644 || { rm -f "$tmp"; abort_panic_arm "Could not record the expiry"; return 1; }
    printf '%s\n' "$script_body" > "$tmp"
    install_root_file "$tmp" "$PANIC_SCRIPT" 0755 || { rm -f "$tmp"; abort_panic_arm "Could not install $PANIC_SCRIPT"; return 1; }
    cat > "$tmp" <<UNITEOF
[Unit]
Description=Time-limited panic-on-event arming (freeze-diag harden)
After=systemd-sysctl.service kdump-tools.service

[Service]
Type=simple
ExecStart=/bin/sh "${unit_script}"

[Install]
WantedBy=multi-user.target
UNITEOF
    install_root_file "$tmp" "$PANIC_UNIT" 0644 || { rm -f "$tmp"; abort_panic_arm "Could not install $PANIC_UNIT"; return 1; }
    rm -f "$tmp"
    run_root $SYSTEMCTL daemon-reload > /dev/null 2>&1 || true
    if ! run_root $SYSTEMCTL enable freeze-diag-panic-arm.service > /dev/null 2>&1 \
        || ! run_root $SYSTEMCTL restart freeze-diag-panic-arm.service > /dev/null 2>&1 \
        || ! $SYSTEMCTL is-active --quiet freeze-diag-panic-arm.service > /dev/null 2>&1; then
        abort_panic_arm "The expiry timer could not be started, so nothing is armed (an armed setting without an expiry is never left behind)"
        return 1
    fi

    for key in "${PANIC_TIMED_KEYS[@]}"; do
        set_sysctl_key "$key" "1" "Panic on ${key#kernel.} (time-limited)"
    done
    for i in "${!SYSCTL_ENTRIES[@]}"; do
        case "${SYSCTL_ENTRIES[$i]}" in
            kernel.softlockup_panic=1|kernel.hung_task_panic=1|kernel.panic_on_oops=1)
                SYSCTL_ENTRIES[$i]="${SYSCTL_ENTRIES[$i]%=1}=0" ;;
        esac
    done
    ok "Armed until ${BOLD}$(date -d "@$until_epoch" '+%Y-%m-%d %H:%M')${NC} (${PANIC_ARM_DAYS} day(s)); safe values return automatically"
    info "Cancel earlier: $0 --relax-panic"
}

# No-op without kdump-tools. The drop-in is never removed: while panics are
# armed the timer unit starts after kdump-tools and sets 1 again, and after the
# expiry nothing may bring panic_on_oops=1 back.
install_kdump_override() {
    [ -e "$KDUMP_CONFIG" ] || return 0
    local tmp
    tmp=$(make_tmp)
    printf '[Service]\nExecStartPost=/usr/sbin/sysctl -w kernel.panic_on_oops=0\n' > "$tmp"
    if run_root mkdir -p "$(dirname "$KDUMP_DROPIN")" \
        && install_root_file "$tmp" "$KDUMP_DROPIN" 0644 \
        && run_root $SYSTEMCTL daemon-reload > /dev/null 2>&1; then
        ok "kdump-tools override installed: panic_on_oops stays 0 after boot"
    else
        warn "Could not install $KDUMP_DROPIN: kdump-tools will set panic_on_oops=1 again at boot"
    fi
    rm -f "$tmp"
}

apply_relax_panic() {
    header "Relax: panic-on-lockup posture → recover instead of reboot"
    echo -e "  The inverse of --panic-on-lockup. Once the system has proven"
    echo -e "  stable, panicking on every oops/lockup turns survivable events"
    echo -e "  into reboots. This restores recover-in-place behavior."
    echo -e "  (amdgpu recovery params, panic=10 and kernel.panic=10 are kept:"
    echo -e "   they only matter once a panic has actually happened.)"
    echo ""

    echo -e "${BOLD}Runtime sysctl settings (live immediately):${NC}"
    SYSCTL_ENTRIES=()
    set_sysctl_key "kernel.softlockup_panic" "0" "Recover from soft lockup (no panic)"
    set_sysctl_key "kernel.hardlockup_panic" "0" "Recover from hard lockup (no panic)"
    set_sysctl_key "kernel.hung_task_panic" "0"  "Log hung tasks without panicking"
    set_sysctl_key "kernel.panic_on_oops"  "0"  "Contain oops without panicking"
    set_sysctl_key "kernel.panic_on_warn"  "0"  "Log WARN() without panicking"
    install_sysctl_file
    install_kdump_override
    remove_panic_timer
    info "Re-arm diagnostics anytime with: $0 --panic-on-lockup"
}

apply_panic_on_lockup() {
    header "Fix: Kernel Panic on Lockup"
    echo -e  "  Makes the kernel panic (then reboot after 10s) instead of"
    echo -e  "  hanging frozen, so a freeze leaves a record behind."
    echo -e  ""
    echo -e  "  ${BOLD}kernel.hardlockup_panic=1${NC}  — panic on hard lockup (a real hang; persisted)"
    echo -e  "  ${BOLD}kernel.panic=10${NC}           — reboot 10s after panic (live + persisted)"
    echo -e  "  ${BOLD}panic=10${NC}                   — same for early-boot panics (GRUB)"
    echo -e  "  Only with your confirmation, and only for a limited time (never indefinitely):"
    echo -e  "  ${BOLD}kernel.softlockup_panic=1${NC}  — panic on soft lockup"
    echo -e  "  ${BOLD}kernel.hung_task_panic=1${NC}   — panic on hung task"
    echo -e  "  ${BOLD}kernel.panic_on_oops=1${NC}    — panic on kernel oops"
    echo ""

    echo -e "${BOLD}Runtime sysctl settings (live immediately):${NC}"
    SYSCTL_ENTRIES=()
    # The reboot delay goes first: a panic with the default delay of 0 hangs
    set_sysctl_key "kernel.panic" "10" "Reboot 10s after a kernel panic"
    set_sysctl_key "kernel.hardlockup_panic" "1" "Panic on hard lockup (NMI watchdog)"
    install_kdump_override
    arm_panic_timed || true
    install_sysctl_file

    echo ""
    echo -e "${BOLD}Boot parameter (GRUB, requires reboot):${NC}"
    add_grub_params "LINUX" "panic=10 (reboot after kernel panic)" \
        "panic=10"
}

print_next_steps() {
    echo ""
    if [ "${#GRUB_MANUAL[@]}" -gt 0 ]; then
        header "Manual step needed"
        echo -e "  No $GRUB_FILE here. Add these kernel parameters to your bootloader:"
        echo -e "  ${BOLD}${GRUB_MANUAL[*]}${NC}"
        if command -v grubby &>/dev/null; then
            cmd "sudo grubby --update-kernel=ALL --args=\"${GRUB_MANUAL[*]}\""
        fi
        return 0
    fi
    if [ "$GRUB_UPDATED" = true ]; then
        echo -e "  ${YELLOW}Run${NC} $(grub_update_hint) ${YELLOW}then reboot to apply.${NC}"
        if command -v grubby &>/dev/null && [ -d /boot/loader/entries ]; then
            info "BLS system (Fedora/RHEL): if the new params are missing after reboot, also run: sudo grubby --update-kernel=ALL --args=\"<params>\""
        fi
    fi
}

apply_fix_all() {
    header "Applying ALL hardening fixes"
    echo -e "  This will modify both GRUB boot parameters and"
    echo -e "  runtime sysctl settings for maximum freeze resilience."
    echo ""

    # Ask for confirmation (only if stdin is a terminal)
    if [ -t 0 ]; then
        echo -e "${YELLOW}WARNING:${NC} GRUB will be updated and the boot configuration must be regenerated."
        echo ""
        echo -ne "${BOLD}Proceed? [y/N]${NC} "
        read -r confirm
        case "$confirm" in
            y|Y|yes|YES) echo "" ;;
            *) echo ""; info "Aborted."; exit 0 ;;
        esac
    else
        echo -e "${YELLOW}WARNING:${NC} Non-interactive mode — applying fixes without confirmation."
        echo ""
    fi

    GRUB_UPDATED=false
    apply_amdgpu_recovery
    apply_nvme_power_save
    apply_disable_deep_cstates
    apply_panic_on_lockup

    echo ""
    if [ "$GRUB_UPDATED" = true ] && [ "${#GRUB_MANUAL[@]}" -eq 0 ]; then
        header "Next Steps"
        echo -e  "  ${BOLD}1.${NC} Regenerate the boot configuration:"
        cmd "$(grub_update_hint)"
        echo ""
        echo -e  "  ${BOLD}2.${NC} Reboot to apply GRUB params:"
        cmd "sudo reboot"
        echo ""
        echo -e  "  ${BOLD}3.${NC} After reboot, verify with:"
        cmd "cat /proc/cmdline"
        cmd "sysctl kernel.softlockup_panic kernel.hardlockup_panic kernel.hung_task_panic kernel.panic"
    elif [ "${#GRUB_MANUAL[@]}" -gt 0 ]; then
        print_next_steps
    else
        info "No GRUB changes needed — all params already present."
        echo ""
        echo -e "  Sysctl changes are live now. They persist across reboot via:"
        echo -e "  ${BOLD}${SYSCTL_FILE}${NC}"
    fi
}

dry_run() {
    header "Dry Run — what ${BOLD}--fix-all${NC} would change"
    echo -e "  Checking current state without making changes..."
    echo ""

    local has_changes=false
    grub_load && grub_dropin_warnings

    dry_param() {
        local p="$1" old
        if grub_param_effective "$p"; then
            ok "${BOLD}${p}${NC} already effective"
        elif old=$(grub_effective_value "${p%%=*}"); then
            warn "${BOLD}${p%%=*}=${old%%|*}${NC} would be replaced by ${BOLD}${p}${NC}"
            has_changes=true
        else
            warn "${BOLD}${p}${NC} would be added"
            has_changes=true
        fi
    }

    echo -e "${BOLD}1. amdgpu recovery${NC}"
    dry_param "amdgpu.lockup_timeout=10000"
    dry_param "amdgpu.gpu_recovery=1"
    echo ""

    echo -e "${BOLD}2. Ryzen deep C-state fix${NC}"
    dry_param "processor.max_cstate=1"
    dry_param "idle=nomwait"
    echo ""

    echo -e "${BOLD}3. NVMe power save fix${NC}"
    dry_param "nvme_core.default_ps_max_latency_us=0"
    echo ""

    echo -e "${BOLD}4. panic behavior${NC}"
    local key k v cur
    local -A SYSCTL_PERSISTED=()
    sysctl_read_file "$SYSCTL_FILE"
    for key in "kernel.hardlockup_panic=1" "kernel.panic=10"; do
        k="${key%=*}"
        v="${key#*=}"
        if ! sysctl_exists "$k"; then
            info "${BOLD}${k}${NC} not available on this kernel (would be skipped)"
            continue
        fi
        cur=$(read_sysctl_val "$k" | head -1)
        if [ "$cur" = "$v" ]; then
            ok "${BOLD}${k}${NC} = ${v} (already set)"
        else
            warn "${BOLD}${k}${NC} = ${cur:-unreadable} → would set to ${v}"
            has_changes=true
        fi
        # Live value alone is not enough: it is lost at reboot unless persisted.
        if [ "${SYSCTL_PERSISTED[$k]:-}" != "$v" ]; then
            warn "${BOLD}${k}=${v}${NC} not persisted in ${SYSCTL_FILE} → would be written"
            has_changes=true
        fi
    done
    if [ -e "$SYSCTL_FILE_LEGACY" ]; then
        warn "legacy ${SYSCTL_FILE_LEGACY} would be migrated and removed"
        has_changes=true
    fi
    for k in "${PANIC_TIMED_KEYS[@]}"; do
        if [ "${SYSCTL_PERSISTED[$k]:-}" = "1" ]; then
            warn "${BOLD}${k}=1${NC} persisted without expiry in ${SYSCTL_FILE} → would be rewritten as 0"
            has_changes=true
        fi
    done
    if [ -e "$KDUMP_CONFIG" ] && [ ! -e "$KDUMP_DROPIN" ]; then
        warn "kdump-tools sets panic_on_oops=1 at boot → override ${KDUMP_DROPIN} would be installed"
        has_changes=true
    fi
    info "softlockup/hung_task/oops panics: --fix-all would ask for your confirmation and arm them for ${PANIC_ARM_DAYS} day(s) only"
    dry_param "panic=10"
    echo ""

    if [ ! -f "$GRUB_FILE" ]; then
        info "$GRUB_FILE not present: boot parameters would have to be added manually."
    fi
    if [ "$has_changes" = true ]; then
        echo -e "  ${YELLOW}Changes needed. Run with --fix-all to apply.${NC}"
    else
        echo -e "  ${GREEN}System already fully hardened. No changes needed.${NC}"
    fi
    echo ""
    echo -e "  ${BOLD}Note:${NC} Use ${CYAN}--status${NC} for full current state."
}

show_help() {
    echo "Usage: diag-harden.sh [OPTION]"
    echo ""
    echo "Kernel parameter hardening for freeze-prone AMD Phoenix laptops."
    echo "Applies settings based on root-cause analysis of GPU lockup freezes."
    echo ""
    echo "Modes:"
    echo "  --status                  Show current kernel and sysctl parameter values"
    echo "  --enable-amdgpu-recovery  Set amdgpu.lockup_timeout=10000 + amdgpu.gpu_recovery=1"
    echo "  --disable-nvme-power-save Set nvme_core.default_ps_max_latency_us=0"
    echo "  --disable-deep-cstates    Add processor.max_cstate=1 + idle=nomwait (Ryzen)"
    echo "  --panic-on-lockup         Set hardlockup_panic=1, kernel.panic=10 (live + persisted),"
    echo "                            panic=10 (GRUB). With your confirmation it also arms"
    echo "                            softlockup_panic, hung_task_panic and panic_on_oops for"
    echo "                            a LIMITED time (default 7 days, max ${PANIC_MAX_DAYS}); they then"
    echo "                            return to 0 by themselves. Non-interactive use needs"
    echo "                            --confirm-panic [--panic-days=N]."
    echo "  --fix-all                 Apply all four above (with confirmation prompt)"
    echo "  --dry-run                 Show what --fix-all would do without changing anything"
    echo ""
    echo "Targeted experiments (one variable at a time, NOT in --fix-all):"
    echo "  --disable-cpu-boost       Turbo boost off now + persist via systemd unit"
    echo "                            (mitigation/test for HW marginality under boost transients)"
    echo "  --enable-cpu-boost        Restore the previous boost state, remove persistence"
    echo "  --enable-iommu-strict     GRUB iommu.strict=1 — rogue device DMA becomes"
    echo "                            visible AMD-Vi IO_PAGE_FAULTs instead of silent corruption"
    echo "  --relax-panic             Revert panic-on-lockup posture once the system is"
    echo "                            proven stable (recover in place instead of rebooting;"
    echo "                            also overrides kdump-tools re-arming oops panics)"
    echo ""
    echo "  --help                    Show this message"
    echo ""
    echo "Example:"
    echo "  diag-harden.sh --status"
    echo "  diag-harden.sh --dry-run"
    echo "  diag-harden.sh --fix-all"
    echo ""
    echo "GRUB edits keep a timestamped backup next to /etc/default/grub. After"
    echo "editing, regenerate the boot configuration ($(grub_update_hint)) and reboot."
}

# ---- Main ----

run_grub_action() {
    # run_grub_action <apply-function>
    GRUB_UPDATED=false
    "$1"
    print_next_steps
}

parse_panic_flags() {
    local a d
    for a in "$@"; do
        case "$a" in
            --confirm-panic) PANIC_CONFIRMED=true ;;
            --panic-days=*)
                if ! d=$(panic_days_norm "${a#*=}"); then
                    warn "--panic-days must be a number from 1 to ${PANIC_MAX_DAYS}"
                    exit 1
                fi
                PANIC_ARM_DAYS="$d" ;;
        esac
    done
}

main() {
    parse_panic_flags "${@:2}"
    case "${1:-}" in
        --status)
            show_status
            ;;
        --enable-amdgpu-recovery)
            check_sudo "$1"
            run_grub_action apply_amdgpu_recovery
            ;;
        --disable-nvme-power-save)
            check_sudo "$1"
            run_grub_action apply_nvme_power_save
            ;;
        --panic-on-lockup)
            check_sudo "$1"
            run_grub_action apply_panic_on_lockup
            ;;
        --disable-deep-cstates)
            check_sudo "$1"
            run_grub_action apply_disable_deep_cstates
            ;;
        --disable-cpu-boost)
            check_sudo "$1"
            apply_disable_cpu_boost
            ;;
        --enable-cpu-boost)
            check_sudo "$1"
            apply_enable_cpu_boost
            ;;
        --enable-iommu-strict)
            check_sudo "$1"
            run_grub_action apply_iommu_strict
            ;;
        --relax-panic)
            check_sudo "$1"
            apply_relax_panic
            ;;
        --fix-all)
            check_sudo "$1"
            apply_fix_all
            ;;
        --dry-run)
            dry_run
            ;;
        --help|-h)
            show_help
            ;;
        *)
            echo "Usage: $0 [--status | --dry-run | --fix-all | --enable-amdgpu-recovery | --disable-nvme-power-save | --disable-deep-cstates | --panic-on-lockup | --disable-cpu-boost | --enable-cpu-boost | --enable-iommu-strict | --relax-panic]"
            echo "Try: $0 --help"
            exit 1
            ;;
    esac
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi
