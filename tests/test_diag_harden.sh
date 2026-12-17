#!/bin/bash
# Tests for diag-harden.sh — they source and run the REAL script.
# Every system path is redirected into the per-test temp dir and privileged
# operations go through a mock (FD_SUDO), so nothing outside it is touched.
source "$(dirname "$0")/test_runner.sh"

HARDEN_SCRIPT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/diag-harden.sh"

# Mock privileged runner: sysctl -w writes into the fake /proc/sys; others run
# directly (they only ever target temp paths).
mock_root() {
    echo "$*" >> "$H_DIR/root_calls"
    if [ "$1" = "sysctl" ] && [ "$2" = "-w" ]; then
        local kv="$3" key val
        key="${kv%%=*}"; val="${kv#*=}"
        [ -e "$FD_PROC_SYS/${key//.//}" ] || return 255
        echo "$val" > "$FD_PROC_SYS/${key//.//}"
        return 0
    fi
    "$@"
}
mock_systemctl() { echo "systemctl $*" >> "$H_DIR/systemctl_calls"; return 0; }

# Sets up the sandbox and sources the real script.
setup_harden() {
    H_DIR="$TEST_DIR/h"
    mkdir -p "$H_DIR/etc" "$H_DIR/sys/kernel" "$H_DIR/sysd"
    export FD_GRUB_FILE="$H_DIR/etc/grub"
    export FD_SYSCTL_FILE="$H_DIR/sysd/99-zz-freeze-diag.conf"
    export FD_SYSCTL_FILE_LEGACY="$H_DIR/sysd/99-freeze.conf"
    export FD_SYSCTL_CONF="$H_DIR/sysctl.conf"
    export FD_PROC_SYS="$H_DIR/sys"
    export FD_PROC_CMDLINE="$H_DIR/cmdline"
    export FD_BOOST_PATH="$H_DIR/boost"
    export FD_BOOST_UNIT="$H_DIR/disable-cpu-boost.service"
    export FD_BOOST_STATE="$H_DIR/state/cpu-boost.prior"
    export FD_SUDO=mock_root
    export FD_SYSTEMCTL=mock_systemctl
    local k
    for k in softlockup_panic hardlockup_panic hung_task_panic panic_on_oops panic_on_warn panic; do
        echo 0 > "$FD_PROC_SYS/kernel/$k"
    done
    echo "quiet" > "$FD_PROC_CMDLINE"
    source "$HARDEN_SCRIPT"
}

write_grub() {
    printf '%s\n' "$@" > "$FD_GRUB_FILE"
}

strip_ansi() { sed 's/\x1b\[[0-9;]*m//g'; }

# ── source guard / safety ────────────────────────────────────────

test_sourcing_does_not_run_main() {
    test_start "sourcing diag-harden.sh does not execute anything"
    setup_harden
    assert_empty "$(cat "$H_DIR/root_calls" 2>/dev/null)" "no privileged call on source"
    test_end
}

test_unknown_option_exits_1() {
    test_start "unknown option prints usage and exits 1"
    setup_harden
    local rc=0 out
    out=$(bash "$HARDEN_SCRIPT" --bogus 2>&1) || rc=$?
    assert_eq 1 "$rc" || { test_end; return 1; }
    assert_contains "$out" "Usage:"
    test_end
}

test_help() {
    test_start "--help shows modes"
    setup_harden
    local out
    out=$(bash "$HARDEN_SCRIPT" --help 2>&1)
    assert_contains "$out" "--fix-all" || { test_end; return 1; }
    assert_contains "$out" "--relax-panic"
    test_end
}

# ── GRUB parsing ─────────────────────────────────────────────────

