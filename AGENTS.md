# freeze-diag

Zero-dependency Bash toolkit for diagnosing Linux system freezes. Records system state continuously to disk with `O_DSYNC`/`fsync`; after a hard freeze and reboot, pinpoints root cause (GPU hang, OOM, NVMe, thermal, leak) ±1 second.

## Tech Stack

- **Language:** Pure Bash, no deps
- **Runtime:** Linux `/proc`, `/sys`, `systemctl --user`, `sudo`, and util-linux `setpriv` (the installer checks for it; the root pstore helper uses it to drop privileges)
- **License:** AGPL-3.0

## Architecture

- **`diag-start.sh`** is both launcher and **supervisor** — it monitors child collectors and restarts them if they die (up to 5 times each). Writes a per-session **context snapshot** (`logs/context_<session>.log`: kernel, cmdline, BIOS/microcode, boost/governor, panic sysctls incl. `panic_on_warn`/hung-task/watchdog timings, amdgpu params) and launches 7 background collectors:
  - `heartbeat` (1s) — `durable_line()` via `dd oflag=append,dsync`
  - `fast` (5s) — PSI, load, swap (`swapt=` total, `swapf=` free), temps, OOM, power supply (`ac=`/`bat=`/`vbat_mv=`/`pbat_mw=`/`usbN=`; supplies found by `type`, USB-C ports indexed, allow-listed files only, no serials), top-3 procs
  - `gpu` (5s) — AMD GPU sysfs: busy%, VRAM, temp, power, runtime
  - `cpu` (2s) — per-CPU freq min/avg/max, cores near fmax, boost flag, kernel taint (flips on first oops — pre-panic signal), C-state deltas per interval (`dt=` from `/proc/uptime`, `idle=<name>:<Δentries>/<Δµs>`, per-file-path previous values, summed by state name; separate `# cstates=` header; absent C2/C3 = deep states disabled)
  - `watchdog` (10s) — per-target RSS/VSZ/fd/inotify/DRI
  - `detailed` (60s) — full `/proc` snapshot, D-state, iostat, IRQ
  - `dmesg` (continuous) — `dmesg -w` + `journalctl -f` via `sudo -n`, fsync per line. Each line ends with an `@rcv=<epoch>` receipt timestamp (immune to suspend drift in dmesg's own clock) and each start writes a `--- COLLECTOR START ... ---` marker. Availability is probed with `FD_DMESG_PROBE_CMD` (the real pinned command, never `sudo -n true`). The collector lives as long as the `dmesg -w` reader: a failing journal reader writes its error into the stream and logs its end, but never stops the kernel stream. `FD_PSTORE_DIRS` (space-separated) overrides the pstore directories the analyzer reads, for tests
- **Session lifecycle:** each boot creates `<boot_id>_<epoch>.session` marker. Clean stop → `stopped`. Next boot sees `running` with a dead PID → `diag-start.sh` itself marks it `crashed` (`detected_at`) and runs the **crash path in this order**: reap orphan collectors → `diag-report.sh --session <id> --segments-only` (fast, no sudo: creates the **crash bundle** `archive/crash_<session>_<ts>/` with the crashed session's segments, context, session marker and `diag_events.log`) → launch collectors → one un-waited background job per start runs, per session, `--bundle-only` (adds previous-boot journal tail + kernel-fault lines from a single `journalctl` pass, the AMD hardware reset reason the current boot printed (`reset-reason.txt`) and machine-check/EDAC lines (`mce-next-boot.txt`; empty = checked, none found; absent = not checked), both from one `journalctl -k -b 0` read taken first, only when the crashed boot is `-1`, pstore via `fd-pstore-dump`; bounded by `FD_BUNDLE_TIMEOUT`, default 45 s; never re-selects segments) then `--skip-bundle` (analysis + notification). Collectors therefore record again within ~1–2 s of start. Segments are selected by the UTC window in their file name (window start ≤ `detected_at`, window end ≥ session start), never by mtime, because the new session appends to the crashed session's last same-window file. Bundles are never pruned.
- **hwmon resolution:** `fd_resolve_hwmons()` resolves sensor paths by chip name (`k10temp`/`amdgpu`/`nvme`) at collector start; `hwmonN` numbering is not stable across boots.
- **Runtime dir:** `FD_PID_DIR` defaults to `/run/user/<uid>` when that is owned by the user, else `/tmp/freeze-diag-<uid>` (never read from `XDG_RUNTIME_DIR`, so every launcher agrees), is created mode 0700 and refused if owned by someone else. `reap_orphan_collectors` and `diag-stop.sh` also honour user-owned legacy pidfiles in `/tmp` and `$XDG_RUNTIME_DIR` (`FD_LEGACY_PID_DIRS` overrides, for tests) with the same cmdline checks, and never delete pidfiles they do not own. Never hard-code a `/tmp` pid or lock path.
- **Segment rotation:** log files split every 10–60 min windows (configurable per stream in `diag.conf`); names are UTC (`<stream>_YYYYMMDD_HHMMSS.log`). Oldest pruned past `FD_RETENTION_MINUTES` (default 90 days) and `FD_MAX_DISK_MB` (5 GB), at most once per `FD_PRUNE_INTERVAL` seconds (default 600) — both via single `find` calls, never bash loops over the segment set.
- **Post-mortem:** `diag-analyze.sh` scores 7 categories (KERNEL FAULT first — oops/GPF/lockup/MCE from the dmesg stream + previous-boot journal, plus pstore record detection — then GPU/OOM/NVMe/memory/thermal/leak), shows session context and pre-freeze CPU-frequency posture. It also reports the session's **panic posture**: armed `softlockup_panic`/`hung_task_panic`/`panic_on_oops`/`panic_on_warn` (sysctl or cmdline `oops=panic` etc.; `hardlockup_panic` is excluded, a hard lockup is a real hang), flags a panic that follows the event an armed setting escalates as likely self-inflicted, and recommends safe values (`diag-harden.sh --relax-panic`, which now also zeroes `panic_on_warn`). Category analyzers set `SCORE_*`/`*_EVIDENCE` globals and must be called as plain statements, never `$(...)` (subshells discard scores).
- **`bin/fd-pstore-dump`** — root-owned helper (installed to `/usr/local/bin/fd-pstore-dump` by `--install`, sudoers-allowed) that reads root-only pstore records as root and does every destination write through `setpriv` as the invoking user, so planted symlinks cannot redirect root writes. It accepts one absolute destination argument and validates ownership.
- **Sudoers:** `sudoers-freeze-diag` pins each privileged command to its exact argument list (dmesg probe and `-w`, the three `journalctl` forms plus `--list-boots`, `tee` of the amdgpu `debug_mask`, the pstore helper). Callers must run `sudo -n <exact command>`; a new privileged call needs a matching sudoers line first.
- **`diag-harden.sh`** — blanket hardening via `--fix-all` plus targeted single-variable experiments: `--disable-cpu-boost`/`--enable-cpu-boost`, `--enable-iommu-strict`, `--relax-panic` (inverse of `--panic-on-lockup`, for after the system is proven stable). `kdump-tools` sets `panic_on_oops=1` at every start, so `--relax-panic` and `--panic-on-lockup` install a unit drop-in forcing `0` (`FD_KDUMP_CONFIG`/`FD_KDUMP_DROPIN`); the panic-arm unit is ordered after `kdump-tools` so a confirmed arming still wins. **Panic-on-event safety:** `softlockup_panic`/`hung_task_panic`/`panic_on_oops` can reboot on survivable events, so they are never persisted as `1`. `--panic-on-lockup` (and `--fix-all`) arms them only after an explicit confirmation (typed `arm`, or `--confirm-panic` without a terminal), for `--panic-days=N` days (default 7, max 30; `FD_PANIC_ARM_DAYS` is bounded too), installing and verifying the timer *before* any live value is set (a failed start rolls back via `abort_panic_arm`), via a root-owned `freeze-diag-panic-arm.service` + script + expiry record (`FD_PANIC_UNIT`/`FD_PANIC_SCRIPT`/`FD_PANIC_STATE`) that restores `0` at expiry, also across reboots. Previously persisted `=1` values are rewritten to `0`. `--status`, the `diag-start.sh` start warning (`diag_events.log` + `notify-send`), the context `panic_arm_until:` line and the analyzer all report armed settings and their expiry. Keep this invariant when touching panic code: nothing that can reboot on a survivable event may persist or stay armed without a confirmed expiry. It parses GRUB properly, edits atomically after writing a `.freeze-diag.<timestamp>` backup, and writes sysctl settings to `/etc/sysctl.d/99-zz-freeze-diag.conf`. Env overrides (`FD_GRUB_FILE`, `FD_SYSCTL_FILE`, `FD_SYSCTL_FILE_LEGACY`, `FD_SYSCTL_CONF`, `FD_PROC_SYS`, `FD_PROC_CMDLINE`, `FD_BOOST_PATH`, `FD_BOOST_UNIT`, `FD_BOOST_STATE`, `FD_GRUB_DROPIN_DIR` (defaults to `/etc/default/grub.d` when `FD_GRUB_FILE` is unset: set both in tests), `FD_SYSTEMCTL`, `FD_SUDO`) redirect every path and privileged call, so tests never touch the real system.

## Coding Conventions

- `set -euo pipefail` on every main script (not in library file)
- 4-space indent, no tabs
- `UPPER_CASE` for exported config, `snake_case` for locals and functions
- Every collector: `flock_instance_guard` → PID file check → `install_collector_traps <stream> <pidfile> [cleanup_fn]` (the EXIT trap cleans up and logs the real exit code; TERM exits 143 so the collector truly stops; background-started collectors inherit SIGINT ignored, so stop them with TERM)
- Collectors are sourceable (the main loop runs only when executed) and expose `*_step` functions (`fast_step`, `gpu_step`, ...) that tests call directly. They intentionally do **not** use `set -e`, so one failed read never kills a collector; use `|| true` or explicit checks.
- Use the interruptible `fd_sleep` in loops, and close the instance-lock fd (`200>&-`) in long-lived children.
- Pitfall: `$(<file 2>/dev/null)` does not silence a missing-file error; write `[ -r f ] && v=$(<f)` or `v=$(cat f 2>/dev/null || true)`.
- I/O: `durable_line()` (dd+dsync) for heartbeat, `fsync_line()` (sync -f) for others
- Minimize subprocesses: read `/proc` directly, avoid `grep`/`awk`/`sed` in hot loops
- `|| true` on expected failures, `|| return 1` in functions called without `set -e`
- Library is idempotent: `if [ -z "${_FD_COMMON_LOADED:-}" ]; then _FD_COMMON_LOADED=1` guard
- `lib_common.sh` auto-sources `diag.conf` if `FD_ROOT` is unset (path: two dirs up from lib/)

## Commands

```bash
# Setup and lifecycle
bash diag-start.sh --install            # One-time: sudoers + systemd enable + start
bash diag-start.sh --uninstall          # Stop, remove sudoers and systemd unit
bash diag-start.sh --uninstall --purge  # Also delete all logs, reports, archives
bash diag-start.sh                      # Launch collectors directly (no systemd)
bash diag-stop.sh                       # Clean kill of all collectors
systemctl --user start|stop|status freeze-diag

# Post-freeze analysis
bash diag-analyze.sh                        # Interactive TUI (no args)
bash diag-analyze.sh --session <id>         # Analyze specific session
bash diag-analyze.sh --boot <boot_id>       # Analyze by boot ID
bash diag-analyze.sh --current              # Live analysis of running session
bash diag-analyze.sh --current --quick      # Non-interactive 1-page summary
bash diag-analyze.sh --current --gpu-only   # GPU findings only
bash diag-analyze.sh --current --memory-only
bash diag-analyze.sh --current --output <file>

# Crash bundle + analysis + notification (manual run: never marks a session crashed)
bash diag-report.sh --session <id>
bash diag-report.sh --session <id> --mark-crashed   # also flag a still-"running" session crashed
# Phases used by diag-start.sh's crash path:
bash diag-report.sh --session <id> --segments-only  # bundle dir + segments/context/marker/events (fast, no sudo)
bash diag-report.sh --session <id> --bundle-only    # add journal + pstore to that bundle, then stop
bash diag-report.sh --session <id> --skip-bundle    # reuse newest bundle; analysis + notification only

# Kernel hardening
bash diag-harden.sh --status                    # Show current kernel params
bash diag-harden.sh --dry-run                   # Preview changes
bash diag-harden.sh --enable-amdgpu-recovery    # lockup_timeout + gpu_recovery
bash diag-harden.sh --disable-nvme-power-save   # NVMe APST fix
bash diag-harden.sh --disable-deep-cstates       # Ryzen C-state fix
bash diag-harden.sh --panic-on-lockup           # sysctl + GRUB panic settings
bash diag-harden.sh --fix-all                   # Apply all four above

# Tests (hermetic: sudo/systemctl are mocked, the real service is never touched)
bash tests/run_tests.sh --all           # unit + integration; ends with a `RESULT pass=N fail=N skip=N` line
bash tests/run_tests.sh --unit --filter <pattern>

# Pre-commit hook (activate once):
git config core.hooksPath githooks

# Manual sensitive data scan (run before every commit):
bash tests/check-sensitive.sh              # All tracked files
bash tests/check-sensitive.sh path/to/file # Specific files
```

## Git Workflow

- Work lands on `main`. A short-lived branch or worktree is fine while working, but once its tests pass, fast-forward or merge it into `main` in the same task.
- Do not leave branches or worktrees behind. After merging, delete the branch and remove its worktree (`git worktree remove`, `git branch -d`). Before removing one, check it has no uncommitted changes and that its commits are on `main` (`git cherry main <branch>`; commits with rewritten hashes count as merged when the same subjects are on `main`).
- Push only when asked.

## Critical Rules

- **NEVER** commit `logs/`, `reports/`, or `archive/` directories (in `.gitignore`)
- **NEVER** hardcode usernames, MACs, IPs, UUIDs, SSH keys, or API tokens
- **ALWAYS** run `tests/check-sensitive.sh` on new or modified files before committing
- `sudoers-freeze-diag` contains literal `<USERNAME>` — substitute before deploying
- New collectors: copy `lib/collector_fast.sh` (canonical guard/loop structure); add entry to `COLLECTORS` array in `diag-start.sh`
- New lib functions: add to `lib/lib_common.sh` inside the guard block
- diag-start.sh sources `diag.conf` explicitly before `lib_common.sh`; collectors source only `lib_common.sh` (which auto-sources `diag.conf`)

## File Map

| Path | Purpose |
|------|---------|
| `diag.conf` | All tunables. Never edit while collectors run. Vars exported for child processes. |
| `lib/lib_common.sh` | Shared library: segment mgmt, fsync, pidfile, flock, session markers |
| `lib/collector_*.sh` | 7 independent collectors |
| `diag-start.sh` | Launcher + installer + supervisor (restarts dead collectors) |
| `diag-stop.sh` | Clean kill of all collectors + session marker |
| `diag-analyze.sh` | Post-freeze / live analysis (CLI + interactive TUI) |
| `diag-report.sh` | Auto-run crash summary + desktop notification via `notify-send` |
| `diag-harden.sh` | Kernel param hardening: GRUB + sysctl |
| `tests/check-sensitive.sh` | Pre-commit sensitive data scanner |
| `githooks/pre-commit` | Git hook that runs check-sensitive.sh on staged files |
| `sudoers-freeze-diag` | sudoers template (`<USERNAME>` placeholder) |
| `freeze-diag.service` | systemd --user unit (type=simple, restart=no) |

<!-- standards-global:begin (synced; improve the source instead) -->
## Shared workflow

This section is synced from the shared standards; please improve it there. Decisions recorded in this repository take precedence. Full text: `docs/standards/global/sota-project-workflow.md`.

1. **Orient:** read this file, the roadmap (`ROADMAP.md`) and the decisions (`docs/decisions`). Check `git status`; leave changes you did not make in place.
2. **Plan:** non-trivial work gets a short plan in `docs/plans` with done-criteria.
3. **Work:** make the smallest complete change. Use a worktree for parallel or risky work.
4. **Check:** run `sh scripts/local-ci.sh`. It limits itself to this machine's free memory and processors. Report failures and skipped checks plainly.
5. **Review:** larger changes get a fresh review by someone who did not write them.
6. **Commit:** commit green work to the local default branch, with hooks active.
7. **Tidy:** update the roadmap, record decisions, remove merged branches and worktrees.

Push, open a pull request, or publish only when the owner asks for it. Local checks are the authoritative gate; hosted CI is started by hand.
<!-- standards-global:end -->
