# CyberDeck OS `v0.1.0-unreleased` Release Notes (Pre-Release Draft)

**Release status:** `BLOCKED_NOT_RELEASED` (internal draft only; **not** a released OS image, **not** published, and **not** approved for release).

**Target edition:** `virtual-x86_64` (Debian 13 `trixie` `amd64`, generic Debian kernel, QEMU direct-kernel boot bundle; **not** a standalone ISO).

**Tablet compatibility:** **NO tablet compatibility claim.** `tablet-tbx304l` (Lenovo Tab 4 10 LTE, Qualcomm MSM8917, `arm64`) is strictly `NOT_SUPPORTED` / `BLOCKED`. Never boot or flash any `virtual-x86_64` image on the tablet.

---

## Summary

CyberDeck OS currently exists as offline scaffolding, source code, schemas, validators, and unit tests validated on a Windows 11 Home host. No verified Linux build runner, no pinned Debian 13 `trixie` `amd64` source lock, no built root filesystem image, no real QEMU boot, and no live graphical Wayland/Cage/PipeWire session have been executed yet.

Do not treat host compile passes, mocked harness tests, or draft documentation as release evidence. Machine-readable subsystem statuses and unmeasured metrics (`null`) are tracked in [compatibility.json](./compatibility.json).

---

## What IS Verified on Windows Host Only

All items below ran on Windows 11 Home (Windows PowerShell 5.1, Python 3.13.7, `rustc 1.97.1` via `RUSTUP_TOOLCHAIN=stable`) without WSL, Docker Desktop, QEMU, or tablet access. See each linked phase report for exact commands, exit codes, and UTC timestamps.

- **Phase 00 (Host checks and guardrails):** `cyberdeck.ps1 doctor`, `status`, `help`, PowerShell AST checks, `py_compile`, spaces-in-path tests, and negative config validation checks (14/14 passed). Report: [phase-00.md](./docs/phase-reports/phase-00.md).
- **Phase 01 (Build backend and CI scaffold):** Local syntax/AST checks, YAML validation (`PyYAML`), JSON duplicate-key check, `bash -n` (Git Bash) on `common.sh` and `doctor.sh`, and `Invoke-BuildBackend.ps1` dry-run and fail-closed tests. Report: [phase-01.md](./docs/phase-reports/phase-01.md).
- **Phase 02 (Verifier and overlay templates):** Verifier Python unit tests (25 tests ran, 1 Windows symlink test skipped) and `bash -n` checks on `build-virtual.sh`, `verify-artifacts.sh`, and `cyberdeck-smoke-test.sh`. Report: [phase-02.md](./docs/phase-reports/phase-02.md).
- **Phase 03 (QEMU smoke harness):** `scripts/ci/qemu_smoke.py` stdlib unit tests (29 synthetic/mocked subprocess tests) and `Start-Virtual.ps1` AST/fail-closed checks. These do **not** represent real QEMU boots. Report: [phase-03.md](./docs/phase-reports/phase-03.md).
- **Phase 04 (Rust telemetry core, protocol, daemon, CLI):** `cargo fmt --all -- --check`, `cargo clippy --workspace --all-targets --locked -- -D warnings`, and `cargo test --workspace --locked` (22 host unit tests passed: `cyberdeck-core` 9, `cyberdeck-protocol` 4, `cyberdeck-daemon` 4, `cyberdeck-ctl` 5), plus Windows fail-closed CLI/daemon exit checks. Report: [phase-04.md](./docs/phase-reports/phase-04.md).
- **Phase 05 (Standalone Slint shell UI source):** Standalone `crates/shell/` passed `cargo fmt --all -- --check`, `cargo clippy --all-targets --locked -- -D warnings`, 7 unit tests, and WCAG contrast checks across 21 color pairs on Windows. Report: [phase-05.md](./docs/phase-reports/phase-05.md).
- **Phase 06 (App descriptors, settings schema, validator):** 27 Python unit tests and CLI validation against candidate descriptors (`config/apps/*.toml`) and `config/settings.example.toml`. All four descriptors remain `candidate_unverified`. Report: [phase-06.md](./docs/phase-reports/phase-06.md).
- **Phases 07 and 08 (Optional module profiles and specs):** TOML validation of all 7 profiles under `config/profiles/` (`console`, `desktop`, `gaming`, `security`, `dev`, `home-lab`, `full`) confirming optional packages are excluded from base profiles and no versions or sizes are fabricated. Reports: [phase-07.md](./docs/phase-reports/phase-07.md), [phase-08.md](./docs/phase-reports/phase-08.md).
- **Phases 10 and 11 (Offline tablet guardrails and research):** Offline sanitizer test harness (`Test-SanitizeDiagnostics.ps1`), read-only collector `-DryRun`, and machine-readable `hardware.json` checks with zero physical device interaction and all unverified fields left `null`. Reports: [phase-10.md](./docs/phase-reports/phase-10.md), [phase-11.md](./docs/phase-reports/phase-11.md).

---

