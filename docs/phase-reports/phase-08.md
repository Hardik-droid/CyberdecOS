# Phase 08 — Security, Developer, and Home Lab Modules
Status: BLOCKED (Rust 08A/08B/08C modules, Debian 13 snapshot verification of all 21 packages, and 17/17 Rust unit tests PASS; live VM loopback/pcap, C/Rust/Python compile/ABI, controlled SSH, and Wi-Fi monitor-mode checks remain pending/untested)
Target: `virtual-x86_64` (`phase08-modules` branch), `tablet-tbx304l` (`NOT_STARTED`, untouched)

## Phase 08 Implementation (`2026-12-21T18:34:00Z`)
- **08A Authorized Security Toolkit (`crates/shell/src/security.rs`):**
  - Tool probe (`nmap`, `tcpdump`, `tshark`, `dig`, `ip`, `openssl`, `curl`), strict `validate_lab_target()`, confirmation-gated `build_nmap_probe_argv()`, path/symlink-bounded `build_tcpdump_offline_argv()` (`MAX_CAPTURE_PACKETS = 1000`), and honest `WIFI_MONITOR_MODE_STATUS = "UNTESTED"` / `WIFI_PACKET_INJECTION_STATUS = "UNTESTED"`.
- **08B Developer Workstation (`crates/shell/src/dev.rs`):**
  - Toolchain probe (`rustc`, `cargo`, `go`, `gcc`, `g++`, `make`, `python3`, `git`, `nvim`, `pkgconf`), `list_projects()` supporting spaces in directory names and rejecting `..` traversal/symlink escapes, and fixed-argv `foot` + `nvim` launch helper.
- **08C Home Lab Client (`crates/shell/src/homelab.rs`):**
  - Versioned `hosts.toml` (`schema_version = 1`) parser/validator and atomic save (`0o600` + `sync_all` + `rename`), rejecting disabled `StrictHostKeyChecking`, raw password keys, invalid hostnames/ports, and duplicate IDs; fixed-argv read-only OpenSSH commands (`BatchMode=yes`, `ConnectTimeout=5`).
- **Debian 13 (`trixie`) Snapshot Probe (`20261220T204557Z`, `main/binary-amd64`):**
  - All 21 packages verified present in `main`: `bind9-dnsutils` (`1:9.20.30-1~deb13u1`), `cargo` (`1.85.1+dfsg1-1+deb13u1`), `curl` (`8.14.1-2+deb13u7`), `docker-cli` (`26.1.5+dfsg1-9+deb13u1+b1`), `g++` (`4:14.2.0-1`), `gcc` (`4:14.2.0-1`), `git` (`1:2.47.3-0+deb13u1`), `golang-go` (`2:1.24~2`), `iproute2` (`6.15.0-1`), `make` (`4.4.1-2`), `neovim` (`0.10.4-8+deb13u1`), `nmap` (`7.95+dfsg-3`), `openssh-client` (`1:10.0p1-7+deb13u4`), `openssl` (`3.5.9-1~deb13u1`), `pkg-config` (`1.8.1-4`), `pkgconf` (`1.8.1-4`), `python3` (`3.13.5-1`), `rustc` (`1.85.1+dfsg1-1+deb13u1`), `tcpdump` (`4.99.5-2`), `tshark` (`4.4.19-0+deb13u1`), `wireshark-common` (`4.4.19-0+deb13u1`).

## Earlier prep report (historical)
Source commit: none (repository has 0 commits; no commits made)
Environment: Windows 11 Home, Windows PowerShell 5.1, Python 3.13.7 (`py -3`), no WSL, no Docker Desktop, no QEMU/Linux builder, no authorized lab/home-lab hosts, no tablet access

