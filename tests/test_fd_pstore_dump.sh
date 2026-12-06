#!/bin/bash
# Hermetic tests for bin/fd-pstore-dump.
#
# The helper is run for real, unprivileged, through its test seam
# (FD_PSTORE_TEST=1, honoured only when EUID != 0): the pstore source dirs and
# the privilege-drop binary (setpriv) are replaced by a fake directory and a
# recording mock. No sudo, no root, no real /sys/fs/pstore access.
source "$(dirname "$0")/test_runner.sh"

HELPER="$(cd "$(dirname "$0")/.." && pwd)/bin/fd-pstore-dump"

# Mock setpriv: logs its argv, drops its own options (up to "--") and execs
# the rest as the current (unprivileged) user.
make_mock_setpriv() {
    local mock="$TEST_DIR/mock_setpriv"
    cat > "$mock" <<MOCK
#!/bin/bash
printf '%s\n' "\$*" >> "$TEST_DIR/setpriv.log"
while [ "\$#" -gt 0 ] && [ "\$1" != "--" ]; do shift; done
shift
exec "\$@"
MOCK
    chmod +x "$mock"
    echo "$mock"
}

# run_helper SRCS(colon-separated) ARGS...   -> sets output, rc
run_helper() {
    local srcs="$1"; shift
    local mock; mock="$(make_mock_setpriv)"
    rc=0
    output=$(FD_PSTORE_TEST=1 FD_PSTORE_SRCS="$srcs" FD_PSTORE_SETPRIV="$mock" \
        SUDO_UID="${T_SUDO_UID-$(id -u)}" SUDO_GID="${T_SUDO_GID-$(id -g)}" \
        bash "$HELPER" "$@" 2>&1) || rc=$?
}

# Label the helper derives for a source dir.
src_label() { echo "$(basename "$(dirname "$1")")-$(basename "$1")"; }

test_no_args() {
    test_start "exits 1 with no arguments"
    run_helper ""
    assert_eq 1 "$rc" "exit 1" || { test_end; return 1; }
    assert_contains "$output" "usage:" || { test_end; return 1; }
    test_end
}

test_two_args() {
    test_start "exits 1 with more than one argument"
    run_helper "" "$TEST_DIR" "$TEST_DIR"
    assert_eq 1 "$rc" "exit 1" || { test_end; return 1; }
    assert_contains "$output" "usage:" || { test_end; return 1; }
    test_end
}

test_not_root_without_test_seam() {
    test_start "non-root without test seam refuses, ignoring env overrides"
    local d="$TEST_DIR/d1"; mkdir -p "$d"
    local out rc=0
    out=$(FD_PSTORE_SRCS="/etc" FD_PSTORE_SETPRIV=/bin/true SUDO_UID="$(id -u)" SUDO_GID="$(id -g)" \
        bash "$HELPER" "$d" 2>&1) || rc=$?
    assert_eq 1 "$rc" "exit 1" || { test_end; return 1; }
    assert_contains "$out" "must run as root" || { test_end; return 1; }
    test_end
}

