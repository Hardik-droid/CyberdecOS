# CyberDeck OS Build Guide (`virtual-x86_64`)

This guide documents the reproducible Windows-to-Linux build workflow for `virtual-x86_64` (minimal Debian 13 `trixie` `amd64`).

**No WSL or Docker Desktop is required.** Windows 11 Home orchestrates checks, dispatch, and artifact retrieval; Linux-specific steps execute on an authorized GitHub Actions Linux runner or a pre-configured remote SSH Linux host.

> **Current status:** End-to-end Linux builds are currently **BLOCKED** pending a verified `config/sources.lock.json` (`verification_status: "VERIFIED"` and `lock_ready_for_build: true`), pinned GitHub Actions commit SHAs, and an authorized Linux builder that prints `CYBERDECK_BUILDER_READY`. Do not treat offline dry-runs as build evidence.

---

## 1. Prerequisites and Toolchain Notes

### Windows Orchestration Host
- Windows 11 Home with Windows PowerShell 5.1.
- Python 3.11+ (`py -3`; observed locally: `3.13.7`).
- Optional tools depending on workflow:
  - `gh` (GitHub CLI, authenticated manually) for `-Backend GitHub`.
  - OpenSSH (`ssh`, `scp`) and a configured host alias with verified `known_hosts` for `-Backend Remote`.
  - `rustc` / `cargo` for portable Rust host unit tests.

Check host readiness without installing anything:

```powershell
powershell -NoProfile -File .\cyberdeck.ps1 doctor
powershell -NoProfile -File .\cyberdeck.ps1 status
```

To fail nonzero when a specific tool required for your next step is absent:

```powershell
powershell -NoProfile -File .\cyberdeck.ps1 doctor -Require git,ssh
```

### Rust Toolchain Pin vs Local Host
- `rust-toolchain.toml` pins `channel = "1.97.1"`, `profile = "minimal"`, and components `["rustfmt", "clippy"]`.
- On the current Windows workstation, only the floating `stable-x86_64-pc-windows-msvc` channel is installed (observed reporting `rustc 1.97.1`, commit `8bab26f4f`, `2026-07-14`), not an explicitly named `1.97.1` toolchain.
- Running bare `cargo` without installing `1.97.1` may attempt a download or fail offline. On this local machine, verify `rustc --version` matches `1.97.1` and either install `1.97.1` explicitly (`rustup toolchain install 1.97.1`) or pass `RUSTUP_TOOLCHAIN=stable`:

```powershell
$env:RUSTUP_TOOLCHAIN = 'stable'
cargo fmt --all -- --check
cargo clippy --workspace --all-targets --locked -- -D warnings
cargo test --workspace --locked
```

The standalone Slint shell lives in its own workspace under `crates/shell/` (pinning `slint = "=1.19.0"`, MSRV `1.95.0`):

```powershell
$env:RUSTUP_TOOLCHAIN = 'stable'
cargo clippy --manifest-path crates/shell/Cargo.toml --all-targets --locked -- -D warnings
cargo test --manifest-path crates/shell/Cargo.toml --locked
```

Note: `crates/daemon/tests/linux_socket_tests.rs` and Linux `backend-winit-wayland` compilation run only on Linux.

### Authorized Linux Builder Requirements
`scripts/linux/doctor.sh` checks `linux_os`, `bash >= 4`, `curl`, `tar`, `sha256sum`, `e2fsprogs` (`mke2fs`/`e2fsck`), `file`, `qemu-system-x86_64`, `python3 >= 3.11`, `mmdebstrap` or `debootstrap`, `debian-archive-keyring`, `apt-get`, `dpkg`, privilege model (EUID 0, non-interactive `sudo`, or unprivileged user namespaces for `mmdebstrap`), workspace filesystem type, and free space.

Build inside a native Linux filesystem (never an NTFS mount) to preserve POSIX permissions, symlinks, and performance.

---

## 2. Fail-Closed Source Lock (`config/sources.lock.json`)