## Sub-Module Status Summary
- **08A — Authorized Security Toolkit:** `BLOCKED` (profile + spec complete; package lock, VM loopback/offline pcap tests, and privilege-separated capture verification blocked; Wi-Fi monitor-mode/injection `UNTESTED`).
- **08B — Developer Workstation:** `BLOCKED` (profile + spec complete; package lock, VM compile/run smoke tests, `glibc` ABI verification, and remote SSH offload blocked).
- **08C — Home Lab Client:** `BLOCKED` (profile + spec complete; host-record parser/launcher unit tests `NOT_STARTED`; live SSH and optional Docker read-only checks `UNTESTED`).

## What changed
Created versioned optional profiles for Phases 08A, 08B, and 08C plus concrete design and operational specifications. No active scanning, packet capture, remote SSH connection, compiler invocation, or Docker command was executed.

All Debian 13 (`trixie`) package candidates carry `lock_status = "PENDING_PHASE_01_VERIFICATION"`; no package versions or installed sizes were fabricated. Optional packages remain strictly excluded from `console.toml` and `desktop.toml`.

## Files changed
- `config/profiles/security.toml` (Phase 08A optional authorized security toolkit profile)
- `config/profiles/dev.toml` (Phase 08B optional developer workstation profile)
- `config/profiles/home-lab.toml` (Phase 08C optional home-lab client profile)
- `docs/modules/SECURITY_TOOLKIT.md` (Phase 08A design & operational spec)
- `docs/modules/DEV_WORKSTATION.md` (Phase 08B design & operational spec)
- `docs/modules/HOME_LAB.md` (Phase 08C design & operational spec)
- `docs/phase-reports/phase-08.md` (this report)

(Shared profiles `console.toml`, `desktop.toml`, and `full.toml` were created in the same owned slice and documented in [phase-07.md](./phase-07.md).)

## Actual commands and results
- Command: `py -3 -` inline stdlib `tomllib` validation script verifying all 7 `config/profiles/*.toml` files (schema, `profile_id` match, Debian 13 `trixie`, `PENDING_PHASE_01_VERIFICATION` on every package, zero `version`/`installed_size_bytes` fields, zero placeholder strings, acyclic `extends`, disjoint `console`/`desktop`/optional package sets, `allow_flash = false` & `requires_authorization = true`, module-specific safety flags for `security`, `dev`, `home-lab`, LF line endings, no trailing whitespace, no IPv4/email patterns across profiles and `docs/modules/*.md`)
  - Environment: Windows 11 Home / PowerShell 5.1 / Python 3.13.7
  - Timestamp: `2026-12-21T01:27:24Z`
  - Exit code: `0`
  - Evidence path: inline stdout capture (no file written outside owned paths)
  - Outcome: `PASS` (`PROFILE_VALIDATION_OK profiles=7 package_entries=59 console_pkgs=9 desktop_pkgs=9 unique_optional_pkgs=35 docs_checked=4`)
- Command: `py -3 --version`
  - Environment: Windows 11 Home / PowerShell 5.1
  - Exit code: `0`
  - Evidence path: stdout (`Python 3.13.7`)
  - Outcome: `PASS`

## Negative/regression tests
- Base-profile contamination check (asserting `console.toml` and `desktop.toml` contain zero packages from `gaming`, `security`, `dev`, or `home-lab`): `PASS`.
- Safety flag assertions for `security.toml` (`allow_auto_scan = false`, `allow_external_attacks = false`, `live_capture_requires_privilege_separation = true`, `default_root_capture = false`, `expose_captures_in_ci = false`, `wifi_monitor_mode_status = "UNTESTED"`, `wifi_packet_injection_status = "UNTESTED"`): `PASS`.
- Safety flag assertions for `dev.toml` (`allow_arbitrary_shell_strings = false`, `require_strict_host_key_checking = true`, `allow_raw_passwords = false`, `remote_offload_requires_explicit_ssh_host = true`): `PASS`.
- Safety flag assertions for `home-lab.toml` (`allow_raw_passwords = false`, `allow_disable_host_key_checking = false`, `allow_auto_discovery = false`, `allow_docker_socket_auto_grant = false`, `allow_web_arbitrary_command_api = false`, `require_bounded_command_timeouts = true`, `read_only_status_commands_only = true`): `PASS`.
- Runtime negative tests (invalid target rejection, missing binary, capture cancellation, paths with spaces, unknown SSH host key, wrong credentials, timeout): `NOT_STARTED` / `BLOCKED` pending Phase 08 implementation and Phase 06 VM / controlled local SSH harness.

