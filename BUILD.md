# CyberDeck OS Build Guide (`virtual-x86_64`)

This guide documents the verified Windows-to-Linux build workflow for `virtual-x86_64` (minimal Debian 13 `trixie` `13.8` `amd64`, generic Debian kernel `6.12.122+deb13-amd64`).

**No WSL or Docker Desktop is required.** Windows 11 Home runs static checks, host unit tests, local QEMU verification, and Git pushes; Linux-specific steps (Rust Linux compile/IPC tests, `.deb` packaging, `mmdebstrap` rootfs builds, `e2fsck`, and Wayland/Cage smoke checks) execute on GitHub Actions `ubuntu-24.04` runners triggered by pure `git push` tags (zero `gh` CLI required) or an authorized remote SSH Linux host.

> **Verified status:** `config/sources.lock.json` is `VERIFIED` (`lock_ready_for_build: true`, `amd64` only; `arm64` remains `UNRESOLVED`). Pure-Git tag `virtual-build-011` (GitHub Actions run `50803039673`, commit `e2461d3d1cf0`) built and smoke-tested both the `console` recovery bundle and the `desktop` Wayland/Cage/Slint bundle.

---

## 1. Prerequisites and Toolchain Notes

### Windows Orchestration & Local QEMU Host
- Windows 11 Home (64-bit) with Windows PowerShell 5.1.
- Python 3.11+ (`py -3`; verified locally: `3.13.7`).
- Git for Windows (provides `git`, `bash`, `sh`, `gpgv`, and OpenSSL 3.5.4 at `C:\Program Files\Git\usr\bin\openssl.exe` for `-ConfigureDevLogin`).
- QEMU for Windows `11.2.0` (`C:\Program Files\qemu\qemu-system-x86_64.exe` and `qemu-img.exe`) for local disposable-overlay VM runs and `scripts/ci/measure_vm.py` benchmarking.
- `rustc` / `cargo` (`1.97.1`) for host unit tests and portable checks.
- Optional: OpenSSH (`ssh`, `scp`) with verified `known_hosts` for `-Backend Remote`; `gh` CLI is **not** required for pure-Git tag triggers.

Check host readiness without installing anything:

```powershell
powershell -NoProfile -File .\cyberdeck.ps1 doctor
powershell -NoProfile -File .\cyberdeck.ps1 status
```

To fail nonzero when specific tools are absent:

```powershell
powershell -NoProfile -File .\cyberdeck.ps1 doctor -Require git,qemu-system-x86_64
```

### Rust Toolchain Pin
- `rust-toolchain.toml` pins `channel = "1.97.1"`, `profile = "minimal"`, and components `["rustfmt", "clippy"]`.
- Both CI jobs install `1.97.1` explicitly via pre-installed `rustup` (no third-party Rust Action). On Windows, if only `stable` is installed locally (matching `rustc 1.97.1`), pass `$env:RUSTUP_TOOLCHAIN = 'stable'`:

```powershell
cargo fmt --all -- --check
cargo clippy --workspace --all-targets --locked -- -D warnings
cargo test --workspace --locked

cargo fmt --manifest-path crates/shell/Cargo.toml --all -- --check
cargo clippy --manifest-path crates/shell/Cargo.toml --all-targets --locked -- -D warnings
cargo test --manifest-path crates/shell/Cargo.toml --locked
```

Note: `crates/daemon/tests/linux_socket_tests.rs` and Linux `backend-winit-wayland` compilation execute only on Linux (`ubuntu-24.04` CI).

### Linux Builder Requirements
`scripts/linux/doctor.sh` checks `linux_os`, `bash >= 4`, `curl`, `tar`, `sha256sum`, `e2fsprogs` (`mke2fs`/`e2fsck`), `file`, `qemu-system-x86_64`, `python3 >= 3.11`, `mmdebstrap` or `debootstrap`, `debian-archive-keyring` (SHA-256 verified against `config/sources.lock.json` via `--keyring`), `apt-get`, `dpkg`, `dpkg-query`, `mount`, `umount`, `mountpoint`, `chroot`, `realpath`, `truncate`, `mktemp`, `cut`, `du`, `find`, `awk`, `ln`, `cp`, `chmod`, `chown`, `git`, and privilege model. `build-virtual.yml` also installs `dpkg-dev` (for `dpkg-shlibdeps`), `binutils` (for `readelf`), `shellcheck`, `gpgv`, `qemu-utils`, and (for `phase05-desktop` only) `pkg-config`, `libwayland-dev`, `libxkbcommon-dev`, and `libfontconfig1-dev`.