test_parse_quoted_values_and_comments() {
    test_start "read_grub_cmdline handles double/single quotes and comments"
    setup_harden
    write_grub 'GRUB_CMDLINE_LINUX_DEFAULT='"'"'quiet splash'"'"'  # keep me' \
               'GRUB_CMDLINE_LINUX="resume=/dev/nvme0n1p3 a&b"  # note'
    assert_eq "quiet splash" "$(read_grub_cmdline DEFAULT)" || { test_end; return 1; }
    assert_eq "resume=/dev/nvme0n1p3 a&b" "$(read_grub_cmdline LINUX)"
    test_end
}

test_parse_escaped_quotes_preserved() {
    test_start "read_grub_cmdline keeps escaped quotes inside the value"
    setup_harden
    write_grub 'GRUB_CMDLINE_LINUX="acpi_osi=\"Windows 2020\" quiet"'
    assert_contains "$(read_grub_cmdline LINUX)" 'acpi_osi=\"Windows'
    test_end
}

test_parse_commented_out_ignored() {
    test_start "commented-out assignments are ignored"
    setup_harden
    write_grub '#GRUB_CMDLINE_LINUX_DEFAULT="old"' 'GRUB_CMDLINE_LINUX_DEFAULT="new"'
    assert_eq "new" "$(read_grub_cmdline DEFAULT)"
    test_end
}

test_parse_self_reference() {
    test_start "self-referencing assignment resolves to the combined value"
    setup_harden
    write_grub 'GRUB_CMDLINE_LINUX_DEFAULT="quiet"' 'GRUB_CMDLINE_LINUX_DEFAULT="$GRUB_CMDLINE_LINUX_DEFAULT splash"'
    assert_eq "quiet splash" "$(read_grub_cmdline DEFAULT)"
    test_end
}

test_effective_value_last_wins() {
    test_start "grub_effective_value: DEFAULT (emitted later) beats LINUX"
    setup_harden
    write_grub 'GRUB_CMDLINE_LINUX="panic=0"' 'GRUB_CMDLINE_LINUX_DEFAULT="panic=10"'
    grub_load
    local r
    r=$(grub_effective_value panic)
    assert_eq "10|GRUB_CMDLINE_LINUX_DEFAULT" "$r"
    test_end
}

# ── GRUB editing ─────────────────────────────────────────────────

test_add_params_appends_and_keeps_rest_and_comment() {
    test_start "add_grub_params appends, keeping quote style and trailing comment"
    setup_harden
    write_grub "GRUB_DEFAULT=0" "GRUB_CMDLINE_LINUX_DEFAULT='quiet splash resume=/dev/nvme0n1p3 a&b'  # mine" 'GRUB_CMDLINE_LINUX=""'
    add_grub_params DEFAULT "test" "amdgpu.gpu_recovery=1" >/dev/null
    local content
    content=$(cat "$FD_GRUB_FILE")
    assert_contains "$content" "GRUB_CMDLINE_LINUX_DEFAULT='quiet splash resume=/dev/nvme0n1p3 a&b amdgpu.gpu_recovery=1'  # mine" || { test_end; return 1; }
    assert_contains "$content" "GRUB_DEFAULT=0" || { test_end; return 1; }
    assert_eq true "$GRUB_UPDATED"
    test_end
}

test_add_params_missing_variable_is_created() {
    test_start "add_grub_params creates a missing GRUB_CMDLINE_LINUX_DEFAULT line"
    setup_harden
    write_grub 'GRUB_CMDLINE_LINUX="rhgb quiet"'
    add_grub_params DEFAULT "test" "amdgpu.gpu_recovery=1" >/dev/null
    assert_contains "$(cat "$FD_GRUB_FILE")" 'GRUB_CMDLINE_LINUX_DEFAULT="amdgpu.gpu_recovery=1"' || { test_end; return 1; }
    assert_contains "$(cat "$FD_GRUB_FILE")" 'GRUB_CMDLINE_LINUX="rhgb quiet"'
    test_end
}

