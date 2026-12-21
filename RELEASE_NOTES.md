# CyberDeck OS `v0.1.0-unreleased` Release Notes (Pre-Release Candidate Draft)

**Release status:** `BLOCKED_NOT_RELEASED` (internal Phase 09 pre-release verification complete for `virtual-x86_64` Phases 00–06; **not** published, **not** CVE-scanned, **not** root-licensed, and **not** approved for distribution).

**Target edition:** `virtual-x86_64` (Debian 13 `trixie` `13.8` `amd64`, generic Debian kernel `6.12.122+deb13-amd64`, QEMU direct-kernel boot bundle; **not** a standalone ISO).

**Verified CI bundle commit:** `e2461d3d1cf0` (tag `virtual-build-011`, GitHub Actions run `50803039673`). **Phase 09 regression branch:** `phase09-release` (`6bdaa1be4481`, plus duplicate-test cleanup in `crates/shell/src/lib.rs:681-752`).

**Tablet compatibility:** **NO tablet compatibility claim.** `tablet-tbx304l` (Lenovo Tab 4 10 LTE, Qualcomm MSM8917, `arm64`) is strictly `NOT_SUPPORTED` / `BLOCKED`. Never boot or flash any `virtual-x86_64` image on the tablet.

---

## Summary

CyberDeck OS `virtual-x86_64` now has real, cryptographically locked Debian 13 (`trixie` `13.8`) `amd64` `console` and `desktop` bundles built on GitHub Actions `ubuntu-24.04` (zero `gh` CLI, zero WSL, zero Docker Desktop) and benchmarked locally on Windows 11 Home with QEMU `11.2.0` (`-machine q35 -accel tcg -m 2048 -smp 2 -nic none -no-reboot`). Phases 00–06 are verified **PASS**; optional modules (Phases 07–08) are host-verified/snapshot-probed with VM runtime gates still **BLOCKED**; automated CVE scanning (`NOT_RUN`), root `LICENSE` vs `GPL-3.0-only`, and `tablet-tbx304l` (`NOT_SUPPORTED`) remain open release gates.

Machine-readable subsystem statuses, measured metrics, and unmeasured (`null`) values are tracked in [compatibility.json](./compatibility.json).

---

## Verified Scope (Phases 00–06 PASS)

- **Phase 00 (Host checks and guardrails):** `cyberdeck.ps1 doctor`, `status`, `help`, PowerShell AST checks, `py_compile`, spaces-in-path tests, and negative config validation checks (`14/14` passed). Report: [phase-00.md](./docs/phase-reports/phase-00.md).
- **Phase 01 (Cryptographic source lock & pure-Git CI):** `config/sources.lock.json` is `VERIFIED` (`lock_ready_for_build: true`, `amd64` only; `arm64` strictly `UNRESOLVED`). Verified frozen `snapshot.debian.org` repos (`20261220T204557Z` `trixie`/`trixie-updates`, `20261220T231429Z` `trixie-security`) via `gpgv` against snapshot-extracted `debian-archive-keyring.gpg` (`debian-archive-keyring_2025.1_all.deb`). Pinned `12` core `packages` and `22` minimal `desktop_packages` (zero GNOME/KDE/Electron). Both workflows pin live-verified `node24` `v6` 40-char Action SHAs (`checkout`, `upload-artifact`); `download-artifact` (`node20`) is unused. Verified live on `ubuntu-24.04` (`validate.yml` run `50717707905`, `build-virtual.yml` runs `50717902840`, `50787392049`, `50803039673`). Report: [phase-01.md](./docs/phase-reports/phase-01.md).
- **Phase 02 (Real Debian 13 `amd64` rootfs bundles):** Built on `ubuntu-24.04` via `mmdebstrap` + `mke2fs -t ext4 -d` + `e2fsck -n -f` (tag `virtual-build-011`, commit `e2461d3d1cf0`, kernel `6.12.122+deb13-amd64`):
  - `console` (`virtual-x86_64-20261221T124305Z-e2461d3d1cf0`): `106` installed `.deb` packages, `rootfs.ext4` `1,073,741,824` B (`1024 MiB`), bundle total `1,122,713,855` B (9 files incl. `vm-serial.log`).
  - `desktop` (`virtual-x86_64-20261221T125227Z-e2461d3d1cf0`): `274` installed `.deb` packages, `rootfs.ext4` `1,543,503,872` B (`1472 MiB`), bundle total `1,592,750,671` B (9 files incl. `vm-serial.log`).
  Report: [phase-02.md](./docs/phase-reports/phase-02.md).
