#!/bin/bash
# collector_fast.sh — 5-second fast metrics
# PSI pressure, load, swap, temps, OOM count, top procs
# Usage: bash collector_fast.sh
# Can also be sourced (tests): the main loop only runs when executed directly.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/lib_common.sh"

STREAM="fast"
PIDFILE="$FD_PID_DIR/freeze-diag-$STREAM.pid"
INTERVAL="${FD_FAST_INTERVAL:-5}"
SEGMENT="${FD_FAST_SEGMENT:-600}"
COUNTER=0
LAST_OOM=0
# Cache Xorg PID across iterations to avoid pgrep every cycle
CACHED_XORG_PID=""

read_pressure() {
    local f="$1" field="${2:-some}" result=0 part
    [ -r "$f" ] || { echo "0"; return; }
    while IFS=' ' read -ra parts; do
        [[ ${parts[0]} == "$field" ]] || continue
        for part in "${parts[@]}"; do
            if [[ "$part" =~ ^avg10=([0-9.]+)$ ]]; then
                result="${BASH_REMATCH[1]}"
                break 2
            fi
        done
    done < "$f" 2>/dev/null
    echo "$result"
}

read_temp() {
    local path="$1" val tenths
    # (a redirect inside $(<file ...) disables the builtin read form and
    # yields an empty string, so use read)
    [ -r "$path" ] || { echo "0"; return; }
    { read -r val < "$path"; } 2>/dev/null || { echo "0"; return; }
    val=${val//[[:space:]]/}
    [[ "$val" =~ ^-?[0-9]+$ ]] || { echo "0"; return; }
    tenths=$(( (val + 50) / 100 ))
    printf "%d.%d\n" $((tenths / 10)) $((tenths % 10))
}

# Cumulative OOM-kill counter from /proc/vmstat (pure bash, no awk).
read_oom_kill() {
    local k v
    while read -r k v; do
        if [ "$k" = "oom_kill" ]; then
            echo "${v:-0}"
            return 0
        fi
    done < "${FD_PROC_DIR:-/proc}/vmstat" 2>/dev/null
    echo 0
}

# Top-3 processes by RSS as "pid,comm,rss;..." — comm is the last ps column
# (it may contain spaces, e.g. "Web Content"); separators in it become '_'.
top3_by_rss() {
    local pid rss comm out=""
    while read -r pid rss comm; do
        comm=${comm//[ |;,]/_}
        out+="$pid,$comm,$rss;"
    done < <(ps -eo pid=,rss=,comm= --sort=-rss 2>/dev/null | head -3)
    echo "$out"
}

# ---- Power supply (mains / battery / USB-C ports) ----
# Tests the power-delivery hypothesis (charger change, source flip, voltage
# sag). Supplies are found by their `type` file (names vary) and re-found on
# every segment roll (hot-plug). Only an allow-list of files is read: never
# uevent, serial_number, manufacturer or model_name. Units: sysfs uses
# micro-V / micro-W; the line uses milli-units. Port names contain ':', so
# USB-C ports are indexed (usb0, usb1...); the name->index map is in the
# segment header.
POWER_DIR=/sys/class/power_supply
POWER_MAINS=""; POWER_BAT=""; POWER_USB=()
POWER_HEADER_DONE=0

power_discover() {
    POWER_MAINS=""; POWER_BAT=""; POWER_USB=()
    local d t scope
    for d in "$POWER_DIR"/*; do
        [ -r "$d/type" ] || continue
        read -r t < "$d/type" 2>/dev/null || continue
        case "$t" in
            Mains) [ -n "$POWER_MAINS" ] || POWER_MAINS=$d ;;
            Battery)
                # peripherals (Bluetooth/HID) are Battery + scope=Device
                scope=""; [ -r "$d/scope" ] && read -r scope < "$d/scope" 2>/dev/null
                [ "$scope" = "Device" ] && continue
                [ -n "$POWER_BAT" ] || POWER_BAT=$d ;;
            USB) POWER_USB+=("$d") ;;
        esac
    done
}

# pwr_read <file> : value in $PWR_V ("?" when missing/unreadable)
pwr_read() {
    PWR_V="?"
    [ -r "$1" ] || return 0
    read -r PWR_V < "$1" 2>/dev/null || PWR_V="?"
    [ -n "$PWR_V" ] || PWR_V="?"
}

power_header() {
    local h="# power: ac=${POWER_MAINS##*/} bat=${POWER_BAT##*/}" i=0 d
    for d in "${POWER_USB[@]}"; do h+=" usb$i=${d##*/}"; i=$((i + 1)); done
    fsync_line "$FD_CURRENT_SEGMENT" "$h"
}

# Sets POWER_FIELDS to "ac=..|bat=..|cap=..|vbat_mv=..|pbat_mw=..|usbN=online,type|"
power_sample() {
    local ac="?" st="?" cap="?" v="?" p="?" i=0 d ut f=""
    if [ -n "$POWER_MAINS" ]; then pwr_read "$POWER_MAINS/online"; ac=$PWR_V; fi
    if [ -n "$POWER_BAT" ]; then
        pwr_read "$POWER_BAT/status"; st=$PWR_V
        pwr_read "$POWER_BAT/capacity"; cap=$PWR_V
        pwr_read "$POWER_BAT/voltage_now"; [[ "$PWR_V" =~ ^[0-9]+$ ]] && v=$((PWR_V / 1000))
        pwr_read "$POWER_BAT/power_now"; [[ "$PWR_V" =~ ^[0-9]+$ ]] && p=$((PWR_V / 1000))
    fi
    for d in "${POWER_USB[@]}"; do
        pwr_read "$d/online"; ut="?"
        f+="usb$i=$PWR_V,"
        if [ -r "$d/usb_type" ]; then
            read -r ut < "$d/usb_type" 2>/dev/null || ut=""
            [[ "$ut" =~ \[([A-Za-z0-9_]+)\] ]] && ut=${BASH_REMATCH[1]} || ut="?"
        fi
        f+="$ut|"; i=$((i + 1))
    done
    POWER_FIELDS="ac=$ac|bat=${st// /_}|cap=$cap|vbat_mv=$v|pbat_mw=$p|$f"
}

# One sample: roll the segment if due, write one metrics line.
fast_step() {
    local now
    now=$(ts_epoch)

    # Segment rollover
    if should_roll_segment "$SEGMENT"; then
        open_segment "$STREAM" "$SEGMENT"
        POWER_HEADER_DONE=0
    fi
    if [ "$POWER_HEADER_DONE" -eq 0 ]; then
        power_discover
        power_header
        POWER_HEADER_DONE=1
    fi
    power_sample

    # PSI (bash builtin, no subprocesses besides the command substitution)
    local psi_cpu psi_mem_some psi_mem_full psi_io
    psi_cpu=$(read_pressure /proc/pressure/cpu some)
    psi_mem_some=$(read_pressure /proc/pressure/memory some)
    psi_mem_full=$(read_pressure /proc/pressure/memory full)
    psi_io=$(read_pressure /proc/pressure/io some)

    # Load (single read, no awk)
    local l1 l5 l15
    read -r l1 l5 l15 _ < /proc/loadavg 2>/dev/null || { l1=0; l5=0; l15=0; }

    # Memory (single pass through /proc/meminfo, zero subprocesses)
    local mem_avail=0 swap_total=0 swap_free=0 swap_cached=0 cached=0 anon=0 sunreclaim=0
    local key val
    while IFS=':' read -r key val; do
        val=${val//[!0-9]/}
        val=${val:-0}
        case "$key" in
            MemAvailable) mem_avail=$((val / 1024)) ;;
            SwapTotal)    swap_total=$((val / 1024)) ;;
            SwapFree)     swap_free=$((val / 1024)) ;;
            SwapCached)   swap_cached=$((val / 1024)) ;;
            Cached)       cached=$((val / 1024)) ;;
            AnonPages)    anon=$((val / 1024)) ;;
            SUnreclaim)   sunreclaim=$((val / 1024)) ;;
        esac
    done < /proc/meminfo 2>/dev/null

    # OOM kills since the previous sample (LAST_OOM is seeded before the
    # first iteration, so boot-time kills are not reported as a delta)
    local cur_oom oom_delta
    cur_oom=$(read_oom_kill)
    oom_delta=$((cur_oom - LAST_OOM))
    [ "$oom_delta" -lt 0 ] && oom_delta=0
    LAST_OOM=$cur_oom

    # Temps
    local cpu_temp gpu_temp nvme_temp
    cpu_temp=$(read_temp "${FD_CPU_HWMON_PATH}/temp1_input")
    gpu_temp=$(read_temp "${FD_AMDGPU_HWMON_PATH}/temp1_input")
    nvme_temp=$(read_temp "${FD_NVME_HWMON_PATH}/temp1_input")

    # Top-3 processes by RSS
    local top_procs
    top_procs=$(top3_by_rss)

    # Running / blocked counts (single ps call, counted in bash: no awk)
    local r_count=0 d_count=0 pstate
    while read -r pstate; do
        case "$pstate" in
            R*) r_count=$((r_count + 1)) ;;
            D*) d_count=$((d_count + 1)) ;;
        esac
    done < <(ps -eo state= 2>/dev/null)

    # Display server (cached PID to avoid pgrep every cycle)
    local xorg_pid xorg_info xrss xcpu xetime xorg_up
    if [ -n "$CACHED_XORG_PID" ] && kill -0 "$CACHED_XORG_PID" 2>/dev/null; then
        xorg_pid="$CACHED_XORG_PID"
    else
        xorg_pid=$(pgrep -x Xorg 2>/dev/null || echo "")
        CACHED_XORG_PID="$xorg_pid"
    fi
    if [ -n "$xorg_pid" ]; then
        xorg_info=$(proc_info "$xorg_pid" "rss,pcpu,etime" 2>/dev/null || echo "0 0 0")
        read -r xrss xcpu xetime <<< "$xorg_info"
        xorg_up="1"
    else
        xorg_up="0"
        xrss=0; xcpu=0; xetime="0"
    fi

    # Sessions
    local session_count=0 _sess
    while read -r _sess; do
        [ -n "$_sess" ] && session_count=$((session_count + 1))
    done < <(loginctl list-sessions --no-legend 2>/dev/null)

    local line
    line="$now|psic=$psi_cpu|psim=$psi_mem_some|psimf=$psi_mem_full|psii=$psi_io|"
    line+="l1=$l1|l5=$l5|l15=$l15|"
    line+="mavail=$mem_avail|swapt=$swap_total|swapf=$swap_free|swapc=$swap_cached|cache=$cached|anon=$anon|sunrec=$sunreclaim|oomd=$oom_delta|"
    line+="ctemp=$cpu_temp|gtemp=$gpu_temp|ntemp=$nvme_temp|"
    line+="rprocs=$r_count|dprocs=$d_count|"
    line+="xorg=$xorg_up|xpss=$xrss|xpcpu=$xcpu|xetime=$xetime|nsess=$session_count|"
    line+="$POWER_FIELDS"
    line+="top3=$top_procs"

    fsync_line "$FD_CURRENT_SEGMENT" "$line"

    COUNTER=$((COUNTER + 1))
    if [ $((COUNTER % 24)) -eq 0 ]; then
        prune_async "$STREAM"
    fi
}

main() {
    # fd_resolve_hwmons needs no lock; run after the guard like before
    flock_instance_guard "$FD_PID_DIR/freeze-diag-$STREAM.lock"
    # Resolve hwmon paths by chip name (hwmonN numbering varies per boot)
    fd_resolve_hwmons
    write_pidfile "$PIDFILE"
    install_collector_traps "$STREAM" "$PIDFILE"

    open_segment "$STREAM" "$SEGMENT"
    LAST_OOM=$(read_oom_kill)
    while true; do
        fast_step 200>&-
        fd_sleep "$INTERVAL"
    done
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
    main "$@"
fi