test_add_params_commented_only_variable() {
    test_start "add_grub_params appends when the variable is only commented out"
    setup_harden
    write_grub '#GRUB_CMDLINE_LINUX_DEFAULT="x"'
    add_grub_params DEFAULT "test" "nvme_core.default_ps_max_latency_us=0" >/dev/null
    assert_eq 'nvme_core.default_ps_max_latency_us=0' "$(read_grub_cmdline DEFAULT)"
    test_end
}

test_add_params_replaces_conflicting_in_both_vars() {
    test_start "add_grub_params replaces a conflicting value in both variables"
    setup_harden
    write_grub 'GRUB_CMDLINE_LINUX="panic=0 quiet"' 'GRUB_CMDLINE_LINUX_DEFAULT="splash panic=5"'
    add_grub_params LINUX "test" "panic=10" >/dev/null
    grub_load
    assert_eq "10|GRUB_CMDLINE_LINUX" "$(grub_effective_value panic)" || { test_end; return 1; }
    assert_eq "1" "$(grep -o 'panic=' "$FD_GRUB_FILE" | wc -l | tr -d ' ')" "exactly one panic= remains"
    assert_contains "$(cat "$FD_GRUB_FILE")" 'GRUB_CMDLINE_LINUX_DEFAULT="splash"'
    test_end
}

test_add_params_idempotent() {
    test_start "add_grub_params twice: no duplicate, no second backup"
    setup_harden
    write_grub 'GRUB_CMDLINE_LINUX_DEFAULT="quiet"'
    add_grub_params DEFAULT "t" "amdgpu.gpu_recovery=1" >/dev/null
    local before
    before=$(cat "$FD_GRUB_FILE")
    GRUB_UPDATED=false
    add_grub_params DEFAULT "t" "amdgpu.gpu_recovery=1" >/dev/null
    assert_eq "$before" "$(cat "$FD_GRUB_FILE")" || { test_end; return 1; }
    assert_eq false "$GRUB_UPDATED" "no change reported"
    test_end
}

test_add_params_special_characters_survive() {
    test_start "values with / & and quotes are written byte-for-byte"
    setup_harden
    write_grub 'GRUB_CMDLINE_LINUX_DEFAULT="resume=/dev/nvme0n1p3 foo=a&b acpi_osi=\"Windows 2020\""'
    add_grub_params DEFAULT "t" "panic=10" >/dev/null
    assert_contains "$(cat "$FD_GRUB_FILE")" 'GRUB_CMDLINE_LINUX_DEFAULT="resume=/dev/nvme0n1p3 foo=a&b acpi_osi=\"Windows 2020\" panic=10"'
    test_end
}

test_add_params_self_reference_line() {
    test_start "a self-referencing last line is extended, not corrupted"
    setup_harden
    write_grub 'GRUB_CMDLINE_LINUX_DEFAULT="quiet"' 'GRUB_CMDLINE_LINUX_DEFAULT="$GRUB_CMDLINE_LINUX_DEFAULT splash"'
    add_grub_params DEFAULT "t" "amdgpu.gpu_recovery=1" >/dev/null
    assert_eq "quiet splash amdgpu.gpu_recovery=1" "$(read_grub_cmdline DEFAULT)"
    test_end
}

test_add_params_backup_and_atomic_write() {
    test_start "a timestamped backup is made and no staging file is left"
    setup_harden
    write_grub 'GRUB_CMDLINE_LINUX_DEFAULT="quiet"'
    local orig
    orig=$(cat "$FD_GRUB_FILE")
    add_grub_params DEFAULT "t" "amdgpu.gpu_recovery=1" >/dev/null
    local b
    b=$(ls "$H_DIR/etc"/grub.freeze-diag.2* 2>/dev/null | head -1)
    assert_not_empty "$b" "backup exists" || { test_end; return 1; }
    assert_eq "$orig" "$(cat "$b")" "backup holds the original" || { test_end; return 1; }
    assert_empty "$(ls "$H_DIR/etc" | grep 'new\.' || true)" "no staging leftovers"
    test_end
}