Build inside a native Linux filesystem (never an NTFS mount) to preserve POSIX permissions, symlinks, and performance.

---

## 2. Cryptographically Verified Source Lock (`config/sources.lock.json`)

- `scripts/linux/build-virtual.sh`, `scripts/linux/common.sh`, `scripts/linux/doctor.sh --require-lock`, and `scripts/windows/Invoke-BuildBackend.ps1` fail closed unless `config/sources.lock.json` parses without duplicate keys and has `verification_status: "VERIFIED"` and `lock_ready_for_build: true`.
- **Debian 13 (`trixie` `13.8`, `amd64`) frozen snapshots verified via `gpgv` against snapshot-extracted `debian-archive-keyring.gpg` (`debian-archive-keyring_2025.1_all.deb`):**
  - `trixie-base`: `https://snapshot.debian.org/archive/debian/20261220T204557Z/`
  - `trixie-updates`: `https://snapshot.debian.org/archive/debian/20261220T204557Z/`
  - `trixie-security`: `https://snapshot.debian.org/archive/debian-security/20261220T231429Z/`
  - Scoped `Acquire::Check-Valid-Until=false` applies **only** to frozen `snapshot.debian.org` URLs while full GPG signature verification remains enforced.
- **Pinned package maps:** `12` core `packages` (`console` base) and `22` minimal `desktop_packages` (including `cage`, `foot`, `pipewire`, `pipewire-bin`, `wireplumber`, `libspa-0.2-modules`, `libpam-systemd`, `dbus-user-session` `1.16.6-0+deb13u1`, `fonts-dejavu-core`, `fontconfig`, `libwayland-{client0,cursor0,egl1}`, `libxkbcommon0`, `kbd`, `libegl1`, `libgles2`, `libgl1-mesa-dri`, `mesa-libgallium`, `grim`, `wlr-randr`, `procps`). Zero GNOME, KDE, or Electron packages.
- **`arm64` (`tablet-tbx304l`):** Strictly separate and `UNRESOLVED`; never shares the `amd64` lock.
- **GitHub Actions pinning (live-verified 40-char commit SHAs):**
  - `actions/checkout@d23441a48e516b6c34aea4fa41551a30e30af803` (`v6`, `node24`)
  - `actions/upload-artifact@b7c566a772e6b6bfb58ed0dc250532a479d7789f` (`v6`, `node24`)
  - `actions/download-artifact` (`v6`, `018cc2cf5baa6db3ef3c5f8a56943fffe632ef53`) is recorded in `sources.lock.json` as `node20` and is **not** used in any workflow; Job 2 (`phase05-desktop`) rebuilds `cyberdeckd`/`cyberdeckctl` locally instead.

---

## 3. Pure-Git CI Workflow (Standard Path, Zero `gh` CLI)

Push `main` to trigger `.github/workflows/validate.yml` (JSON/TOML checks, lock contract, `bash -n`, `shellcheck -S warning -x`, Python unit tests, doctor report). Push a `virtual-build-*` tag to trigger `.github/workflows/build-virtual.yml`:

```powershell
git tag virtual-build-012
git push origin virtual-build-012
```

`.github/workflows/build-virtual.yml` runs two strictly ordered jobs with `permissions: contents: read`:

