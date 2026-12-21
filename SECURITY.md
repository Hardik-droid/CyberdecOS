# CyberDeck OS Security Policy and Threat Controls

CyberDeck OS is a pre-release (`v0.1.0-unreleased`, `BLOCKED_NOT_RELEASED`) native minimal Debian 13 (`trixie`) distribution. This document records enforced security invariants, current verification limits, and policies required before any release or physical-device operation.

---

## 1. Device Safety Non-Negotiables (Physical Hardware)

- **Zero tablet writes in Phases 00 through 09:** No flash, erase, format, unlock, relock, EDL write, partition resize, or bootloader modification is permitted.
- **Forbidden partitions (`config/targets/tablet-tbx304l.toml`):** Never write to `primary-bootloader`, `modem`, `efs`, `key-storage`, `persistent-calibration`, `gpt`, `rpm`, `trustzone`, or `radio`.
- **No cross-target images:** Never boot or flash `virtual-x86_64` kernels, `rootfs.ext4` bundles, generic ARM64 EFI images, or unrelated device images onto the Lenovo TB-X304L.
- **Config enforcement:** `scripts/windows/validate_configs.py` requires `safety.allow_flash = false` for both targets and forbids `qemu-direct-linux` on `tablet-tbx304l`.
- **Read-only Phase 10 discovery only:** `scripts/windows/Collect-DeviceDiagnostics.ps1` enforces a hardcoded read-only allowlist (single-key `getprop`, specific `/proc`/`/sys`/`/dev/block` reads, and `fastboot getvar`), bounded subprocess timeouts, single-device checks, and zero root escalation, reboot, blanket `getprop`, or `dumpsys`. Physical collection requires explicit user approval.

---

## 2. No Secrets or PII Policy

Never commit, print in CI logs, attach to screenshots, or store in example configs:
- Passwords, passphrases, default shared credentials, or SSH private keys.
- Access tokens, API keys, JWTs, or cloud credentials.
- Device serial numbers, Android IDs, IMEI/MEID/IMSI/ICCID/EID values.
- Real MAC addresses, BSSIDs, Wi-Fi SSIDs/PSKs, real home-network addresses, or personal email addresses.
- Raw packet captures or raw device diagnostic dumps.

Enforcement mechanisms:
- `.gitignore` excludes `artifacts/`, `work/`, `diagnostics/`, `recovery/`, `.env`, private keys, logs, and disk image files.
- `scripts/windows/Sanitize-Diagnostics.ps1` redacts known sensitive identifiers from local raw Phase 10 diagnostics into UTF-8 no-BOM outputs without modifying originals in place. Manual review is still required before sharing externally.
- `crates/core` network telemetry reads `/sys/class/net` traffic counters only and never opens `<iface>/address` (MAC addresses are not read or stored).
- `distro/overlay` and `scripts/linux/build-virtual.sh` create the non-root `cyber` account with a locked password (`passwd -l cyber`), zero hardcoded passwords, and zero production autologin.
- `config/settings.example.toml` uses XDG/relative paths (zero hardcoded `/home/cyber`) and forbids literal address/credential keys in `scripts/windows/validate_app_configs.py`.

---

## 3. Telemetry Daemon and Unix Socket Permission Model

