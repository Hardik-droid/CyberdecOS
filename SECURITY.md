# CyberDeck OS Security Policy and Threat Controls

CyberDeck OS is a pre-release (`v0.1.0-unreleased`, `BLOCKED_NOT_RELEASED`) native minimal Debian 13 (`trixie` `13.8`) distribution. The `virtual-x86_64` edition has passed CI build, smoke, IPC, desktop, and app/settings VM gates (Phases 00–06), while optional module VM gates (Phases 07–08), automated CVE scanning, root licensing, and physical tablet support (`tablet-tbx304l`) remain incomplete or blocked.

---

## 1. Device Safety Non-Negotiables (Physical Hardware)

- **Zero tablet writes in Phases 00 through 09:** No flash, erase, format, unlock, relock, EDL write, partition resize, or bootloader modification is permitted.
- **Forbidden partitions (`config/targets/tablet-tbx304l.toml`):** Never write to `primary-bootloader`, `modem`, `efs`, `key-storage`, `persistent-calibration`, `gpt`, `rpm`, `trustzone`, or `radio`.
- **No cross-target images:** Never boot or flash `virtual-x86_64` kernels, `rootfs.ext4` bundles, generic ARM64 EFI images, or unrelated device images onto the Lenovo TB-X304L.
- **Config enforcement:** `scripts/windows/validate_configs.py` requires `safety.allow_flash = false` for both targets and forbids `qemu-direct-linux` on `tablet-tbx304l`.
- **Read-only Phase 10 discovery only:** `scripts/windows/Collect-DeviceDiagnostics.ps1` enforces a hardcoded read-only allowlist, bounded subprocess timeouts, single-device checks, and zero root escalation, reboot, blanket `getprop`, or `dumpsys`. Physical collection requires explicit user approval.

---

## 2. No Secrets, Default Passwords, or PII Policy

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
- `build-virtual.sh` creates non-root `cyber` with a locked password (`passwd -l cyber`), zero hardcoded passwords, and zero production autologin.
- Interactive dev login provisioning (`Start-Virtual.ps1 -ConfigureDevLogin` + `distro/init/cyberdeck-dev-login.{service,sh}`) prompts twice via `Read-Host -AsSecureString`, zeroes BSTR/byte buffers in `finally`, pipes plaintext only via stdin to `openssl passwd -6 -stdin`, writes a 1 MiB zero-padded `dev-auth.raw` protected by NTFS ACL `*(SID):(R,W,D)`, attaches it read-only via `virtio-blk-pci` (`serial=cddevauth`), validates header `CYBERDECK_DEV_AUTH_V1` and `^cyber:\$(6|y)\$...` (rejecting `root` and metacharacters), pipes to `chpasswd -e` without echoing the hash, and unconditionally zeroes + deletes `dev-auth.raw` in `finally` (even when `-KeepOverlay` is set).
- `config/settings.example.toml` uses XDG/relative paths (zero hardcoded `/home/cyber`) and forbids literal address/credential keys in `scripts/windows/validate_app_configs.py`.

---

## 3. Telemetry Daemon and Unix Socket Permission Model

- **Transport:** Local Unix domain socket only at `/run/cyberdeck/control.sock` (`DEFAULT_SOCKET_PATH`). No local TCP API is exposed by default.
- **Socket permissions:** `DaemonConfig::default()` sets `socket_mode: 0o660` and `DaemonConfig::validate()` rejects any permission mask granting world (`other`) access (`socket_mode & 0o007 != 0`).
- **Non-root execution:** `distro/packages/cyberdeck-daemon.service` runs `cyberdeckd` as dedicated unprivileged `User=cyberdeck` and `Group=cyberdeck` with `RuntimeDirectory=cyberdeck`, `RuntimeDirectoryMode=0750`, and `UMask=0117`. Authorized session users (`cyber`) join the `cyberdeck` group.
- **Systemd hardening (`cyberdeck-daemon.service`):** `NoNewPrivileges=yes`, `PrivateTmp=yes`, `PrivateDevices=yes`, `ProtectSystem=strict`, `ProtectHome=yes`, `ProtectKernelTunables=yes`, `ProtectKernelModules=yes`, `ProtectKernelLogs=yes`, `ProtectControlGroups=yes`, `ProtectClock=yes`, `ProtectHostname=yes`, `RestrictAddressFamilies=AF_UNIX`, `RestrictNamespaces=yes`, `RestrictRealtime=yes`, `RestrictSUIDSGID=yes`, `LockPersonality=yes`, `MemoryDenyWriteExecute=yes`, empty `CapabilityBoundingSet=` and `AmbientCapabilities=`, and `SystemCallArchitectures=native`.
- **Non-root UI/shell:** `cyberdeck-shell` and launched apps run inside the unprivileged `cyber` session, never as `root`. Descriptor validation rejects `availability.run_as_root = true`.
- **Resource bounds:** Protocol v1 caps NDJSON frames at `MAX_MESSAGE_BYTES = 65536` (64 KiB), validates `request_id` (`1..=64` ASCII `[A-Za-z0-9._-]`), enforces `io_timeout` (default `3s`), `max_clients` (default `8`, max `64`), `max_requests_per_connection` (default `32`, max `1024`), and `sample_interval` (default `2s`, min `200ms`).
- **Verification status:** `PASS` on Debian 13 `amd64` Linux (GitHub Actions runs `50787392049` and `50803039673`, plus local QEMU 11.2.0 boots): `linux_socket_tests.rs`, `dpkg-shlibdeps`, `dpkg-deb`, `systemd-analyze verify`, non-root `cyberdeckd` UID, `/run/cyberdeck` `0750` / `control.sock` `0660`, unauthorized `nobody` denial, authorized `cyber` IPC, and `cyberdeck-daemon.service` restart recovery all passed.