1. **`phase04-console`:** Installs builder tools (incl. `dpkg-dev`, `binutils`), fetches and `gpgv`-verifies the pinned keyring and all 3 `InRelease` files, runs `bash -n` + `shellcheck -S warning -x` across scripts/init/profile/session/deb maintainer scripts, runs `doctor.sh --require-lock`, runs Rust `1.97.1` `fmt`/`clippy -D warnings`/`test --workspace --locked` (incl. `linux_socket_tests.rs`)/`build --release`, records `file`/`readelf -h/-d/-V`/`ldd` (`phase04-elf-ldd.txt`), packages `cyberdeck-telemetry_0.1.0_amd64.deb` via `scripts/linux/build-telemetry-deb.sh`, builds and verifies the `console` bundle, and runs QEMU smoke checks for Phase 03 (`CYBERDECK_BOOT_OK`) and Phase 04 (`CYBERDECK_PHASE04_OK`). Uploads `cyberdeck-virtual-x86_64-console-<run_id>`, `cyberdeck-telemetry-deb-<run_id>`, and `cyberdeck-phase04-smoke-<run_id>`.
2. **`phase05-desktop` (`needs: phase04-console`):** Installs minimal Wayland dev headers (`pkg-config libwayland-dev libxkbcommon-dev libfontconfig1-dev`), rebuilds `cyberdeck-telemetry_0.1.0_amd64.deb`, runs `fmt`/`clippy`/`test`/`build --release` on `crates/shell`, records `phase05-elf-ldd.txt`, builds and verifies the `desktop` bundle, runs QEMU `1280x800` smoke on `virtio-vga` (`CYBERDECK_PHASE05_OK`) with local-only QMP `--capture-screendump`, extracts genuine `CYBERDECK_METRICS`, and uploads `cyberdeck-virtual-x86_64-desktop-<run_id>` and `cyberdeck-phase05-smoke-<run_id>`.

Manual `workflow_dispatch` also accepts `stage` (`doctor|build|build-and-smoke`), optional `build_id`, `timeout_seconds` (`30`–`600`, default `240`), and `run_desktop` (default `true`).

### Optional Orchestrator (`scripts/windows/Invoke-BuildBackend.ps1`)
`Invoke-BuildBackend.ps1` remains available for `-Backend Remote` (SSH with `BatchMode=yes`, `StrictHostKeyChecking=yes`, bounded timeouts) or `-Backend GitHub` (only if `gh` is manually installed and authorized). It enforces `-Authorized`, `-Profile console`, and strict SHA-256 verification before copying into `artifacts/virtual-x86_64/<build-id>/`.

```powershell
powershell -NoProfile -File .\scripts\windows\Invoke-BuildBackend.ps1 `
  -Backend Remote -Target virtual-x86_64 -Stage doctor `
  -RemoteHostAlias <ssh-config-alias> -RemoteWorkDir /srv/cyberdeck-build -DryRun
```

---

## 4. Direct Linux Builder Commands

Execute only on a native Linux filesystem:

```bash
# 1. Check builder readiness (prints CYBERDECK_BUILDER_READY only when all required checks pass)
bash scripts/linux/doctor.sh --workspace /srv/cyberdeck-build/work --keyring /path/to/debian-archive-keyring.gpg --require-lock

# 2. Package pre-built cyberdeckd + cyberdeckctl into cyberdeck-telemetry_0.1.0_amd64.deb
bash scripts/linux/build-telemetry-deb.sh \
  --bin-dir target/x86_64-unknown-linux-gnu/release \
  --out /srv/cyberdeck-build/pkgs/cyberdeck-telemetry_0.1.0_amd64.deb

# 3. Build minimal console recovery bundle (with optional --telemetry-deb)
sudo bash scripts/linux/build-virtual.sh \
  --profile console \
  --out /srv/cyberdeck-build/out-console \
  --workspace /srv/cyberdeck-build/work \
  --keyring /path/to/debian-archive-keyring.gpg \
  --telemetry-deb /srv/cyberdeck-build/pkgs/cyberdeck-telemetry_0.1.0_amd64.deb

# 4. Build lightweight desktop bundle (requires --telemetry-deb and --shell-bin)
sudo bash scripts/linux/build-virtual.sh \
  --profile desktop \
  --out /srv/cyberdeck-build/out-desktop \
  --workspace /srv/cyberdeck-build/work \
  --keyring /path/to/debian-archive-keyring.gpg \
  --telemetry-deb /srv/cyberdeck-build/pkgs/cyberdeck-telemetry_0.1.0_amd64.deb \
  --shell-bin /srv/cyberdeck-build/pkgs/cyberdeck-shell

# 5. Verify bundle structure, manifest, SHA-256 sums, file types, and read-only e2fsck
bash scripts/linux/verify-artifacts.sh /srv/cyberdeck-build/out-desktop
```