test_add_params_no_grub_file() {
    test_start "without /etc/default/grub: warn, record manual params, no crash"
    setup_harden
    GRUB_MANUAL=()
    local out
    out=$(add_grub_params DEFAULT "t" "amdgpu.gpu_recovery=1" 2>&1 | strip_ansi)
    assert_contains "$out" "not found" || { test_end; return 1; }
    add_grub_params DEFAULT "t" "amdgpu.gpu_recovery=1" >/dev/null 2>&1
    assert_eq "amdgpu.gpu_recovery=1" "${GRUB_MANUAL[0]}"
    test_end
}

test_add_params_unsafe_token_refused() {
    test_start "unsafe parameter text is refused"
    setup_harden
    write_grub 'GRUB_CMDLINE_LINUX_DEFAULT="quiet"'
    local rc=0
    add_grub_params DEFAULT "t" 'x="$(evil)"' >/dev/null 2>&1 || rc=$?
    assert_eq 1 "$rc" || { test_end; return 1; }
    assert_eq 'GRUB_CMDLINE_LINUX_DEFAULT="quiet"' "$(cat "$FD_GRUB_FILE")"
    test_end
}

# ── apply_* wiring ───────────────────────────────────────────────

test_amdgpu_recovery_applies() {
    test_start "apply_amdgpu_recovery sets both params (even when var was missing)"
    setup_harden
    write_grub 'GRUB_CMDLINE_LINUX="rhgb quiet"'
    apply_amdgpu_recovery >/dev/null
    grub_load
    assert_eq "10000|GRUB_CMDLINE_LINUX_DEFAULT" "$(grub_effective_value amdgpu.lockup_timeout)" || { test_end; return 1; }
    assert_eq "1|GRUB_CMDLINE_LINUX_DEFAULT" "$(grub_effective_value amdgpu.gpu_recovery)"
    test_end
}

test_cstates_replaces_different_value() {
    test_start "apply_disable_deep_cstates replaces processor.max_cstate=9, keeps idle once"
    setup_harden
    write_grub 'GRUB_CMDLINE_LINUX_DEFAULT="processor.max_cstate=9 idle=nomwait"'
    apply_disable_deep_cstates >/dev/null
    grub_load
    assert_eq "1|GRUB_CMDLINE_LINUX" "$(grub_effective_value processor.max_cstate)" || { test_end; return 1; }
    assert_eq "1" "$(grep -o "idle=nomwait" "$FD_GRUB_FILE" | wc -l | tr -d " ")" "idle=nomwait not duplicated" || { test_end; return 1; }
    assert_eq "nomwait|GRUB_CMDLINE_LINUX_DEFAULT" "$(grub_effective_value idle)"
    test_end
}

test_cstates_skip_when_present_in_default() {
    test_start "deep-cstates is a no-op when DEFAULT already has both exact params"
    setup_harden
    write_grub 'GRUB_CMDLINE_LINUX_DEFAULT="processor.max_cstate=1 idle=nomwait"'
    GRUB_UPDATED=false
    apply_disable_deep_cstates >/dev/null
    assert_eq false "$GRUB_UPDATED"
    assert_empty "$(ls "$H_DIR/etc" | grep freeze-diag || true)" "no backup for a no-op"
    test_end
}

test_iommu_strict() {
    test_start "apply_iommu_strict adds iommu.strict=1"
    setup_harden
    write_grub 'GRUB_CMDLINE_LINUX="quiet"'
    apply_iommu_strict >/dev/null
    assert_contains "$(read_grub_cmdline LINUX)" "iommu.strict=1"
    test_end
}

# ── sysctl ───────────────────────────────────────────────────────