test_overrides_only_in_nonroot_branch() {
    test_start "env overrides are confined to the non-root test branch"
    # Every FD_PSTORE_* reference must sit inside the 'elif' test branch
    # (between it and the following 'fi'), unreachable when EUID==0.
    local outside
    outside=$(awk '
        /^elif \[ "\$\{FD_PSTORE_TEST/ {in_t=1; next}
        /^fi/ {in_t=0}
        /FD_PSTORE_/ && !in_t && !/^#/ {print}
    ' "$HELPER")
    assert_empty "$outside" "no FD_PSTORE_* use outside test branch" || { test_end; return 1; }
    test_end
}

test_no_sudo_uid() {
    test_start "refuses when SUDO_UID is unset"
    local d="$TEST_DIR/d2"; mkdir -p "$d"
    T_SUDO_UID="" run_helper "" "$d"
    assert_eq 1 "$rc" "exit 1" || { test_end; return 1; }
    assert_contains "$output" "refusing without SUDO_UID" || { test_end; return 1; }
    test_end
}

test_sudo_uid_zero() {
    test_start "refuses when SUDO_UID is 0"
    local d="$TEST_DIR/d3"; mkdir -p "$d"
    T_SUDO_UID=0 run_helper "" "$d"
    assert_eq 1 "$rc" "exit 1" || { test_end; return 1; }
    assert_contains "$output" "refusing without SUDO_UID" || { test_end; return 1; }
    test_end
}

test_no_sudo_gid() {
    test_start "refuses when SUDO_GID is unset"
    local d="$TEST_DIR/d4"; mkdir -p "$d"
    T_SUDO_GID="" run_helper "" "$d"
    assert_eq 1 "$rc" "exit 1" || { test_end; return 1; }
    assert_contains "$output" "SUDO_GID" || { test_end; return 1; }
    test_end
}

test_relative_dest() {
    test_start "refuses a relative dest path"
    run_helper "" "relative/dir"
    assert_eq 1 "$rc" "exit 1" || { test_end; return 1; }
    assert_contains "$output" "absolute" || { test_end; return 1; }
    test_end
}

test_dotdot_dest() {
    test_start "refuses a dest containing .."
    local d="$TEST_DIR/d5"; mkdir -p "$d"
    run_helper "" "$d/../d5"
    assert_eq 1 "$rc" "exit 1" || { test_end; return 1; }
    assert_contains "$output" "'..'" || { test_end; return 1; }
    run_helper "" "$d/.."
    assert_eq 1 "$rc" "exit 1 trailing .." || { test_end; return 1; }
    test_end
}

test_nonexistent_dest() {
    test_start "refuses a non-existent dest"
    run_helper "" "$TEST_DIR/nope"
    assert_eq 1 "$rc" "exit 1" || { test_end; return 1; }
    assert_contains "$output" "existing real directory" || { test_end; return 1; }
    test_end
}

test_file_dest() {
    test_start "refuses a dest that is a regular file"
    echo x > "$TEST_DIR/afile"
    run_helper "" "$TEST_DIR/afile"
    assert_eq 1 "$rc" "exit 1" || { test_end; return 1; }
    assert_contains "$output" "existing real directory" || { test_end; return 1; }
    test_end
}

test_symlink_dest() {
    test_start "refuses a dest that is a symlink (even to an owned dir)"
    mkdir -p "$TEST_DIR/real_dest"
    ln -s "$TEST_DIR/real_dest" "$TEST_DIR/link_dest"
    run_helper "" "$TEST_DIR/link_dest"
    assert_eq 1 "$rc" "exit 1" || { test_end; return 1; }
    assert_contains "$output" "not a symlink" || { test_end; return 1; }
    assert_eq 0 "$(ls -A "$TEST_DIR/real_dest" | wc -l)" "nothing written through link" || { test_end; return 1; }
    test_end
}

test_wrong_owner() {
    test_start "refuses a dest not owned by SUDO_UID"
    local d="$TEST_DIR/d6"; mkdir -p "$d"
    T_SUDO_UID=$(( $(id -u) + 1 )) run_helper "" "$d"
    assert_eq 1 "$rc" "exit 1" || { test_end; return 1; }
    assert_contains "$output" "owned by the invoking user" || { test_end; return 1; }
    test_end
}

test_copies_records() {
    test_start "copies pstore records and listings as the user"
    local d="$TEST_DIR/d7" src="$TEST_DIR/fakeps1"
    mkdir -p "$d" "$src/001"
    echo "panic record" > "$src/001/dmesg.txt"
    run_helper "$src" "$d"
    assert_eq 0 "$rc" "exit 0: $output" || { test_end; return 1; }
    assert_contains "$output" "records copied" || { test_end; return 1; }
    local out label
    out=$(ls -d "$d"/pstore.* | head -1)
    label="$(src_label "$src")"
    assert_file_exists "$out/listing-$label.txt" "listing" || { test_end; return 1; }
    assert_file_exists "$out/copy-$label/001/dmesg.txt" "record" || { test_end; return 1; }
    assert_eq "panic record" "$(cat "$out/copy-$label/001/dmesg.txt")" "content" || { test_end; return 1; }
    assert_eq 700 "$(stat -c %a "$out")" "out dir mode" || { test_end; return 1; }
    test_end
}

test_all_writes_via_setpriv() {
    test_start "every destination write goes through the privilege drop"
    local d="$TEST_DIR/d8" src="$TEST_DIR/fakeps2"
    mkdir -p "$d" "$src"; echo r > "$src/r"
    rm -f "$TEST_DIR/setpriv.log"
    run_helper "$src" "$d"
    local log; log=$(cat "$TEST_DIR/setpriv.log")
    assert_contains "$log" "--reuid=$(id -u) --regid=$(id -g) --init-groups --no-new-privs -- mktemp" "mktemp as user" || { test_end; return 1; }
    assert_contains "$log" "-- tee" "listing as user" || { test_end; return 1; }
    assert_contains "$log" "-- mkdir -m 700" "copy dir as user" || { test_end; return 1; }
    assert_contains "$log" "-xf - --no-same-owner" "extract as user" || { test_end; return 1; }
    test_end
}

test_setpriv_missing_fails_closed() {
    test_start "fails closed when setpriv is unavailable"
    local d="$TEST_DIR/d9"; mkdir -p "$d"
    rc=0
    output=$(FD_PSTORE_TEST=1 FD_PSTORE_SRCS="" FD_PSTORE_SETPRIV="$TEST_DIR/no_such_setpriv" \
        SUDO_UID="$(id -u)" SUDO_GID="$(id -g)" bash "$HELPER" "$d" 2>&1) || rc=$?
    assert_eq 1 "$rc" "exit 1" || { test_end; return 1; }
    assert_contains "$output" "setpriv not available" || { test_end; return 1; }
    assert_eq 0 "$(ls -A "$d" | wc -l)" "nothing created" || { test_end; return 1; }
    test_end
}

test_no_records() {
    test_start "reports no records for an empty or missing source"
    local d="$TEST_DIR/d10" src="$TEST_DIR/fakeps_empty"
    mkdir -p "$d" "$src"
    run_helper "$src:$TEST_DIR/missing_src" "$d"
    assert_eq 0 "$rc" "exit 0" || { test_end; return 1; }
    assert_contains "$output" "no pstore records" || { test_end; return 1; }
    test_end
}

test_rerun_does_not_nest() {
    test_start "re-running into the same dest creates a fresh directory"
    local d="$TEST_DIR/d11" src="$TEST_DIR/fakeps3"
    mkdir -p "$d" "$src"; echo r > "$src/r"
    run_helper "$src" "$d"; run_helper "$src" "$d"
    assert_eq 2 "$(ls -d "$d"/pstore.* | wc -l)" "two fresh dirs" || { test_end; return 1; }
    local out; out=$(ls -d "$d"/pstore.* | head -1)
    if [ -e "$out/copy-$(src_label "$src")/$(basename "$src")" ]; then
        echo "nested copy found" >&2; test_end; return 1
    fi
    test_end
}

# ---- Symlink-attack regressions ----

test_attack_planted_pstore_symlink() {
    test_start "planted dest/pstore symlink to a victim dir is not followed"
    local d="$TEST_DIR/a1" victim="$TEST_DIR/victim1" src="$TEST_DIR/fakeps4"
    mkdir -p "$d" "$victim" "$src"; echo r > "$src/r"
    chmod 755 "$victim"; echo keep > "$victim/file"
    ln -s "$victim" "$d/pstore"
    run_helper "$src" "$d"
    assert_eq 0 "$rc" "exit 0" || { test_end; return 1; }
    assert_eq "keep" "$(cat "$victim/file")" "victim file untouched" || { test_end; return 1; }
    assert_eq 1 "$(ls -A "$victim" | wc -l)" "nothing added to victim" || { test_end; return 1; }
    assert_eq 755 "$(stat -c %a "$victim")" "victim mode unchanged" || { test_end; return 1; }
    test_end
}

test_attack_planted_listing_symlink() {
    test_start "planted symlink at a predictable listing path cannot hit a victim"
    local d="$TEST_DIR/a2" victim="$TEST_DIR/victim2.txt" src="$TEST_DIR/fakeps5"
    mkdir -p "$d/pstore" "$src"; echo r > "$src/r"; echo precious > "$victim"
    ln -s "$victim" "$d/pstore/listing-$(src_label "$src").txt"
    run_helper "$src" "$d"
    assert_eq "precious" "$(cat "$victim")" "victim file untouched" || { test_end; return 1; }
    test_end
}

test_attack_symlink_in_source() {
    test_start "symlinks inside a pstore source are archived, not followed"
    local d="$TEST_DIR/a3" src="$TEST_DIR/fakeps6"
    mkdir -p "$d" "$src"
    echo "secret-outside" > "$TEST_DIR/outside.txt"
    ln -s "$TEST_DIR/outside.txt" "$src/rec"
    run_helper "$src" "$d"
    local out; out=$(ls -d "$d"/pstore.* | head -1)
    if [ ! -L "$out/copy-$(src_label "$src")/rec" ]; then
        echo "expected symlink to be preserved as a symlink" >&2; test_end; return 1
    fi
    test_end
}

test_attack_symlinked_source_dir() {
    test_start "a pstore source that is itself a symlink is skipped"
    local d="$TEST_DIR/a4" real="$TEST_DIR/realsrc" link="$TEST_DIR/linksrc"
    mkdir -p "$d" "$real"; echo r > "$real/r"; ln -s "$real" "$link"
    run_helper "$link" "$d"
    assert_contains "$output" "no pstore records" || { test_end; return 1; }
    test_end
}

test_real_setpriv_present() {
    test_start "util-linux setpriv exists (production dependency)"
    [ -x /usr/bin/setpriv ] || { test_end; return 77; }
    test_end
}

test_no_external_command_before_path_reset() {
    test_start "helper fixes PATH first and never uses external id for root detection"
    local script; script="$(dirname "$0")/../bin/fd-pstore-dump"
    local first_path
    first_path=$(grep -n '^PATH=' "$script" | head -1 | cut -d: -f1)
    [ -n "$first_path" ] || { echo "no PATH reset" >&2; test_end; return 1; }
    ! grep -q '\$(id ' "$script" || { echo "external id used" >&2; test_end; return 1; }
    ! sed -n "1,$((first_path - 1))p" "$script" | grep -vE '^(#|$)' | grep -q . || { echo "code before PATH" >&2; test_end; return 1; }
    test_end
}

run_tests "$0"