Additional `build-virtual.sh` flags: `--lock <file>`, `--build-id <id>`, `--image-size-mb <MB>`, `--dry-run`. On non-Linux hosts, `bash scripts/linux/verify-artifacts.sh --skip-fs-checks <artifact-directory>` runs manifest and digest checks and honestly prints `SKIP:` for `file` and `e2fsck`.

---

## 5. Verified Artifact Bundle Layout (`virtual-build-011`, commit `e2461d3d1cf0`)

Each `qemu-direct-linux` bundle contains 8 required files (plus optional `vm-serial.log` produced after a real VM boot): `kernel`, `initramfs`, `rootfs.ext4`, `manifest.json`, `SHA256SUMS`, `boot-instructions.md`, `build.log`, and `package-manifest.txt`. It is **not** a standalone bootable ISO.

| Bundle (`artifacts/virtual-x86_64/<build-id>/`) | Profile | Installed `.deb` Count | `kernel` | `initramfs` | `rootfs.ext4` |
| --- | --- | ---: | ---: | ---: | ---: |
| `virtual-x86_64-20261221T124305Z-e2461d3d1cf0` | `console` | `106` | `12,199,872` B | `36,699,333` B | `1,073,741,824` B (`1024 MiB`) |
| `virtual-x86_64-20261221T125227Z-e2461d3d1cf0` | `desktop` | `274` | `12,199,872` B | `36,703,395` B | `1,543,503,872` B (`1472 MiB`) |

Verified `glibc` symbol ceilings from CI `readelf -V` reports (`work/ci-run-50803039673/`):
- `cyberdeckd` / `cyberdeckctl` (Phase 04): max `GLIBC_2.34` (built on `ubuntu-24.04`, compatible with Debian 13 `libc6 2.41`).
- `cyberdeck-shell` (Phase 05): max `GLIBC_2.39` (compatible with Debian 13 `libc6 2.41`).

Unexpected files, symlinks, subdirectories, path traversal entries, duplicate names, or tampered digests cause `verify-artifacts.sh`, `qemu_smoke.py`, and `Invoke-BuildBackend.ps1` to fail closed.

---

## 6. Profiles Status

Seven TOML profiles exist under `config/profiles/` so optional modules stay out of `console` and `desktop`:

| Profile | Config | `build-virtual.sh` Support | Verified Status |
| --- | --- | --- | --- |
| `console` | `config/profiles/console.toml` | Implemented | **PASS** (12 core packages locked; `106` installed `.deb`s; CI + VM verified) |
| `desktop` | `config/profiles/desktop.toml` | Implemented | **PASS** (22 desktop packages locked; `274` installed `.deb`s; CI + `1280x800` VM verified) |
| `gaming` | `config/profiles/gaming.toml` | Not yet wired into rootfs builder | `BLOCKED` (Phase 07 host Rust + snapshot probe complete; `libretro-snes9x` & `moonlight-qt` `NOT_IN_MAIN`; VM pending) |
| `security` | `config/profiles/security.toml` | Not yet wired into rootfs builder | `BLOCKED` (Phase 08A host Rust + snapshot probe complete; VM loopback/pcap pending; monitor mode `UNTESTED`) |
| `dev` | `config/profiles/dev.toml` | Not yet wired into rootfs builder | `BLOCKED` (Phase 08B host Rust + snapshot probe complete; VM compile/ABI pending) |
| `home-lab` | `config/profiles/home-lab.toml` | Not yet wired into rootfs builder | `BLOCKED` (Phase 08C host Rust + snapshot probe complete; live SSH/Docker `UNTESTED`) |
| `full` | `config/profiles/full.toml` | Not yet wired into rootfs builder | `BLOCKED` (composite profile extending `desktop`, `gaming`, `security`, `dev`, `home-lab`) |

---

## 7. Next Steps for Local Verification

After obtaining a verified bundle under `artifacts/virtual-x86_64/<build-id>/`, proceed to [RUN_VM.md](./RUN_VM.md) to boot a disposable QCOW2 overlay in QEMU (with `-ConfigureDevLogin` for interactive password login and `-ConsoleRecovery` for direct console boot).