test_panic_on_lockup_sets_runtime_and_reboot_delay() {
    test_start "--panic-on-lockup sets runtime values incl. kernel.panic=10 and persists them"
    setup_harden
    write_grub 'GRUB_CMDLINE_LINUX=""'
    apply_panic_on_lockup >/dev/null
    local k
    for k in softlockup_panic hardlockup_panic hung_task_panic panic_on_oops; do
        assert_eq 1 "$(cat "$FD_PROC_SYS/kernel/$k")" "$k live" || { test_end; return 1; }
    done
    assert_eq 10 "$(cat "$FD_PROC_SYS/kernel/panic")" "kernel.panic live" || { test_end; return 1; }
    local f
    f=$(cat "$FD_SYSCTL_FILE")
    assert_contains "$f" "kernel.panic=10" || { test_end; return 1; }
    assert_contains "$f" "kernel.softlockup_panic=1" || { test_end; return 1; }
    assert_contains "$(read_grub_cmdline LINUX)" "panic=10"
    test_end
}

test_missing_sysctl_key_skipped_not_fatal() {
    test_start "a sysctl key missing on this kernel is skipped, the rest still applies"
    setup_harden
    write_grub 'GRUB_CMDLINE_LINUX=""'
    rm -f "$FD_PROC_SYS/kernel/hung_task_panic"
    local out
    out=$(apply_panic_on_lockup 2>&1 | strip_ansi)
    assert_contains "$out" "kernel.hung_task_panic is not available" || { test_end; return 1; }
    assert_eq 1 "$(cat "$FD_PROC_SYS/kernel/panic_on_oops")" "later keys still applied" || { test_end; return 1; }
    assert_not_contains "$(cat "$FD_SYSCTL_FILE")" "hung_task_panic" "unavailable key not persisted" || { test_end; return 1; }
    assert_contains "$(read_grub_cmdline LINUX)" "panic=10" "GRUB step still reached"
    test_end
}

test_failed_sysctl_write_not_persisted() {
    test_start "a sysctl write that does not take effect is not persisted"
    setup_harden
    mock_root() { return 0; }    # claims success but changes nothing
    SYSCTL_ENTRIES=()
    set_sysctl_key kernel.panic 10 "x" >/dev/null 2>&1
    assert_eq 0 "${#SYSCTL_ENTRIES[@]}"
    test_end
}

test_sysctl_file_rewritten_not_appended() {
    test_start "persist file is rewritten whole (no growth across toggles)"
    setup_harden
    write_grub 'GRUB_CMDLINE_LINUX=""'
    apply_panic_on_lockup >/dev/null
    apply_relax_panic >/dev/null
    apply_panic_on_lockup >/dev/null
    apply_relax_panic >/dev/null
    local n
    n=$(grep -c '^kernel\.softlockup_panic' "$FD_SYSCTL_FILE")
    assert_eq 1 "$n" "single entry per key" || { test_end; return 1; }
    assert_contains "$(cat "$FD_SYSCTL_FILE")" "kernel.softlockup_panic=0"
    test_end
}

test_relax_panic_reverses_runtime_and_file() {
    test_start "--relax-panic reverses live values and the persisted file"
    setup_harden
    write_grub 'GRUB_CMDLINE_LINUX=""'
    apply_panic_on_lockup >/dev/null
    apply_relax_panic >/dev/null
    local k
    for k in softlockup_panic hardlockup_panic hung_task_panic panic_on_oops; do
        assert_eq 0 "$(cat "$FD_PROC_SYS/kernel/$k")" "$k live" || { test_end; return 1; }
    done
    assert_not_contains "$(cat "$FD_SYSCTL_FILE")" "softlockup_panic=1" || { test_end; return 1; }
    assert_contains "$(cat "$FD_SYSCTL_FILE")" "kernel.panic_on_oops=0" || { test_end; return 1; }
    assert_contains "$(cat "$FD_SYSCTL_FILE")" "kernel.panic_on_warn=0"
    test_end
}