## What is BLOCKED, NOT_TESTED, or NOT_STARTED

- **Verified Debian 13 (`trixie`) `amd64` source lock (`config/sources.lock.json`):** `UNVERIFIED` (`lock_ready_for_build: false`). No live `snapshot.debian.org` timestamp, GPG/`sqv` signature check, keyring SHA-256, or package version/hash pinning has completed.
- **Linux build backend & CI workflows:** `BLOCKED`. No live Linux builder has emitted `CYBERDECK_BUILDER_READY`. GitHub Actions workflows still carry `# BLOCKER(UNVERIFIED_ACTION_SHA):` comments awaiting live 40-char commit SHA pinning.
- **Minimal Debian rootfs bundle (`virtual-x86_64`):** `NOT_STARTED`. No `kernel`, `initramfs`, `rootfs.ext4`, `manifest.json`, `SHA256SUMS`, or `package-manifest.txt` artifact exists.
- **Real QEMU direct-kernel boot:** `NOT_STARTED`. `qemu-system-x86_64.exe` is not installed locally, and no Phase 02 bundle exists. Two consecutive fresh VM boots and real `vm-serial.log` evidence remain pending.
- **Linux telemetry runtime & Debian packaging:** `BLOCKED`. `#[cfg(target_os = "linux")]` Unix socket server/client paths, `linux_socket_tests.rs`, `systemd-analyze verify`, glibc ELF checks, `.deb` packaging, and live VM `/proc` comparisons have not executed.
- **Wayland / Cage / PipeWire graphical session:** `BLOCKED`. No Linux `backend-winit-wayland` build, Cage launch, terminal focus return check, PipeWire test-sink stream, daemon restart recovery test, or visual screenshot inspection has run.
- **Applications, settings, power, and network integration:** `BLOCKED`. Live package verification (`foot`, `pcmanfm`, `cyberdeck-shell`), Rust launcher wiring, POSIX `0600` atomic writes, `systemd-logind` D-Bus checks, and D-Bus network provider checks have not run.
- **Optional modules (`gaming`, `security`, `dev`, `home-lab`):** `BLOCKED` / `NOT_STARTED`. All Debian package candidates carry `PENDING_PHASE_01_VERIFICATION`. Gameplay, streaming, offline `.pcap` analysis, Wi-Fi monitor-mode/injection (`UNTESTED`), VM compile/ABI checks, and authorized SSH/Docker tests have not run.
- **Standalone ISO / bootloader image:** Not implemented (`standalone_iso: false`). First target deliverable is a QEMU direct-boot kernel/initramfs/ext4 bundle only.
- **Dependency vulnerability / CVE scanning:** `NOT_RUN` (`cve_db_date: null`).
- **Performance measurements:** All metrics (`console_ram_mb`, `gui_idle_ram_mb`, `shell_rss_mb`, `boot_time_seconds`, `image_size_bytes`, `cpu_idle_percent`, `app_startup_seconds`) are `null` (not measured).
- **Tablet target (`tablet-tbx304l`):** `NOT_SUPPORTED` / `BLOCKED`. No physical tablet discovery, pinned kernel/DTB commit, or boot image exists.

---

## Licensing Notice (Action Required Before Distribution)

- **Repository root `LICENSE`:** Not yet chosen (no `LICENSE` file exists in `D:\tab\CyberDeckOS`).
- **Slint shell dependency (`crates/shell/Cargo.toml`):** Pins `slint = "=1.19.0"`, which is dual-licensed (`GPL-3.0-only OR LicenseRef-Slint-Royalty-free-2.0`). Because no commercial Slint license exists in this repository, `crates/shell` declares `license = "GPL-3.0-only"`.
- **Distribution gate:** Confirm license compatibility between the chosen root `LICENSE`, `GPL-3.0-only`, and any bundled Debian/third-party packages before publishing or distributing binaries or images.

---

## Release Gate Checklist

Before changing `release_status` from `BLOCKED_NOT_RELEASED`:

1. Complete and cryptographically verify `config/sources.lock.json` (`amd64`) and pin GitHub Actions commit SHAs.
2. Run clean `virtual-x86_64` builds on an authorized Linux builder and verify manifests and SHA-256 digests.
3. Pass real QEMU smoke boots (two consecutive fresh runs), negative tamper/missing/wrong-target tests, and Phase 04-08 runtime gates intended for `v0.1`.
4. Run dependency/vulnerability scanning against pinned artifacts and record the scanner tool version, database date, and limitations.
5. Measure real boot time, RAM, shell RSS, CPU idle, app startup, and image sizes across multiple runs (reporting `null` for any unavailable metric).
6. Resolve the root `LICENSE` vs `GPL-3.0-only` decision.
7. Obtain explicit user authorization before publishing any repository, tag, or release artifact.

See [BUILD.md](./BUILD.md), [RUN_VM.md](./RUN_VM.md), [SECURITY.md](./SECURITY.md), and [docs/phase-reports/phase-09.md](./docs/phase-reports/phase-09.md).