- **Transport:** Local Unix domain socket only at `/run/cyberdeck/control.sock` (`DEFAULT_SOCKET_PATH`). No local TCP API is exposed by default.
- **Socket permissions:** `DaemonConfig::default()` sets `socket_mode: 0o660` and `DaemonConfig::validate()` rejects any permission mask granting world (`other`) access (`socket_mode & 0o007 != 0`).
- **Non-root execution:** `distro/packages/cyberdeck-daemon.service` runs `cyberdeckd` as dedicated unprivileged `User=cyberdeck` and `Group=cyberdeck` with `RuntimeDirectory=cyberdeck`, `RuntimeDirectoryMode=0750`, and `UMask=0117`. Interactive session users authorized to read metrics join the `cyberdeck` group.
- **Systemd hardening (`cyberdeck-daemon.service`):** `NoNewPrivileges=yes`, `PrivateTmp=yes`, `PrivateDevices=yes`, `ProtectSystem=strict`, `ProtectHome=yes`, `ProtectKernelTunables=yes`, `ProtectKernelModules=yes`, `ProtectKernelLogs=yes`, `ProtectControlGroups=yes`, `ProtectClock=yes`, `ProtectHostname=yes`, `RestrictAddressFamilies=AF_UNIX`, `RestrictNamespaces=yes`, `RestrictRealtime=yes`, `RestrictSUIDSGID=yes`, `LockPersonality=yes`, `MemoryDenyWriteExecute=yes`, empty `CapabilityBoundingSet=` and `AmbientCapabilities=`, and `SystemCallArchitectures=native`.
- **Non-root UI/shell:** The Rust + Slint shell (`cyberdeck-shell`) and launched applications run inside the unprivileged logged-in user session, never as `root`. Descriptor validation rejects `availability.run_as_root = true`.
- **Resource bounds:** Protocol v1 caps NDJSON frames at `MAX_MESSAGE_BYTES = 65536` (64 KiB), validates `request_id` (`1..=64` ASCII `[A-Za-z0-9._-]`), enforces `io_timeout` (default `3s`), `max_clients` (default `8`, max `64`), `max_requests_per_connection` (default `32`, max `1024`), and `sample_interval` (default `2s`, min `200ms`).
- **Verification note:** `#[cfg(target_os = "linux")]` Unix socket enforcement, `systemd-analyze verify`, and Debian package `postinst` permissions have **not** yet executed on Linux (`BLOCKED`).

---

## 4. No Arbitrary Shell API or Command Injection

- **Closed IPC contract (`crates/protocol/src/types.rs`):** Protocol v1 uses `#[serde(deny_unknown_fields)]` and permits only four actions: `ping`, `get_snapshot`, `get_version`, and `list_applications`. No remote shell or privileged command execution endpoint exists.
- **Application descriptors (`config/apps/schema.json` and `scripts/windows/validate_app_configs.py`):** Require absolute, non-traversal `exec_path` plus a fixed `args` array of strings. Shell-string fields (`command`, `cmd`, `shell`, `exec`, `cmdline`, `script`) and shell interpreter `-c` invocations are rejected.
- **Rust shell launcher (`crates/shell/src/launcher.rs`):** Rejects NUL bytes, whitespace, `..` traversal, and shell interpreters (`sh`, `bash`, `dash`, `zsh`, `ksh`, `fish`, `ash`, `cmd`, `powershell`, `pwsh`); spawns via `std::process::Command::new(path).args(args)`.
- **Power/network boundaries:** Power requests are designed to use `systemd-logind` over D-Bus with explicit user confirmation (`power.require_confirmation = true`); no `sudo` or raw shutdown wrapper fallback. Network management uses verified D-Bus providers only when installed.
- **SSH workflows (`Invoke-BuildBackend.ps1`, `docs/modules/DEV_WORKSTATION.md`, `docs/modules/HOME_LAB.md`):** Require `BatchMode=yes`, `StrictHostKeyChecking=yes`, bounded timeouts, and key-agent auth. Option injection (leading `-` aliases/hostnames) and disabling host-key verification are forbidden.
- **Docker caveat:** Access to `/var/run/docker.sock` is effectively root-equivalent. `home-lab.toml` keeps `docker_status_enabled = false` and forbids automatic `docker`-group membership.

---

## 5. Fail-Closed Build, Verification, and Release Guards