- **Phase 03 (Real QEMU direct-boot & negative guards):** Two consecutive fresh TCG boots, `Start-Virtual.ps1` SDL launch, `-ConfigureDevLogin` interactive `cyber` password flow (zero hardcoded passwords/autologin), quiet interactive boot (`loglevel=3 quiet`), and Phase 09 negative tests (tampered size, 1-byte same-size digest flip, missing `initramfs`, and wrong target `tablet-tbx304l` — all 4 exited `2` `BAD_ARTIFACT` with `qemu_launched: false`). Report: [phase-03.md](./docs/phase-reports/phase-03.md).
- **Phase 04 (Rust telemetry daemon, `.deb` packaging, & IPC):** Linux Rust `1.97.1` `fmt`/`clippy`/`test` (incl. `linux_socket_tests.rs`)/`build --release`, `glibc` ceiling `GLIBC_2.34` (`work/ci-run-50803039673/phase04/phase04-elf-ldd.txt`), `cyberdeck-telemetry_0.1.0_amd64.deb` via `scripts/linux/build-telemetry-deb.sh` (`dpkg-shlibdeps`, `dpkg-deb`, `systemd-analyze verify`), non-root `cyberdeckd`, `/run/cyberdeck` `0750` / `control.sock` `0660`, `nobody` denied, `cyber` IPC & restart verified (`CYBERDECK_PHASE04_OK` `2/2` PASS in Phase 09). Report: [phase-04.md](./docs/phase-reports/phase-04.md).
- **Phase 05 (Lightweight Wayland + Cage + PipeWire + Slint shell):** Linux `crates/shell` release (`backend-winit-wayland` + `renderer-software`, `glibc` ceiling `GLIBC_2.39`), `cage -s` + `WLR_RENDERER=pixman` + `SLINT_BACKEND=winit-software` on `virtio-vga` `1280x800`, `foot` launch/exit, PipeWire null-sink `pw-play` stream (`STREAM_OK_PW_PLAY`), daemon restart recovery (`LIVE -> RETRY -> LIVE`), interactive `tty1` login auto-launch (`MAX_RESTARTS=2`), and real `1280x800` `grim` PNG + QMP PPM screendumps (`CYBERDECK_PHASE05_OK` `2/2` PASS in Phase 09). Report: [phase-05.md](./docs/phase-reports/phase-05.md).
- **Phase 06 (App discovery, Files, Network, Settings/Power):** `cyberdeckd` TOML app discovery from `/usr/share/cyberdeck/apps`, native Slint `Files`/`Network`/`Settings` views, atomic `0o600` settings save surviving corrupt `settings.toml`, `foot --working-directory /home/cyber /bin/true`, and `CYBERDECK_PHASE06_OK` (`1/1` PASS in Phase 09 + CI/cold boots). **Honest limit:** unprivileged `busctl ... CanReboot` returns `Access denied` (minimal Debian 13 omits `polkitd`), so `Settings` displays `Reboot (N/A)` / `Power Off (N/A)`. Report: [phase-06.md](./docs/phase-reports/phase-06.md).

---

## Phase 09 Measured Performance (Real QEMU 11.2.0 TCG Runs)

Environment: Windows 11 AMD64, QEMU `11.2.0 (v11.2.0-12142-g6a538989ad)`, `-machine q35 -accel tcg -m 2048 -smp 2 -nic none -no-reboot`, disposable QCOW2 overlays, `source_integrity_preserved: true` on all 5 runs (`work/phase09-bench/{console,desktop}-summary.json`, `contains_synthetic_data: false`).

| Metric | Console (2 runs: min / **median** / max) | Desktop (2 runs: min / **median** / max) | Informational Goal |
| --- | --- | --- | --- |
| `boot_time_seconds` (guest ts at smoke OK) | `37.98` / **`39.345`** / `40.71` s | `68.568` / **`69.0045`** / `69.441` s | — |
| `console_ram_mb` | `149.254` / **`150.2795`** / `151.305` MB (`cyberdeckd` initial) | `178.523` / **`180.248`** / `181.973` MB (pre-GUI) | `< 200 MB` (within goal) |
| `gui_idle_ram_mb` (`free -b` used) | `null` (console profile) | `229.809` / **`230.477`** / `231.145` MB | `< 350 MB` (within goal) |
| `shell_rss_mb` (`cyberdeck-shell` `VmRSS`) | `null` (console profile) | `23.859` / **`23.861`** / `23.863` MB | `< 80 MB` (within goal) |
| `cpu_idle_percent` | `null` (smoke/restart busy% only) | `37.01` / **`38.05`** / `39.09` % (cumul. since boot) | — |
| `app_startup_seconds` | `null` (not measured) | `null` (not measured) | — |
| `rootfs.ext4` size | `1,073,741,824` B (`1024 MiB`) | `1,543,503,872` B (`1472 MiB`) | — |
| Full 9-file bundle size | `1,122,713,855` B | `1,592,750,671` B | — |

Caveats noted honestly:
- Early sysfs probe in `desktop-run{1,2}` logged `PHASE05_DISPLAY_1280X800:NOT_OBSERVED(drm=none,fb0=none)` before DRM finished initializing, though `backend=drm`, `GRIM_BYTES` (`92,013` / `93,430` B), and QMP PPM `P6 1280 800 255` (`3,072,016` B, `224` / `222` sampled unique RGB colors) all succeeded.
- `cyberdeck-phase04-smoke` reports busy CPU% during restart tests rather than an idle window, so console `cpu_idle_percent` is recorded as `null`.
- Host wall times: console `47.976s` / `48.260s`; desktop `78.701s` / `79.544s`; `phase06_smoke` `75.868s`.
- Negative tests (`work/phase09-bench/neg-*.json`): tampered size (`neg-tampered.json`), 1-byte same-size digest flip (`neg-tampered-digest.json`), missing `initramfs` (`neg-missing-file.json`), and wrong target `tablet-tbx304l` (`neg-wrong-target.json`) all returned exit `2` / `BAD_ARTIFACT` with `qemu_launched: false`.