## Artifact names and verified digests
None. No Debian package, offline `.pcap` fixture, compiled Linux ELF binary, or remote SSH configuration was produced in this prep slice.

## Runtime evidence
| Sub-Module | Gate | Status | Reason |
| --- | --- | --- | --- |
| 08A | Debian 13 `trixie` security candidate lock (`amd64`/`arm64`) | `BLOCKED` | Pending Phase 01 Linux builder |
| 08A | Loopback & offline `.pcap` fixture analysis | `BLOCKED` | Pending Phase 06 VM + synthetic fixture |
| 08A | Privilege-separated capture & cancel/timeout checks | `BLOCKED` | Pending Phase 06 VM |
| 08A | External Wi-Fi monitor-mode & packet injection | `UNTESTED` | No authorized hardware adapter test performed |
| 08B | Debian 13 `trixie` dev candidate lock (`amd64`/`arm64`) | `BLOCKED` | Pending Phase 01 Linux builder |
| 08B | Tiny C/Rust + Python compile/run inside VM | `BLOCKED` | Pending Phase 06 VM + installed toolchain |
| 08B | Debian `glibc` ABI verification (`file`/`readelf -V`) | `BLOCKED` | Pending Linux ELF build output |
| 08B | Remote SSH build offload | `BLOCKED` | No authorized remote SSH builder configured |
| 08C | Host-record validation & status parser unit tests | `NOT_STARTED` | Requires Phase 08C client implementation |
| 08C | Controlled local SSH tests (offline/timeout/host-key/auth) | `NOT_STARTED` | Pending Phase 06 VM / local test harness |
| 08C | Live read-only status against authorized server | `UNTESTED` | No authorized home-lab host configured |
| 08C | Optional Docker read-only status | `UNTESTED` | Disabled by default; Docker socket is privileged |

## Known limitations and untested claims
- All package names (including `pkgconf` vs `pkg-config`, `bind9-dnsutils`, `wireshark-common`, and `docker-cli`) are unverified candidates awaiting Phase 01 Debian 13 (`trixie`) resolution.
- No network traffic, scanning, capture, SSH handshake, or container query was executed.
- `STATE.json` was intentionally not updated here (outside this worker's ownership).

## Safety review
- `allow_flash = false` and `requires_authorization = true` enforced on all profiles.
- No passwords, private keys, API tokens, real IP addresses, MAC addresses, device IDs, or email addresses appear in any profile or doc.
- Prohibited patterns explicitly barred in configs and specs: auto-scanning, external attacks, broad root capture, disabling `StrictHostKeyChecking`, auto-granting Docker socket access, and web-based arbitrary command APIs.
- Zero tablet commands executed.

## Decisions and tradeoffs
- Kept `security`, `dev`, and `home-lab` as separate optional profiles layered on `desktop` so users install only needed tool groups without inflating the base image.
- Avoided bundling Docker daemon (`docker.io`) on client targets; listed only `docker-cli` as an optional `required = false` candidate with an explicit root-equivalent privilege warning.
- Omitted unverified versions and sizes rather than inserting placeholders.

## Next exact action
Complete Phase 01 (`config/sources.lock.json` on a verified Linux builder) and Phases 02–06 (`virtual-x86_64` VM). Then verify exact Debian 13 (`trixie`) package names/versions for `security.toml`, `dev.toml`, and `home-lab.toml`, implement typed non-shell launch/parser helpers with unit tests, run offline `.pcap` + loopback checks (08A), tiny C/Rust/Python + `readelf` ABI checks (08B), and controlled SSH negative/positive tests (08C) against an authorized test host.