---

## 4. No Arbitrary Shell API or Command Injection

- **Closed IPC contract (`crates/protocol/src/types.rs`):** Protocol v1 uses `#[serde(deny_unknown_fields)]` and permits only four actions: `ping`, `get_snapshot`, `get_version`, and `list_applications`. No remote shell or privileged command execution endpoint exists.
- **Application descriptors (`config/apps/schema.json`, `crates/daemon/src/apps.rs`, `scripts/windows/validate_app_configs.py`):** Require absolute, non-traversal `exec_path` plus a fixed `args` array of strings. Shell-string fields (`command`, `cmd`, `shell`, `exec`, `cmdline`, `script`) and shell interpreter `-c` invocations are rejected.
- **Rust shell launcher (`crates/shell/src/launcher.rs`):** Rejects NUL bytes, whitespace, `..` traversal, and shell interpreters (`sh`, `bash`, `dash`, `zsh`, `ksh`, `fish`, `ash`, `cmd`, `powershell`, `pwsh`); spawns via `std::process::Command::new(path).args(args)`.
- **Files, Settings, Power, and Network boundaries (Phase 06):** `files.rs` enforces traversal/symlink-safe shortcuts; `settings.rs` writes atomically (`tmp` + `sync_all` + `0o600` + `rename`) preserving prior valid files on error; `power.rs` calls `systemd-logind` via fixed `busctl` arguments with confirmation (honestly reporting `N/A` when minimal Debian 13 omits `polkitd` or lacks an active seat); `network.rs` detects D-Bus providers honestly without fake state.
- **Gaming boundary (Phase 07):** `gaming.rs` restricts `games.toml` to canonicalized paths under `library_root` (rejecting traversal/symlink escapes), restricts RetroArch cores to a fixed allowlist, and launches with fixed argv (`-L <core_so> -- <rom_path>`). Zero ROMs or BIOS files are distributed.
- **SSH & Docker boundaries (Phase 08B/08C):** `homelab.rs` and `Invoke-BuildBackend.ps1` enforce `BatchMode=yes`, `StrictHostKeyChecking=yes`, bounded timeouts, and key-agent auth; raw passwords and leading-`-` option injection are rejected. `/var/run/docker.sock` is root-equivalent; `home-lab.toml` keeps `docker_status_enabled = false` and forbids automatic `docker`-group membership.

---

## 5. Fail-Closed Build, Verification, and Release Guards