- Both `scripts/linux/build-virtual.sh` and `scripts/windows/Invoke-BuildBackend.ps1` fail closed when `config/sources.lock.json` is missing, malformed, or not `VERIFIED` (`lock_ready_for_build: true`).
- Currently, Debian 13 (`trixie`) `amd64` snapshot timestamps, `InRelease` SHA-256 digests, keyring SHA-256, and package versions/hashes are `null` / `UNVERIFIED`.
- `arm64` (`tablet-tbx304l`) is intentionally separated and `UNRESOLVED`; it must never share the `amd64` lock.
- Before dispatching CI, replace floating `@v4` references marked `# BLOCKER(UNVERIFIED_ACTION_SHA):` in `.github/workflows/validate.yml` and `.github/workflows/build-virtual.yml` with live-verified 40-char commit SHAs.

---

## 3. Windows-to-Linux Orchestration (`Invoke-BuildBackend.ps1`)

`scripts/windows/Invoke-BuildBackend.ps1` supports `-Backend GitHub|Remote`, `-Target virtual-x86_64`, and `-Stage doctor|validate|build|build-and-smoke|fetch-artifact` (currently `-Profile console`).

Safety defaults:
- Refuses live dispatch/download without `-Authorized`.
- Refuses build stages if `config/sources.lock.json` is not `VERIFIED`.
- Requires an explicit numeric `-RunId` for `fetch-artifact` (never grabs an arbitrary newest artifact).
- Enforces OpenSSH `BatchMode=yes`, `StrictHostKeyChecking=yes`, and bounded timeouts for `-Backend Remote`.
- Excludes `artifacts/`, `work/`, `diagnostics/`, `recovery/`, `.git`, `target/`, private keys, `.env`, logs, and disk images when syncing sources over SSH.
- Strictly verifies manifest fields, sizes, and SHA-256 digests before copying fetched outputs into `artifacts/virtual-x86_64/<build-id>/`.

### Dry-Run Preview (Safe Offline)

```powershell
powershell -NoProfile -File .\scripts\windows\Invoke-BuildBackend.ps1 `
  -Backend GitHub -Target virtual-x86_64 -Stage doctor -DryRun

powershell -NoProfile -File .\scripts\windows\Invoke-BuildBackend.ps1 `
  -Backend Remote -Target virtual-x86_64 -Stage doctor -RemoteHostAlias <ssh-config-alias> `
  -RemoteWorkDir /srv/cyberdeck-build -DryRun
```

### GitHub Actions Backend (Requires Authorized Repo, Pinned SHAs, and `gh auth login`)

```powershell
# 1. Verify runner tools (must print CYBERDECK_BUILDER_READY in CI log)
powershell -NoProfile -File .\scripts\windows\Invoke-BuildBackend.ps1 `
  -Backend GitHub -Target virtual-x86_64 -Stage doctor -Authorized

# 2. Dispatch build + automated QEMU serial smoke test (requires VERIFIED source lock)
powershell -NoProfile -File .\scripts\windows\Invoke-BuildBackend.ps1 `
  -Backend GitHub -Target virtual-x86_64 -Stage build-and-smoke -Profile console -Authorized

# 3. Fetch and verify an explicit numeric run ID
powershell -NoProfile -File .\scripts\windows\Invoke-BuildBackend.ps1 `
  -Backend GitHub -Target virtual-x86_64 -Stage fetch-artifact -RunId <numeric-run-id> -Authorized
```

### Remote SSH Linux Backend (Requires Pre-Configured Alias and Verified `known_hosts`)

```powershell
powershell -NoProfile -File .\scripts\windows\Invoke-BuildBackend.ps1 `
  -Backend Remote -Target virtual-x86_64 -Stage doctor `
  -RemoteHostAlias <ssh-config-alias> -RemoteWorkDir /srv/cyberdeck-build -Authorized

powershell -NoProfile -File .\scripts\windows\Invoke-BuildBackend.ps1 `
  -Backend Remote -Target virtual-x86_64 -Stage build-and-smoke -Profile console `
  -RemoteHostAlias <ssh-config-alias> -RemoteWorkDir /srv/cyberdeck-build -Authorized
```