- **Source lock:** `scripts/linux/build-virtual.sh` and `scripts/windows/Invoke-BuildBackend.ps1` refuse to build unless `config/sources.lock.json` is valid JSON with `verification_status: "VERIFIED"` and `lock_ready_for_build: true`. Signed APT verification is enforced; `--no-check-gpg` and `--allow-unauthenticated` are forbidden in build execution.
- **Staging isolation:** `build-virtual.sh` prevents guest service starts via `/usr/sbin/policy-rc.d`, removes `policy-rc.d` before packaging, creates `rootfs.ext4` via `mke2fs -t ext4 -d` on a regular file (never touching block devices), and refuses to delete `STAGING_ROOT` if any tracked mount remains active or unverified.
- **CI workflow permissions:** `.github/workflows/validate.yml` and `.github/workflows/build-virtual.yml` are `workflow_dispatch`-only with `permissions: contents: read`, explicit job timeouts, and dispatch inputs passed via `env:` (no direct `${{ inputs.* }}` shell interpolation). Live commit-SHA pinning for actions remains a pre-dispatch `BLOCKER`.
- **Bundle verification:** `scripts/linux/verify-artifacts.sh`, `scripts/ci/qemu_smoke.py`, and `Invoke-BuildBackend.ps1` reject missing files, extra unexpected payloads, symlinks, subdirectories, duplicate names, path traversal, wrong targets/architectures, forbidden executable manifest fields, size mismatches, and SHA-256 mismatches before launching QEMU or copying artifacts into `artifacts/`.
- **Post-run integrity:** Both `Start-Virtual.ps1` and `qemu_smoke.py` run QEMU against disposable copies/overlays with `-nic none` and re-hash the original bundle afterward.
- **Release guard:** Publication requires explicit user authorization. Current release state is `BLOCKED_NOT_RELEASED`.

---

## 6. Authorized-Lab-Only Security Toolkit Policy (`08A`)

- Optional `config/profiles/security.toml` is strictly excluded from `console.toml` and `desktop.toml`.
- Active diagnostics run **only** against user-defined targets inside an authorized lab scope, with explicit confirmation showing the validated target, binary path, and fixed argument array.
- Automatic discovery, background subnet scanning, external/unauthorized attacks, exploit automation, and credential-stuffing launchers are prohibited.
- Live packet capture requires privilege separation (e.g., `dumpcap` capture group or narrowly scoped helper, never running the UI as root), bounded file size/packet count, bounded log output, and reliable stop/cancel controls. Automated tests use synthetic offline `.pcap` fixtures only.
- External Wi-Fi monitor mode and packet injection are explicitly `UNTESTED`.

---

## 7. Dependency Scanning Status and Limits

- **Scan status:** `NOT_RUN` (no automated vulnerability or CVE scan has been executed against Rust crates or Debian packages).
- **Scanner database date:** `null` (recorded in [compatibility.json](./compatibility.json)).
- **Available lockfiles:** `Cargo.lock` (11 locked packages for core/protocol/daemon/ctl) and `crates/shell/Cargo.lock` (524 locked packages for the standalone Slint shell) exist for future `cargo audit` / `cargo deny` style checks once an authorized scanner environment and database are available.
- **Debian package lock gap:** `config/sources.lock.json` is `UNVERIFIED`, so Debian 13 (`trixie`) `.deb` CVE scanning (e.g., against Debian Security Tracker / pinned package manifests) cannot run until Phase 01 and Phase 02 complete.
- **Known limits:** Static regex scans and offline unit tests cannot replace live CVE scanning, GPG signature verification with `debian-archive-keyring`, Linux sandbox testing, or penetration testing of the booted OS image.

---

## 8. Licensing Status

No root `LICENSE` file has been selected yet, while `crates/shell/Cargo.toml` selects `GPL-3.0-only` for `slint = "=1.19.0"`. License compliance review is required before distributing binaries or images.

---

## 9. Reporting Issues

This repository is currently private/local with no published security contact address. Do not post secrets, raw device identifiers, packet captures, or real network data into repository files, phase reports, or issue trackers.