- **Source lock:** `config/sources.lock.json` is cryptographically verified (`gpgv` against snapshot-extracted `debian-archive-keyring.gpg` across all 3 frozen `snapshot.debian.org` `InRelease` files). Builders refuse unverified/malformed/duplicate-key locks and forbid `--no-check-gpg` or `--allow-unauthenticated`.
- **Staging isolation:** `build-virtual.sh` keeps `/usr/sbin/policy-rc.d` active throughout APT/dpkg staging, removes it before packaging, builds `rootfs.ext4` via `mke2fs -t ext4 -d` on a regular file (never touching block devices), and refuses to delete `STAGING_ROOT` if any tracked mount remains active or unverified.
- **CI workflow permissions:** `.github/workflows/validate.yml` (`push: branches: [main]` + `workflow_dispatch`) and `.github/workflows/build-virtual.yml` (`push: tags: ['virtual-build-*']` + `workflow_dispatch`) use `permissions: contents: read`, explicit job timeouts, inputs passed strictly via `env:` (zero `${{ inputs.* }}` inside `run:`), and only live-verified `node24` `v6` 40-char commit SHAs (`actions/checkout@d23441a48e516b6c34aea4fa41551a30e30af803`, `actions/upload-artifact@b7c566a772e6b6bfb58ed0dc250532a479d7789f`). `actions/download-artifact@v6` (`node20`) is unused.
- **Bundle & smoke verification:** `verify-artifacts.sh`, `qemu_smoke.py`, and `Invoke-BuildBackend.ps1` reject missing files, extra unexpected payloads, symlinks, subdirectories, duplicate names, path traversal, wrong targets/architectures, size mismatches, and SHA-256 mismatches before launching QEMU or accepting artifacts.
- **Post-run integrity:** `Start-Virtual.ps1`, `qemu_smoke.py`, and `measure_vm.py` run QEMU against disposable copies/overlays with `-nic none` (and optional local-only QMP `AF_UNIX` / `127.0.0.1` loopback exclusively when `--capture-screendump` is passed) and re-hash the original bundle afterward.
- **Release guard:** Publication requires explicit user authorization. Current release state is `BLOCKED_NOT_RELEASED`.

---

## 6. Authorized-Lab-Only Security Toolkit Policy (`08A`)

- Optional `config/profiles/security.toml` is strictly excluded from `console.toml` and `desktop.toml`.
- `crates/shell/src/security.rs` enforces `validate_lab_target()`, confirmation-gated `build_nmap_probe_argv()`, and path/symlink-bounded `build_tcpdump_offline_argv()` (`MAX_CAPTURE_PACKETS = 1000`).
- Automatic discovery, background subnet scanning, external/unauthorized attacks, exploit automation, and credential-stuffing launchers are prohibited.
- Live packet capture requires privilege separation (never running the UI as root), bounded file size/packet count, bounded log output, and reliable stop/cancel controls. Automated VM testing of `08A` remains `BLOCKED`.
- External Wi-Fi monitor mode and packet injection are explicitly `UNTESTED`.

---

## 7. Dependency Scanning Status and Limits

- **Scan status:** `NOT_RUN` (no automated CVE/vulnerability scanner such as `cargo audit`, `cargo deny`, `trivy`, or `grype` has executed against the lockfiles or built Debian rootfs images in this environment).
- **Scanner database date:** `null` (recorded in [compatibility.json](./compatibility.json)).
- **Available lockfiles & manifests for future CVE scanning:**
  - `Cargo.lock`: **15** locked packages (`cyberdeck-core`, `cyberdeck-protocol`, `cyberdeck-daemon`, `cyberdeck-ctl`, and transitive crates).
  - `crates/shell/Cargo.lock`: **527** locked packages (standalone Slint shell workspace).
  - `artifacts/virtual-x86_64/virtual-x86_64-20261221T124305Z-e2461d3d1cf0/package-manifest.txt`: **106** installed Debian 13 `trixie` `amd64` packages (`console`).
  - `artifacts/virtual-x86_64/virtual-x86_64-20261221T125227Z-e2461d3d1cf0/package-manifest.txt`: **274** installed Debian 13 `trixie` `amd64` packages (`desktop`).
- **Known limits:** Frozen `snapshot.debian.org` repositories (`20261220T204557Z` / `20261220T231429Z`) freeze package versions as of 2026-12-20; newly disclosed CVEs after that snapshot date are **not** automatically patched without bumping and re-verifying `config/sources.lock.json`. Static regex scans, unit tests, and `gpgv` signature verification prove provenance and integrity, **not** absence of vulnerabilities.

---

## 8. Licensing Status

No repository root `LICENSE` file has been selected yet, while `crates/shell/Cargo.toml` selects `GPL-3.0-only` for `slint = "=1.19.0"` (dual-licensed `GPL-3.0-only OR LicenseRef-Slint-Royalty-free-2.0`). License compliance review across root code, `GPL-3.0-only` shell, and bundled Debian packages is required before distributing binaries or images.

---

## 9. Reporting Issues

This repository is currently local/pre-release with no published security contact address. Do not post secrets, raw device identifiers, packet captures, or real network data into repository files, phase reports, or issue trackers.