---

## 4. Direct Linux Builder Commands (Identical in CI or Remote Host)

These commands execute only on a Linux builder inside a native Linux filesystem:

```bash
# 1. Check builder readiness (exits 0 and prints CYBERDECK_BUILDER_READY only when all required checks pass)
bash scripts/linux/doctor.sh --workspace /srv/cyberdeck-build/work
bash scripts/linux/doctor.sh --workspace /srv/cyberdeck-build/work --require-lock

# 2. Build minimal console direct-boot bundle (requires VERIFIED config/sources.lock.json)
bash scripts/linux/build-virtual.sh --profile console --out /srv/cyberdeck-build/out

# Optional flags supported by build-virtual.sh:
#   --lock <file>           (default: config/sources.lock.json)
#   --workspace <dir>       (default: work/)
#   --build-id <id>         ([A-Za-z0-9._-]+)
#   --image-size-mb <MB>    (explicit ext4 size override)
#   --dry-run               (validate arguments, environment, and lock without building)

# 3. Verify bundle structure, manifest, SHA-256 sums, file types, and read-only e2fsck
bash scripts/linux/verify-artifacts.sh /srv/cyberdeck-build/out
```

On non-Linux hosts, `bash scripts/linux/verify-artifacts.sh --skip-fs-checks <artifact-directory>` runs the manifest and digest checks and honestly prints `SKIP:` for `file` and `e2fsck`.

---

## 5. Artifact Bundle Layout (`artifacts/virtual-x86_64/<build-id>/`)

A valid `qemu-direct-linux` bundle contains exactly these 8 required files (plus optional `vm-serial.log` produced only after a real VM boot):

- `kernel` (generic Debian `amd64` kernel)
- `initramfs` (matching initramfs generated for the exact kernel release)
- `rootfs.ext4` (raw `ext4` root filesystem created via `mke2fs -t ext4 -d`, **not** a standalone ISO)
- `manifest.json` (metadata, sizes, SHA-256 digests, verification states)
- `SHA256SUMS` (LF-only digests cross-checked against `manifest.json` and disk)
- `boot-instructions.md`
- `build.log`
- `package-manifest.txt`
- `vm-serial.log` (optional post-build smoke output; omitted when no VM run has occurred)

Unexpected files, symlinks, subdirectories, path traversal entries, duplicate names, or tampered digests cause `verify-artifacts.sh` and `Invoke-BuildBackend.ps1` to fail closed.

---

## 6. Profiles Status

Seven TOML profiles exist under `config/profiles/` so optional modules stay out of the minimal base:

| Profile | Config | `build-virtual.sh` Support | Package Lock Status |
| --- | --- | --- | --- |
| `console` | `config/profiles/console.toml` | Implemented (Linux run pending) | `PENDING_PHASE_01_VERIFICATION` |
| `desktop` | `config/profiles/desktop.toml` | Not yet implemented | `PENDING_PHASE_01_VERIFICATION` |
| `gaming` | `config/profiles/gaming.toml` | Not yet implemented | `PENDING_PHASE_01_VERIFICATION` |
| `security` | `config/profiles/security.toml` | Not yet implemented | `PENDING_PHASE_01_VERIFICATION` |
| `dev` | `config/profiles/dev.toml` | Not yet implemented | `PENDING_PHASE_01_VERIFICATION` |
| `home-lab` | `config/profiles/home-lab.toml` | Not yet implemented | `PENDING_PHASE_01_VERIFICATION` |
| `full` | `config/profiles/full.toml` | Not yet implemented | `PENDING_PHASE_01_VERIFICATION` |

Build verification and package sizes will be recorded only after real Linux builds execute.

---

## 7. Next Steps for Local Artifact Verification

After fetching a verified bundle into `artifacts/virtual-x86_64/<build-id>/`, proceed to [RUN_VM.md](./RUN_VM.md) to boot a disposable copy or QCOW2 overlay in QEMU.