test_relax_handles_spaced_user_edited_file() {
    test_start "--relax-panic also fixes a user-edited 'key = value' file"
    setup_harden
    printf 'kernel.softlockup_panic = 1\nkernel.panic_on_oops = 1\n' > "$FD_SYSCTL_FILE"
    echo 1 > "$FD_PROC_SYS/kernel/softlockup_panic"
    apply_relax_panic >/dev/null
    local c
    c=$(cat "$FD_SYSCTL_FILE")
    assert_contains "$c" "kernel.softlockup_panic=0" || { test_end; return 1; }
    assert_not_contains "$c" "= 1"
    test_end
}

test_legacy_sysctl_file_migrated() {
    test_start "entries of the legacy 99-freeze.conf are migrated and the file removed"
    setup_harden
    printf 'kernel.panic_on_oops=1\n' > "$FD_SYSCTL_FILE_LEGACY"
    SYSCTL_ENTRIES=("kernel.softlockup_panic=1")
    install_sysctl_file >/dev/null
    assert_contains "$(cat "$FD_SYSCTL_FILE")" "kernel.panic_on_oops=1" || { test_end; return 1; }
    assert_contains "$(cat "$FD_SYSCTL_FILE")" "kernel.softlockup_panic=1" || { test_end; return 1; }
    [ ! -e "$FD_SYSCTL_FILE_LEGACY" ]
    test_end
}

test_sysctl_conf_conflict_warned() {
    test_start "a conflicting /etc/sysctl.conf entry is reported"
    setup_harden
    echo "kernel.panic_on_oops = 0" > "$FD_SYSCTL_CONF"
    SYSCTL_ENTRIES=("kernel.panic_on_oops=1")
    local out
    out=$(install_sysctl_file 2>&1 | strip_ansi)
    assert_contains "$out" "overrides"
    test_end
}

# ── CPU boost ────────────────────────────────────────────────────

test_boost_disable_enable_restores_prior_one() {
    test_start "disable then enable cpu boost restores boost=1"
    setup_harden
    echo 1 > "$FD_BOOST_PATH"
    apply_disable_cpu_boost >/dev/null
    assert_eq 0 "$(cat "$FD_BOOST_PATH")" || { test_end; return 1; }
    [ -f "$FD_BOOST_UNIT" ] || { echo "unit missing" >&2; test_end; return 1; }
    assert_contains "$(cat "$FD_BOOST_UNIT")" "echo 0 > $FD_BOOST_PATH" || { test_end; return 1; }
    apply_enable_cpu_boost >/dev/null
    assert_eq 1 "$(cat "$FD_BOOST_PATH")" || { test_end; return 1; }
    [ ! -e "$FD_BOOST_UNIT" ] && [ ! -e "$FD_BOOST_STATE" ]
    test_end
}

test_boost_enable_restores_prior_zero() {
    test_start "enable-cpu-boost leaves boost off when it was off before (true inverse)"
    setup_harden
    echo 0 > "$FD_BOOST_PATH"
    apply_disable_cpu_boost >/dev/null
    apply_disable_cpu_boost >/dev/null     # second run must not overwrite the record
    apply_enable_cpu_boost >/dev/null
    assert_eq 0 "$(cat "$FD_BOOST_PATH")"
    test_end
}

test_boost_missing_path() {
    test_start "disable-cpu-boost without the sysfs knob returns an error"
    setup_harden
    rm -f "$FD_BOOST_PATH"
    local rc=0
    apply_disable_cpu_boost >/dev/null 2>&1 || rc=$?
    assert_eq 1 "$rc"
    test_end
}

# ── status / dry-run ─────────────────────────────────────────────

test_status_reports_last_occurrence() {
    test_start "--status reports the last occurrence (value the kernel honours)"
    setup_harden
    write_grub 'GRUB_CMDLINE_LINUX="amdgpu.gpu_recovery=0"' 'GRUB_CMDLINE_LINUX_DEFAULT="amdgpu.gpu_recovery=1"'
    local out
    out=$(show_status 2>&1 | strip_ansi)
    assert_contains "$out" "amdgpu.gpu_recovery=1 (GRUB_CMDLINE_LINUX_DEFAULT"
    test_end
}

