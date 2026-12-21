# Phase 04 Report — Rust Core and Real Telemetry

## Clean Linux CI & Local Recovery Verification — PASS

- **GitHub Actions Run:** `50787392049` (`virtual-build-008`, commit `677c2c1a248a`, job `phase04-console`, `3m 24s`, `2026-12-21T11:12:41Z`)
- **Console Artifact:** `artifacts/virtual-x86_64/virtual-x86_64-20261221T111046Z-677c2c1a248a` (`cyberdeck-virtual-x86_64-console-50787392049.zip`, `321,940,526` B)
- **Debian Package:** `cyberdeck-telemetry_0.1.0_amd64.deb` (`403,892` B, built cleanly via `scripts/linux/build-telemetry-deb.sh` with `dpkg-shlibdeps` and `systemd-analyze verify`)
- **Verified Smoke Markers:** `CYBERDECK_PHASE04_OK:virtual-x86_64-20261221T111046Z-677c2c1a248a` (CI `31.06s`, `45,495` B serial log) and local Windows 11 QEMU 11.2.0 console recovery boot (`CYBERDECK_BOOT_OK:virtual-x86_64-20261221T111046Z-677c2c1a248a`, `35s`, `source_integrity_preserved: true`).

## Local QEMU verification — PASS

The development artifact at `artifacts/virtual-x86_64/console-dev04` derives from the original Phase 03 bundle. Rust debug binaries were cross-linked using rust-lld, the guest libraries and a temporary startup object. The Debian guest packaged them with dpkg-deb and installed the service. This verifies the development runtime. The release packaging workflow still needs a clean Linux build.

All three Linux socket tests passed. The smoke unit verified service UID, socket permissions, denial to nobody, CLI commands, RAM and uptime against procfs, null battery, daemon restart and systemd unit verification. A normal boot of the derived artifact emitted `CYBERDECK_PHASE04_OK:console-dev04`. A random password delivered via a read-only virtio disk authenticated cyber through the serial login prompt. The CLI returned pong and fb0 reported 1280,800.

In a separate idle run on the same 2-vCPU TCG configuration, aggregate busy ticks increased by 22 and idle ticks by 2836 over 15 seconds. Guest CPU averaged 0.77%. MemTotal minus MemAvailable was 180092 KiB (175.9 MiB). Daemon RSS was 3120 KiB. These are console measurements. Logs and commands are indexed in STATE.json. An earlier staging attempt hit a busy remount and was isolated under work/local04/failed-stage. The delivered image was staged afresh and powered off normally.

Next step is Phase 05 Linux compilation.

## Earlier host-only report (superseded)

- **Date (UTC):** `2026-12-21T01:32:56Z`
- **Overall Phase Status:** `BLOCKED`
  - **Windows host compile, lint, and unit/fixture tests:** `PASS`
  - **Linux build, `#[cfg(target_os = "linux")]` socket tests, ELF/glibc inspection, `.deb` packaging, `systemd-analyze verify`, and live VM telemetry gate:** `BLOCKED` (no Linux builder/CI runner, no Phase 02/03 virtual-x86_64 VM artifacts, no WSL/Docker Desktop)