---

## Phase 09 Static & Unit Regression Suite

Branch `phase09-release` @ `6bdaa1be4481` (with duplicate `phase08_security_dev_and_homelab_safety_and_parsers` block removed from `crates/shell/src/lib.rs:681-752` after `rootfs-os` caught `error[E0428]`):

- Root workspace (`cargo fmt`, `clippy -D warnings`, `test --locked`): **PASS** (`23` passed, `0` failed, `0` ignored; `linux_socket_tests.rs` runs on Linux CI).
- `crates/shell` (`cargo fmt`, `clippy -D warnings`, `test --locked`): **PASS** (`17` passed, `0` failed, `0` ignored).
- Python 5-module regression (`test_measure_vm.py`, `test_qemu_smoke.py`, `test_verify_artifacts.py`, `test_pipeline_integration.py`, `test_app_configs.py`): **PASS** (`160` passed, `0` failed, `3` skipped honestly on Windows: 2 unprivileged symlink restrictions and 1 absent optional `work/phase05-pkg-probe` cache).
- **Total Phase 09 suite:** **200 passed, 0 failed** (`3` honestly skipped on Windows).

---

## What Remains BLOCKED, NOT_RUN, or UNTESTED

- **Phase 07 (`gaming` module):** `BLOCKED` (host Rust `gaming.rs` + `GamingPanel` + Debian 13 snapshot probe complete; `libretro-snes9x` and `moonlight-qt` are `NOT_IN_MAIN`; live QEMU RetroArch + legal homebrew ROM, physical controller, and Moonlight/Sunshine streaming remain pending). Report: [phase-07.md](./docs/phase-reports/phase-07.md).
- **Phase 08 (`security`, `dev`, `home-lab` modules):** `BLOCKED` (host Rust modules + Debian 13 snapshot verification of all 21 packages complete; VM loopback/offline `.pcap`, C/Rust/Python compile/ABI, and controlled SSH checks remain pending; Wi-Fi monitor mode, packet injection, live home-lab SSH, and optional Docker status are `UNTESTED`). Report: [phase-08.md](./docs/phase-reports/phase-08.md).
- **Optional rootfs profiles (`gaming`, `security`, `dev`, `home-lab`, `full`):** Not yet wired into `scripts/linux/build-virtual.sh`.
- **Standalone ISO / bootloader image:** Not implemented (`standalone_iso: false`; QEMU direct-kernel boot bundle only).
- **Dependency vulnerability / CVE scanning:** `NOT_RUN` (`cve_db_date: null`; lockfiles available: `Cargo.lock` `15` pkgs, `crates/shell/Cargo.lock` `527` pkgs, Debian manifests `106` console / `274` desktop `.deb`s).
- **Power actions in minimal Debian 13:** `busctl ... CanReboot` returns `Access denied` without `polkitd`/active seat.
- **`app_startup_seconds`:** `null` (not measured automatically).
- **Tablet target (`tablet-tbx304l`):** `NOT_SUPPORTED` / `BLOCKED` (`arm64` lock `UNRESOLVED`; zero tablet access).

---

## Licensing Notice (Action Required Before Distribution)

- **Repository root `LICENSE`:** Not yet chosen (no `LICENSE` file exists in repository root).
- **Slint shell dependency (`crates/shell/Cargo.toml`):** Pins `slint = "=1.19.0"`, dual-licensed (`GPL-3.0-only OR LicenseRef-Slint-Royalty-free-2.0`). Without a commercial Slint license, `crates/shell` declares `license = "GPL-3.0-only"`.
- **Distribution gate:** Resolve compatibility between root `LICENSE`, `GPL-3.0-only`, and bundled Debian packages before distributing binaries or images.

---

## Remaining Release Gate Checklist

1. Run automated CVE/vulnerability scanning against `Cargo.lock` (`15`), `crates/shell/Cargo.lock` (`527`), and the built Debian 13 manifests (`106` / `274`), recording tool version, DB date, and remediation/limitations.
2. Decide whether Phases 07–08 optional module VM gates are deferred to post-`v0.1` or executed before release.
3. Add the chosen root `LICENSE` and complete `GPL-3.0-only` + Debian license compatibility review.
4. Re-push `crates/shell/src/lib.rs` cleanup to CI so Linux `ubuntu-24.04` confirms green Phase 09 commit state (current live CI artifacts are from `e2461d3d1cf0`).
5. Obtain explicit user authorization before changing `release_status` from `BLOCKED_NOT_RELEASED`, tagging a release, or publishing artifacts.

See [BUILD.md](./BUILD.md), [RUN_VM.md](./RUN_VM.md), [SECURITY.md](./SECURITY.md), and [compatibility.json](./compatibility.json).