test_status_flags_inactive_tokens_individually() {
    test_start "--status flags GRUB params missing from /proc/cmdline per token"
    setup_harden
    write_grub 'GRUB_CMDLINE_LINUX_DEFAULT="amdgpu.gpu_recovery=1 iommu.strict=1"'
    echo "quiet amdgpu.gpu_recovery=1" > "$FD_PROC_CMDLINE"
    local out
    out=$(show_status 2>&1 | strip_ansi)
    assert_contains "$out" "NOT active this boot" || { test_end; return 1; }
    assert_not_contains "$out" "NOT active this boot: amdgpu.gpu_recovery=1"
    test_end
}

test_dry_run_changes_nothing() {
    test_start "--dry-run makes no change and reports replacements"
    setup_harden
    write_grub 'GRUB_CMDLINE_LINUX="processor.max_cstate=9"'
    local before out
    before=$(cat "$FD_GRUB_FILE")
    out=$(dry_run 2>&1 | strip_ansi)
    assert_eq "$before" "$(cat "$FD_GRUB_FILE")" || { test_end; return 1; }
    assert_contains "$out" "processor.max_cstate=9 would be replaced by processor.max_cstate=1" || { test_end; return 1; }
    assert_empty "$(cat "$H_DIR/root_calls" 2>/dev/null)" "no privileged calls"
    test_end
}

# ── end to end through the CLI (sandboxed) ───────────────────────

test_cli_fix_all_end_to_end() {
    test_start "bash diag-harden.sh --fix-all end to end, twice (idempotent)"
    setup_harden
    write_grub "GRUB_CMDLINE_LINUX_DEFAULT='quiet resume=/dev/x a&b panic=0'" 'GRUB_CMDLINE_LINUX="processor.max_cstate=9"'
    # The child re-sources everything from env; FD_SUDO must be a real command
    cat > "$H_DIR/fake_sudo" <<'FAKE'
#!/bin/bash
if [ "$1" = "sysctl" ] && [ "$2" = "-w" ]; then
    kv="$3"; key="${kv%%=*}"; val="${kv#*=}"
    [ -e "$FD_PROC_SYS/${key//.//}" ] || exit 255
    echo "$val" > "$FD_PROC_SYS/${key//.//}"; exit 0
fi
exec "$@"
FAKE
    chmod +x "$H_DIR/fake_sudo"
    export FD_SUDO="$H_DIR/fake_sudo" FD_SYSTEMCTL=true
    bash "$HARDEN_SCRIPT" --fix-all < /dev/null >/dev/null 2>&1 || { echo "first run failed" >&2; test_end; return 1; }
    local first
    first=$(cat "$FD_GRUB_FILE")
    bash "$HARDEN_SCRIPT" --fix-all < /dev/null >/dev/null 2>&1 || { echo "second run failed" >&2; test_end; return 1; }
    assert_eq "$first" "$(cat "$FD_GRUB_FILE")" "second run changes nothing" || { test_end; return 1; }
    assert_contains "$first" "a&b" || { test_end; return 1; }
    assert_contains "$first" "amdgpu.gpu_recovery=1" || { test_end; return 1; }
    assert_contains "$first" "panic=10" || { test_end; return 1; }
    assert_not_contains "$first" "panic=0" || { test_end; return 1; }
    assert_eq 10 "$(cat "$FD_PROC_SYS/kernel/panic")"
    test_end
}

# ── drop-ins, backups, dry-run persistence (final review) ────────