- **Host Environment:** Windows 11 Home, Windows PowerShell 5.1, `rustc 1.97.1 (8bab26f4f 2026-07-14)`, `cargo 1.97.1 (c980f4866 2026-06-30)`, `rustfmt 1.9.0-stable`, `clippy 0.1.97` (`RUSTUP_TOOLCHAIN=stable`, matching `rust-toolchain.toml`'s `1.97.1` pin).
- **Target Scope:** `virtual-x86_64` (shared portable code, no tablet/hardware assumptions, zero tablet interaction).
- **Workspace Commits:** None created or pushed. `STATE.json` was not modified by this track.

## Summary of Implemented Files

### Workspace root
- `Cargo.toml` — Workspace members `crates/core`, `crates/protocol`, `crates/daemon`, `crates/ctl` (`exclude = ["crates/shell"]` so Phase 05 standalone shell stays isolated). Only external dependencies: `serde = "1.0.230"` (`derive`) and `serde_json = "1.0.157"`. Sets `publish = false`, `unsafe_code = "forbid"`, `missing_debug_implementations = "warn"`, and `clippy::all = "warn"`.
- `Cargo.lock` — Generated and locked (`11` total packages; zero async runtime, zero heavy CLI framework).

### `crates/core` (`cyberdeck-core`)
- `crates/core/Cargo.toml`, `src/lib.rs`, `src/error.rs`, `src/model.rs`, `src/source.rs`, `src/parsers.rs`, `src/sampler.rs`
- `SystemSnapshot` schema v1: `schema_version`, `sampled_at_unix_ms`, `cpu_percent`, `memory_total_bytes`, `memory_available_bytes`, `uptime_seconds`, `battery_percent`, `temperature_celsius`, `network: Vec<NetworkInterface>`, `warnings: Vec<String>`.
- Typed `TelemetryError` / `ErrorKind`: `absent`, `unreadable`, `malformed`, `stale`, `unsupported`, `invalid_state`, `io`. Missing hardware produces `None` (JSON `null`); zero random or default fake telemetry.
- Injectable `SystemSource` (with bounded UTF-8 reads: 256 KiB for `/proc/*`, 4 KiB for `/sys/*`, traversal rejection) and `Clock` trait (`RealClock` in production, `FakeClock` in tests). `SystemSource::live()` fails closed with `ErrorKind::Unsupported` on non-Linux hosts.
- Parsers:
  - `/proc/stat`: aggregate `cpu` row only (rejects duplicates / `cpu0`-only), validates optional `guest` / `guest_nice` without double counting, checked additions for overflow, two-sample delta handling first sample (`None`), zero delta, and decreasing counter resets.
  - `/proc/meminfo`: strict `kB` unit check, checked `kib * 1024`, rejects duplicate keys and `MemAvailable > MemTotal`; absent `MemAvailable` remains explicitly `None` with warning (no silent formula substitution).
  - `/proc/uptime`: strict two-field unsigned nonnegative decimal parser (integer seconds `u64`, rejects negative / `NaN` / `inf` / overflow).
  - `/sys/class/power_supply`: selects `type=Battery` (skips `Mains`/`USB` and `scope=Device` peripheral batteries), validates `0..=100`, averages multiple system batteries via `checked_div`; absent directory or no battery returns `Ok((None, []))` cleanly.
  - `/sys/class/thermal`: `thermal_zone*` only (skips `cooling_device*`), prioritizes CPU/SoC package zones (`x86_pkg_temp`, `coretemp`, `k10temp`, `cpu-thermal`, `cpu_thermal`, `soc-thermal`, `soc_thermal`) over `acpitz`, skips unrecognized peripheral zones (for example `iwlwifi_1`), validates milli-Celsius range `[-55000, 150000]`.
  - `/sys/class/net`: safe interface names, optional `operstate` sanitized, `statistics/rx_bytes` and `tx_bytes`, monotonic byte/s deltas, counter reset detection, and interface add/remove handling. Never opens `<iface>/address` (no MAC addresses read or stored).
- Tests: `crates/core/tests/telemetry_fixtures.rs` (9 tests passed on Windows).

### `crates/protocol` (`cyberdeck-protocol`)
- `crates/protocol/Cargo.toml`, `src/lib.rs`, `src/types.rs`, `src/framing.rs`
- Versioned newline-delimited JSON protocol v1 (`PROTOCOL_VERSION = 1`, `MAX_MESSAGE_BYTES = 65_536`, `DEFAULT_SOCKET_PATH = "/run/cyberdeck/control.sock"`).
- Request uses `#[serde(deny_unknown_fields)]` with `request_id` (1..=64 ASCII `[A-Za-z0-9._-]`), `version`, `action`, optional `arguments` (empty/null/omitted only in v1).
- Closed `Action` enum: `ping`, `get_snapshot`, `get_version`, `list_applications` (zero arbitrary command execution).
- Response enforces mutual exclusion between `ok`, `data`, and `error`; `ResponseData` tagged by `type` (`pong`, `snapshot`, `version`, `applications`).
- `read_bounded_line` reads via `BufRead::fill_buf` enforcing `MAX_MESSAGE_BYTES` without unbounded allocation on unterminated streams.
- Tests: `crates/protocol/tests/protocol_tests.rs` (4 tests passed on Windows).

### `crates/daemon` (`cyberdeckd`)
- `crates/daemon/Cargo.toml`, `src/lib.rs`, `src/config.rs`, `src/cache.rs`, `src/handler.rs`, `src/server.rs`, `src/main.rs`
- `SharedSnapshotCache`: populated by a single background sampler loop at `sample_interval` (default `2s`, min `200ms`); clients read cached snapshots with monotonic staleness checks (`max_sample_age`, default `10s`) rather than per-widget polling.
- `handle_request_line`: serves `ping`, `get_snapshot`, `get_version`, and honest empty `list_applications` (`[]` until Phase 06 integrates verified app descriptors).
- `DaemonConfig::validate`: rejects empty socket paths, invalid bounds, and any world (`0o007`) socket permission bits (default `0o660`).
- `#[cfg(target_os = "linux")]` Unix socket listener: verifies parent directory exists, refuses to unlink non-socket paths before bind, applies `0o660` permissions immediately, nonblocking accept loop checking `Arc<AtomicBool>` shutdown flag, RAII-guarded `max_clients` concurrency limit (default `8`, max `64`, returns `busy` when saturated), per-connection read/write timeouts (default `3s`), bounded requests per connection (`32`), removes socket on clean exit.
- `#[cfg(not(target_os = "linux"))]` compile guard: returns explicit `DaemonError::UnsupportedPlatform` and exits code `2` on Windows.
- Tests: `crates/daemon/tests/daemon_tests.rs` (4 tests passed on Windows); `crates/daemon/tests/linux_socket_tests.rs` (`#![cfg(target_os = "linux")]`, 2 integration tests **not compiled or executed on Windows**).

### `crates/ctl` (`cyberdeckctl`)
- `crates/ctl/Cargo.toml`, `src/lib.rs`, `src/main.rs`
- Commands: `ping`, `status` (human or `--json` emitting `SystemSnapshot` JSON directly), `version`, `apps list`, `--help`/`-h`, plus `--socket <path>` and `--json`.
- Strict argument parsing (exit `2` on unknown commands/flags).
- Never reports healthy if connection fails; exits `1` on unavailable daemon, protocol error, mismatched `request_id`, or non-Linux unsupported platform.
- Human formatter prints `unavailable` (never fake `0`) for `None` metrics.
- Tests: `crates/ctl/tests/ctl_tests.rs` (5 tests passed on Windows).

### Service unit, Debian packaging draft, and fixtures
- `distro/packages/cyberdeck-daemon.service` — LF-only systemd unit running as dedicated unprivileged `User=cyberdeck` / `Group=cyberdeck`, `RuntimeDirectory=cyberdeck`, `RuntimeDirectoryMode=0750`, `UMask=0117`, `ExecStart=/usr/bin/cyberdeckd --socket /run/cyberdeck/control.sock`, and hardening directives (`NoNewPrivileges`, `PrivateTmp`, `PrivateDevices`, `ProtectSystem=strict`, `ProtectHome`, `ProtectKernelTunables`, `ProtectKernelModules`, `ProtectKernelLogs`, `ProtectControlGroups`, `ProtectClock`, `ProtectHostname`, `RestrictAddressFamilies=AF_UNIX`, `RestrictNamespaces`, `RestrictRealtime`, `RestrictSUIDSGID`, `LockPersonality`, `MemoryDenyWriteExecute`, empty capabilities, `SystemCallArchitectures=native`).
- `distro/packages/debian/` (**Wave 2 draft, `UNTESTED_ON_LINUX`**): `control`, `rules`, `postinst`, `prerm`, `postrm`, `README.md` for `cyberdeck-telemetry` (`Architecture: any` — separate `amd64` and `arm64` builds, `${shlibs:Depends}`, installs `/usr/bin/cyberdeckd`, `/usr/bin/cyberdeckctl`, and `/usr/lib/systemd/system/cyberdeck-daemon.service` for Debian 13 merged-`/usr`, creates unprivileged locked `cyberdeck:cyberdeck` system user with `/usr/sbin/nologin` and no password, leaves `/run/cyberdeck` to systemd `RuntimeDirectory=cyberdeck`, symlink-checked `rmdir` on `purge`, zero personal emails).
- `tests/fixtures/telemetry/normal/` and `tests/fixtures/telemetry/vm_no_battery/` — Deterministic synthetic Linux `/proc` and `/sys` fixtures with zero MAC addresses, IPs, emails, or tokens (the dummy `address` sentinel file test is created dynamically in a temporary directory at test runtime).

## Verification Evidence

All commands executed on Windows 11 Home / PowerShell 5.1 / `rustc 1.97.1` (`RUSTUP_TOOLCHAIN=stable`).

| Test / Check | Command | Environment | Exit Code | Timestamp (UTC) | Output / Log | Result |
| --- | --- | --- | ---: | --- | --- | --- |
| Format check | `cargo fmt --all -- --check` | Windows host (`RUSTUP_TOOLCHAIN=stable`) | 0 | `2026-12-21T01:32:39Z` | stdout empty (task-112.log) | `PASS` |
| Clippy strict lint | `cargo clippy --workspace --all-targets --locked -- -D warnings` | Windows host (`RUSTUP_TOOLCHAIN=stable`) | 0 | `2026-12-21T01:32:39Z` | `Finished dev profile` (0 warnings; task-112.log) | `PASS` |
| Workspace tests | `cargo test --workspace --locked` | Windows host (`RUSTUP_TOOLCHAIN=stable`) | 0 | `2026-12-21T01:32:39Z` | `cyberdeck-core`: 9 passed; `cyberdeck-protocol`: 4 passed; `cyberdeck-daemon`: 4 passed; `cyberdeck-ctl`: 5 passed; `linux_socket_tests.rs`: 0 run (Linux-only cfg); doc-tests: 0 (task-112.log) | `PASS` (Windows host tests only) |
| Daemon `--version` | `.\target\debug\cyberdeckd.exe --version` | Windows host | 0 | `2026-12-21T01:32:56Z` | `cyberdeckd 0.1.0 (protocol v1)` | `PASS` |
| Daemon fail-closed on Windows | `.\target\debug\cyberdeckd.exe` | Windows host | 2 | `2026-12-21T01:33Z` | `cyberdeckd: unsupported platform: cyberdeckd Unix socket listener is supported on Linux only` | `PASS` |
| CTL `ping` fail-closed | `.\target\debug\cyberdeckctl.exe ping` | Windows host | 1 | `2026-12-21T01:32:56Z` | `error: unsupported platform: cannot connect to Linux Unix socket '/run/cyberdeck/control.sock' on this OS` | `PASS` |
| CTL `status --json` fail-closed | `.\target\debug\cyberdeckctl.exe status --json` | Windows host | 1 | `2026-12-21T01:33Z` | `{"error":"unsupported platform: cannot connect to Linux Unix socket '/run/cyberdeck/control.sock' on this OS","ok":false}` | `PASS` |
| CTL invalid subcommand | `.\target\debug\cyberdeckctl.exe bogus` | Windows host | 2 | `2026-12-21T01:32:56Z` | `error: unknown command 'bogus'` + usage | `PASS` |
| CTL `--help` | `.\target\debug\cyberdeckctl.exe --help` | Windows host | 0 | `2026-12-21T01:32:56Z` | usage text printed | `PASS` |
| LF line endings & PII/secret scan | PowerShell byte-level CRLF + regex scan across 51 owned files | Windows host | 0 | `2026-12-21T01:30Z` | `Checked 51 files; CRLF count: 0`; 0 MAC/IPv4/email/password/key hits | `PASS` |
| Wave 2 Debian maintainer scripts syntax | Git Bash `bash -n` on `distro/packages/debian/{postinst,prerm,postrm}` | Windows host (Git Bash) | 0 | `2026-12-21T01:53:11Z` | `bash -n postinst exit=0`, `prerm exit=0`, `postrm exit=0` | `PASS` (syntax only) |
| Wave 2 Debian `rules` / hygiene / PII check | PowerShell TAB-indent, LF, trailing-ws, regex scan across all 7 `distro/packages/` files | Windows host | 0 | `2026-12-21T01:53:11Z` | `rules tab-indented lines: 14`; `files=7 crlf=0 trailing_ws=0`; 0 MAC/IPv4/email/key hits (only `"no password"` / `"hardcoded passwords"` prose) | `PASS` |
| Wave 2 `.deb` build / `dpkg-deb` / `lintian` / `readelf` / `ldd` | `dpkg-buildpackage -us -uc -b -aamd64` (and separate `-aarm64` later) | Linux builder | N/A | N/A | Recipe created under `distro/packages/debian/`; not built or run on Linux | `UNTESTED_ON_LINUX` |
| Linux compile & `linux_socket_tests.rs` | `cargo clippy/test --workspace --locked` on Linux | Linux builder / CI | N/A | N/A | Not executed (no Linux host/WSL/Docker) | `BLOCKED` |
| `systemd-analyze verify` & restart/access tests | `systemd-analyze verify cyberdeck-daemon.service` in Debian 13 | Linux / QEMU VM | N/A | N/A | Not executed (no Phase 02/03 VM) | `BLOCKED` |
| Debian 13 `amd64` glibc ELF check & `.deb` packaging | Build + `ldd`/`readelf` + `.deb` install | Linux builder | N/A | N/A | Not executed (no Linux builder) | `BLOCKED` |
| Live VM telemetry vs `/proc/meminfo` & `/proc/uptime` | `cyberdeckctl status --json` inside QEMU guest | Phase 03 VM | N/A | N/A | Not executed (Phase 03 VM `BLOCKED`) | `BLOCKED` |

### Issue resolved during verification
- First clippy run (`task-101`) failed with `clippy::manual_checked_ops` at `crates/core/src/parsers.rs:381` (`if count == 0 { ... } else { sum / count }`). Replaced with `sum.checked_div(count).map(|avg| avg as u8)`; subsequent `cargo fmt --all -- --check`, `cargo clippy --workspace --all-targets --locked -- -D warnings`, and `cargo test --workspace --locked` exited `0`.

## Known Limitations and Design Notes (Honest Disclosures)
1. **Linux-only code paths not yet compiled on Linux:** `crates/daemon/src/server.rs` (`#[cfg(target_os = "linux")]`), `crates/ctl/src/lib.rs` (`#[cfg(target_os = "linux")]`), and `crates/daemon/tests/linux_socket_tests.rs` require a Linux toolchain (`x86_64-unknown-linux-gnu`) to compile-check and run.
2. **SIGTERM handling without `unsafe`:** Because the workspace sets `unsafe_code = "forbid"` and avoids extra dependencies beyond `serde`/`serde_json`, `cyberdeckd` uses an injectable `Arc<AtomicBool>` shutdown flag for library/integration tests and relies on systemd `RuntimeDirectory=cyberdeck` teardown on `SIGTERM`. In-flight request draining on `SIGTERM`/`SIGINT` can be added later with a reviewed signal crate (for example `signal-hook`) once Linux builds run.
3. **`list_applications` returns `[]`:** Intentional for Phase 04; Phase 06 integrates validated desktop/application descriptors.
4. **Debian package recipe draft (`UNTESTED_ON_LINUX`):** `distro/packages/debian/` provides draft packaging recipes for `cyberdeck-telemetry` (`cyberdeckd`, `cyberdeckctl`, `cyberdeck-daemon.service`). No Rust crate file was modified in Wave 2, so the Wave 1 `22/22` `cargo test --workspace --locked` result remains current. Before building on Linux, populate `debian/source/format` (`3.0 (native)`), `debian/changelog`, `Maintainer:`, and verified `Standards-Version:`, run `chmod 0755 debian/rules debian/postinst debian/prerm debian/postrm`, verify vendored crates for `--offline` plus Debian 13 `rustc` vs `rust-toolchain.toml` (`1.97.1`), and execute separate `amd64` and `arm64` builds (`dpkg-buildpackage`, `readelf -d`, `ldd`, `lintian`).
5. **Local Rust toolchain note:** Running bare `cargo` triggers `rustup` to fetch `1.97.1` per `rust-toolchain.toml` (which raced with another process during this session). Using `RUSTUP_TOOLCHAIN=stable` selected the already-installed `1.97.1` compiler directly without modifying `rust-toolchain.toml`.

## Exact Next Step / Blockers
- **Blockers:** Configured Linux CI/remote builder (Phase 01), verified Debian 13 `sources.lock.json`, Phase 02 virtual-x86_64 artifacts, and Phase 03 QEMU boot.
- **Next command once on a Linux builder (x86_64 Debian 13):**
  ```bash
  cargo fmt --all -- --check
  cargo clippy --workspace --all-targets --locked -- -D warnings
  cargo test --workspace --locked
  cargo build --release --workspace --locked
  systemd-analyze verify distro/packages/cyberdeck-daemon.service
  ```