test_dropin_override_is_detected_and_not_edited() {
    test_start "a grub.d drop-in assigning the variable without self-reference is warned about"
    setup_harden
    write_grub 'GRUB_CMDLINE_LINUX_DEFAULT="quiet"'
    mkdir -p "$FD_GRUB_FILE.d"
    echo 'GRUB_CMDLINE_LINUX_DEFAULT="console=ttyS0"' > "$FD_GRUB_FILE.d/50-cloud.cfg"
    local before dropin out rc=0
    before=$(cat "$FD_GRUB_FILE"); dropin=$(cat "$FD_GRUB_FILE.d/50-cloud.cfg")
    out=$(add_grub_params DEFAULT "t" "amdgpu.gpu_recovery=1" 2>&1 | strip_ansi) || rc=$?
    assert_contains "$out" "50-cloud.cfg assigns GRUB_CMDLINE_LINUX_DEFAULT" || { test_end; return 1; }
    assert_eq "$before" "$(cat "$FD_GRUB_FILE")" "main file untouched when the result would not be effective" || { test_end; return 1; }
    assert_eq "$dropin" "$(cat "$FD_GRUB_FILE.d/50-cloud.cfg")" "drop-in never edited"
    test_end
}

test_dropin_append_is_part_of_effective_value() {
    test_start "a self-referencing drop-in is included in the effective cmdline"
    setup_harden
    write_grub 'GRUB_CMDLINE_LINUX_DEFAULT="quiet"'
    mkdir -p "$FD_GRUB_FILE.d"
    echo 'GRUB_CMDLINE_LINUX_DEFAULT="$GRUB_CMDLINE_LINUX_DEFAULT crashkernel=256M"' > "$FD_GRUB_FILE.d/kdump.cfg"
    grub_load
    assert_eq "quiet crashkernel=256M" "$(grub_effective GRUB_CMDLINE_LINUX_DEFAULT)" || { test_end; return 1; }
    local out
    out=$(grub_dropin_warnings 2>&1)
    assert_empty "$out" "append drop-ins need no warning"
    test_end
}

test_backups_never_overwrite() {
    test_start "two edits in the same second keep both backups, the first pristine"
    setup_harden
    write_grub 'GRUB_CMDLINE_LINUX_DEFAULT="quiet"'
    local orig
    orig=$(cat "$FD_GRUB_FILE")
    add_grub_params DEFAULT "t" "amdgpu.gpu_recovery=1" >/dev/null
    GRUB_BACKUP_DONE=false
    add_grub_params DEFAULT "t" "processor.max_cstate=1" >/dev/null
    local n first
    n=$(ls "$H_DIR/etc"/grub.freeze-diag.* | wc -l)
    assert_eq 2 "$n" "two distinct backups" || { test_end; return 1; }
    first=$(ls "$H_DIR/etc"/grub.freeze-diag.* | sort | head -1)
    assert_eq "$orig" "$(cat "$first")" "oldest backup is the original"
    test_end
}

test_dry_run_requires_persisted_sysctl() {
    test_start "--dry-run says fully hardened only when the sysctl file is persisted too"
    setup_harden
    write_grub 'GRUB_CMDLINE_LINUX_DEFAULT="amdgpu.lockup_timeout=10000 amdgpu.gpu_recovery=1 processor.max_cstate=1 idle=nomwait nvme_core.default_ps_max_latency_us=0 panic=10"'
    local k
    for k in softlockup_panic hardlockup_panic hung_task_panic panic_on_oops; do echo 1 > "$FD_PROC_SYS/kernel/$k"; done
    echo 10 > "$FD_PROC_SYS/kernel/panic"
    local out
    out=$(dry_run 2>&1 | strip_ansi)
    assert_not_contains "$out" "already fully hardened" || { test_end; return 1; }
    assert_contains "$out" "not persisted" || { test_end; return 1; }
    printf '%s\n' kernel.softlockup_panic=1 kernel.hardlockup_panic=1 kernel.hung_task_panic=1 kernel.panic_on_oops=1 kernel.panic=10 > "$FD_SYSCTL_FILE"
    out=$(dry_run 2>&1 | strip_ansi)
    assert_contains "$out" "already fully hardened"
    test_end
}

run_tests "$0"
