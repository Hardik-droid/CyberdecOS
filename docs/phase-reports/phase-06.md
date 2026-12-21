# Phase 06 — Application manager, settings, terminal and files

Status: PASS (`virtual-x86_64` CI build + Linux Rust/Slint + two independent Windows 11 QEMU 11.2.0 cold boots + real `Files`/`Network`/`Settings` `1280x800` screenshots; zero tablet activity)
Target: `virtual-x86_64` (`phase06-apps-settings` branch, rollback tag `rollback-phase06-v1`)
Verified Artifacts:
- Desktop: `artifacts/virtual-x86_64/virtual-x86_64-20261221T125227Z-e2461d3d1cf0` (`444,402,210` B zip, GitHub Actions run `50803039673`, tag `virtual-build-011`)
- Console Recovery: `artifacts/virtual-x86_64/virtual-x86_64-20261221T124305Z-e2461d3d1cf0` (`321,955,719` B zip)

## Live QEMU & CI Verification (`2026-12-21T13:03:10Z`)
- **GitHub Actions (`50803039673`, `virtual-build-011`):** `phase04-console` (`2m 47s`) and `phase05-desktop` (`10m 44s`) both **PASS** (`guest_cpu_percent: 4.99%`, `guest_used_kib: 233,204`, `shell_rss_kib: 24,516`).
- **Cold Boot #1 (`CYBERDECK_PHASE06_OK`, `1m 36s`):**
  - `PHASE06_APPS_DISCOVERED:OK`: `cyberdeckctl apps list --json` returned `terminal`, `files`, `network`, `settings` from `/usr/share/cyberdeck/apps`.
  - `PHASE06_CORRUPT_SETTINGS_SURVIVED:OK`: corrupted `settings.toml` fell back to defaults without crashing and displayed `Invalid settings.toml (using defaults): settings validation error: missing required schema_version`.
  - `foot --working-directory /home/cyber /bin/true` succeeded inside Cage.
  - Captured real `1280x800` `grim` PNGs: `work/phase06-boot1/files-1280x800.png` (`35,330` B), `network-1280x800.png` (`39,261` B), `settings-1280x800.png` (`64,633` B).
- **Cold Boot #2 (`CYBERDECK_PHASE05_OK`, `1m 24s`):**
  - Verified `PipeWire STREAM_OK_PW_PLAY`, `foot OK`, and `PHASE05_DAEMON_RESTART_SURVIVED:OK` (`LIVE -> RETRY -> LIVE`).
  - Resource comparison vs Phase 05 (`5.16%` CPU, `231,676 KiB` used, `24,164 kB` shell RSS): Phase 06 measured `6.45%` CPU, `238,580 KiB` used (`233.0 MiB`), `24,600 kB` `cyberdeck-shell` RSS (`24.0 MiB`), `16,804 kB` `cage` RSS, `2,492 kB` `cyberdeckd` RSS.
- **Console Recovery Boot (`CYBERDECK_BOOT_OK`, `39s`):** Verified on `virtual-x86_64-20261221T124305Z-e2461d3d1cf0`.
- **Honest Limitations:** `busctl ... CanReboot` as unprivileged `cyber` returned `Access denied` (minimal Debian 13 omits `polkitd` and `su` lacks an active seat), so `Settings` honestly displays `Reboot (N/A)` / `Power Off (N/A)` unless authorized. Interactive SDL mouse/keyboard click-through and persistent overlay reboot are left for manual inspection in the open SDL window.

## Phase 06 Runtime Integration (`2026-12-21T12:04:10Z`)
- **Daemon App Discovery (`crates/daemon/src/apps.rs`, `handler.rs`):** Replaced empty `list_applications` stub with `.toml` descriptor discovery from `/usr/share/cyberdeck/apps` (or `CYBERDECK_APPS_DIR`), validating `schema_version = 1`, rejecting forbidden shell keys, shell interpreters, traversal paths, `run_as_root = true`, duplicate IDs, and incompatible architectures, and checking executable presence on disk.
- **Rootfs Installation (`scripts/linux/build-virtual.sh`):** Desktop profile now installs `config/apps/*.toml` (`0644`) into `/usr/share/cyberdeck/apps/` inside the Debian 13 rootfs.
- **Native Shell Views (`crates/shell/src/` & `crates/shell/ui/`):**
  - `cli.rs` & `config/apps/files.toml` & `validate_app_configs.py`: Added `files` view (`--view overview|settings|network|files`) backed by the native Slint folder browser (zero GTK/KDE/Electron bloat).
  - `files.rs` & `ui/files_panel.slint`: Ordinary local user folder navigation starting at `$HOME`, `Up (..)`, `Home`, traversal/symlink-safe `Projects`/`Games`/`Captures` shortcuts, and `Open in Terminal` (`foot` in `current_dir` with fixed args).
  - `settings.rs` & `ui/settings_panel.slint`: Versioned TOML (`schema_version = 1`) load/validation and atomic save (`tmp` + `sync_all` + `0o600` + `rename` preserving prior valid file on error).
  - `power.rs`: `systemd-logind` D-Bus `CanReboot`/`CanPowerOff` capability checks and confirmation-gated `Reboot`/`PowerOff` via fixed `busctl` arguments (fail-closed on non-Linux).
  - `network.rs` & `ui/network_panel.slint`: Live `cyberdeckd` kernel interface counters paired with honest D-Bus provider detection (`NetworkManager`, `systemd-networkd`, `iwd`, or `Unavailable`).
- **Host Verification:**
  - `cargo fmt --all -- --check` & `cargo clippy --workspace --all-targets --locked -- -D warnings` + `crates/shell` clippy: `PASS` (0 warnings).
  - `cargo test --workspace --locked`: `23/23 PASS` (`cyberdeck-core`: 9, `cyberdeck-ctl`: 5, `cyberdeck-daemon`: 5, `cyberdeck-protocol`: 4).
  - `cargo test --manifest-path crates/shell/Cargo.toml --locked`: `14/14 PASS`.
  - `py -3 -m unittest tests/fixtures/apps/test_app_configs.py tests/vm/test_verify_artifacts.py tests/vm/test_qemu_smoke.py tests/vm/test_pipeline_integration.py`: `138/138 PASS` (`skipped=3` Windows symlinks).

## Earlier schema & validator baseline (preserved)
Source commit: none (no Git commits exist yet; uncommitted working tree)
Environment: Windows 11 Home, PowerShell 5.1, Python 3.13.7 (`py -3`); NO WSL, NO Docker Desktop, NO Linux VM, NO tablet access

## What changed
- Defined versioned application descriptor format (`schema_version = 1`) in `config/apps/schema.json` using strict fixed `exec_path` + `args` arrays, canonical architecture tags (`x86_64`, `aarch64`), safe categories, optional `icon` / `working_dir_policy` / `desktop_entry_hint`, and explicit `[availability]` metadata with `run_as_root = false`. Forbidden shell-string fields (`command`, `cmd`, `shell`, `exec`, `cmdline`, `script`, etc.) are rejected.
- Added four baseline candidate descriptors in `config/apps/`: `terminal.toml`, `files.toml`, `settings.toml`, and `network.toml`. Every descriptor is honestly marked `availability.status = "candidate_unverified"` requiring Phase 02/05 Debian 13 (`trixie`) package and live VM verification (no fabricated package versions or confirmed paths).
- Created versioned safe defaults in `config/settings.example.toml` and Draft 2020-12 schema `config/settings.schema.json` with XDG/relative user paths (zero hardcoded `/home/cyber`), zero credentials, zero raw IP/MAC addresses or SSIDs, `launcher.allow_shell_strings = false`, and `power.require_confirmation = true`.
- Implemented stdlib-only validator and helpers in `scripts/windows/validate_app_configs.py`:
  - Strict descriptor validation (schema version, forbidden shell-string keys, duplicate IDs, relative/traversal/whitespace `exec_path`, non-string or NUL `args`, shell interpreter `-c` invocations, `cyberdeck-shell` `--view overview|settings|network` CLI alignment matching `crates/shell/src/cli.rs`, invalid/incompatible architecture tags, `run_as_root = true`, optional host binary existence check).
  - Settings TOML validation (strict types rejecting booleans as ints, numeric ranges, `hidden_poll_interval_ms >= poll_interval_ms`, forbidden credential/address keys, literal IP/MAC scan, hardcoded `/home/<user>` rejection, confirmation requirement when reboot/poweroff is allowed).
  - `atomic_write_settings()` validating before writing UTF-8 LF bytes to a sibling temp file with `flush()` + `os.fsync()` + POSIX `0o600` mode + `os.replace()`, cleaning up temp files and preserving prior valid settings on parse/validation/write interruption errors.
  - `validate_managed_subpath()` preventing traversal and symlink escapes for managed directories (`Projects`, `Games`, `Captures`).
  - `demonstrate_literal_arg_safety()` proving shell metacharacters stay verbatim inside fixed `argv` string elements (`shell_used = false`, `execution_performed = false`).
  - Documented `PROVIDER_CONTRACTS` for `systemd-logind` (`org.freedesktop.login1.Manager` over system D-Bus) and candidate network providers (`org.freedesktop.NetworkManager`, `org.freedesktop.network1`, `net.connman.iwd`), explicitly marked `NOT_EXECUTED_REQUIRES_LINUX_DBUS_VM` (zero fake execution).
- Added deterministic positive and negative fixtures plus a 32-test Python `unittest` suite in `tests/fixtures/apps/` (including Wave 2 `--view` cross-check against `crates/shell/src/cli.rs`, corrupted existing settings preservation, `PermissionError` replacement cleanup, and symlink/traversal edge cases).

## Files changed
- `config/apps/schema.json`
- `config/apps/terminal.toml`
- `config/apps/files.toml`
- `config/apps/settings.toml`
- `config/apps/network.toml`
- `config/settings.example.toml`
- `config/settings.schema.json`
- `scripts/windows/validate_app_configs.py`
- `tests/fixtures/apps/valid_terminal.toml`
- `tests/fixtures/apps/dup_id_a.toml`
- `tests/fixtures/apps/dup_id_b.toml`
- `tests/fixtures/apps/shell_injection.toml`
- `tests/fixtures/apps/missing_command_path.toml`
- `tests/fixtures/apps/corrupted.toml`
- `tests/fixtures/apps/invalid_range_settings.toml`
- `tests/fixtures/apps/bad_architecture.toml`
- `tests/fixtures/apps/benign_metachars.toml`
- `tests/fixtures/apps/test_app_configs.py`
- `docs/phase-reports/phase-06.md`

Note: `STATE.json`, `crates/`, and all other workers' files were NOT modified. No Git commits or pushes were performed.

## Actual commands and results
### Wave 1 baseline (`2026-12-21T01:27:37Z`)

1. Command: `py -3 --version`
   - Environment: Windows 11 Home / PowerShell 5.1
   - Exit code: `0`
   - Outcome: `Python 3.13.7` (PASS)

2. Command: `py -3 -m py_compile scripts/windows/validate_app_configs.py tests/fixtures/apps/test_app_configs.py`
   - Environment: Windows 11 Home / Python 3.13.7
   - Exit code: `0`
   - Outcome: Syntax compilation succeeded (PASS)

3. Command: `py -3 -m unittest tests/fixtures/apps/test_app_configs.py -v`
   - Environment: Windows 11 Home / Python 3.13.7
   - Exit code: `0`
   - Evidence: stdout captured in session log (`Ran 27 tests in 0.534s`, `OK`)
   - Outcome: PASS (host unit tests only — NOT VM runtime tests)

4. Command: `py -3 scripts/windows/validate_app_configs.py --apps-dir config/apps --settings config/settings.example.toml --demo-literal-args tests/fixtures/apps/benign_metachars.toml --print-contracts`
   - Environment: Windows 11 Home / Python 3.13.7
   - Exit code: `0`
   - Evidence: `App descriptors OK: 4 valid descriptor(s).`, `Settings OK: schema_version=1 validated.`, `Literal argv demo (shell_used=False, executed=False): ['/usr/bin/foot', '--title', "notes; $(echo literal) && | \`safe\` 'quoted'"]`, contract JSON with `runtime_status: "NOT_EXECUTED_REQUIRES_LINUX_DBUS_VM"`
   - Outcome: PASS

5. Line-ending check (Python inline read of bytes checking for `b"\r\n"` across the 18 created config/script/fixture files)
   - Environment: Windows 11 Home / Python 3.13.7
   - Exit code: `0`
   - Outcome: `CRLF_FILES=[]` (all LF, matching `.gitattributes`)

### Wave 2 follow-up (`2026-12-21T01:53:10Z`)
- Updated `config/apps/settings.toml` and `config/apps/network.toml` notes to cite `crates/shell/src/cli.rs` (`--view overview|settings|network`) while keeping `availability.status = "candidate_unverified"`.
- Added `_validate_cyberdeck_shell_args()` and `VALID_SHELL_VIEWS` in `scripts/windows/validate_app_configs.py` enforcing exact alignment with `crates/shell/src/cli.rs` (rejects missing/empty/invalid/duplicate `--view` and unknown flags targeting `cyberdeck-shell`).
- Extended `tests/fixtures/apps/test_app_configs.py` with 5 new test methods: `test_cyberdeck_shell_view_args_match_cli_contract`, `test_atomic_write_preserves_corrupted_existing_settings_on_failure`, `test_atomic_write_permission_error_preserves_prior_and_cleans_tmp`, `test_managed_subpath_extra_traversal_and_symlink_escape`, and `test_managed_subpath_real_symlink_escape`.

6. Command: `py -3 -m py_compile scripts/windows/validate_app_configs.py tests/fixtures/apps/test_app_configs.py`
   - Environment: Windows 11 Home / Python 3.13.7
   - Exit code: `0`
   - Outcome: Syntax compilation succeeded (PASS)

7. Command: `py -3 -m unittest tests/fixtures/apps/test_app_configs.py -v`
   - Environment: Windows 11 Home / Python 3.13.7
   - Exit code: `0`
   - Evidence: `Ran 32 tests in 0.611s`, `OK (skipped=1)` — `test_managed_subpath_real_symlink_escape` skipped honestly due to Windows `WinError 1314` (unprivileged symlink creation disallowed); mocked symlink-escape test passed
   - Outcome: PASS (host unit tests only — NOT VM runtime tests)

8. Command: `py -3 scripts/windows/validate_app_configs.py --apps-dir config/apps --settings config/settings.example.toml --demo-literal-args tests/fixtures/apps/benign_metachars.toml`
   - Environment: Windows 11 Home / Python 3.13.7
   - Exit code: `0`
   - Evidence: `App descriptors OK: 4 valid descriptor(s).`, `Settings OK: schema_version=1 validated.`, `Literal argv demo (shell_used=False, executed=False): ...`
   - Outcome: PASS

## Negative/regression tests
All executed inside `tests/fixtures/apps/test_app_configs.py` (all PASS):
- Duplicate `id` rejection (`dup_id_a.toml` + `dup_id_b.toml` in a temporary directory)
- Forbidden shell-string command key (`shell_injection.toml`)
- Missing command path on disk with `--check-exec-exists` (`missing_command_path.toml`, both library and CLI exit code `1`)
- Missing required `exec_path` field
- Corrupted TOML syntax (`corrupted.toml`, tested as both descriptor and settings)
- Unsupported architecture tag (`bad_architecture.toml` with `mips64`) and `target_arch` mismatch (`x86_64`-only descriptor validated for `aarch64`)
- Relative, traversal (`..`, `.`), whitespace, and root `/` `exec_path` rejection
- Non-string (`int`, `bool`, nested `list`), NUL-byte, and non-array `args` rejection
- Shell interpreter `-c`/`-lc`/`-xc` execution attempt rejection
- Invalid `schema_version` (`0`, `2`, `true`, `"1"`) rejection
- `availability.run_as_root = true` rejection
- Out-of-range settings (`invalid_range_settings.toml`) including `hidden_poll_interval_ms < poll_interval_ms`
- Hardcoded `/home/<user>` path, forbidden `network.ssid` key, and dynamically generated synthetic IP/MAC literal rejection
- `launcher.allow_shell_strings = true` and `power.require_confirmation = false` (while reboot/poweroff allowed) rejection
- Atomic settings write preserving prior valid or already-corrupted content on corrupted TOML, invalid range, simulated interruption before `os.replace`, and mocked `PermissionError` during `os.replace` with zero leftover `.tmp` files
- Managed subpath traversal rejection (`../secret`, `/etc/passwd`, `a/../../b`, drive letters, backslashes, trailing slash, double slash, dot segments, UNC prefix, NUL/newline) plus deterministic mocked symlink-escape rejection (real OS symlink test skipped honestly on unprivileged Windows)
- `cyberdeck-shell` `--view` cross-check parsing `crates/shell/src/cli.rs` directly, accepting valid forms and rejecting missing/empty/invalid/duplicate `--view` and unknown flags
- Benign metacharacters preserved verbatim as a single fixed `argv` element (`shell_used=False`, `execution_performed=False`)

## Artifact names and verified digests
Not applicable. Phase 06 produces configuration schemas, candidate descriptors, validation tooling, and host unit tests — no OS images or `.deb` artifacts were built.

## Runtime evidence
Status: **BLOCKED** pending verified Phase 02 Debian 13 rootfs and Phase 05 live Cage/Slint VM.
- Live Debian 13 package/path verification (`foot`, `pcmanfm`, `cyberdeck-shell`): `BLOCKED` (not executed)
- Live VM app launch (`terminal`, `files`, `settings`, `network`) & focus return: `BLOCKED` (not executed)
- Rust `std::process::Command` launcher integration with `config/apps/*.toml`: `NOT_STARTED` (Rust launcher crate integration happens after Phase 04/05 integration)
- Settings save/reload UI integration through daemon: `BLOCKED` (pending Phase 05 VM)
- `systemd-logind` D-Bus capability checks (`CanPowerOff`, `CanReboot`, `CanSuspend`), Polkit denial handling, and disposable-VM shutdown: `BLOCKED` (not executed)
- System D-Bus network provider inspection (`NetworkManager` / `systemd-networkd` / `iwd`), offline state, and unavailable Wi-Fi reporting: `BLOCKED` (not executed)
- Tablet hardware testing (`tablet-tbx304l`): `NOT_STARTED` (forbidden during Phases 00–09)

## Known limitations and untested claims
- `config/apps/*.toml` entries reference candidate Debian paths (`/usr/bin/foot`, `/usr/bin/pcmanfm`, `/usr/bin/cyberdeck-shell`) that have **not** been confirmed in a pinned Debian 13 (`trixie`) rootfs.
- `pcmanfm` Wayland compatibility under Cage vs selecting a native Wayland or TUI alternative remains unverified until Phase 02/05.
- `config/apps/schema.json` and `config/settings.schema.json` are Draft 2020-12 documentation/tooling schemas; the stdlib-only Python validator implements the matching rules directly without requiring third-party `jsonschema`.
- File permission enforcement (`0o600`) inside `atomic_write_settings()` runs only on POSIX (`os.name == "posix"`) and was not exercised on Linux in this Windows session.
- `validate_managed_subpath()` real POSIX symlink-escape test (`test_managed_subpath_real_symlink_escape`) skipped on Windows due to `WinError 1314` (unprivileged symlink creation disallowed); mocked symlink-escape resolution passed. Real symlink verification remains required on Linux.
- No D-Bus or Rust power/network runtime execution occurred on Windows.

## Safety review
- Zero tablet/ADB/fastboot commands executed.
- Zero hardcoded `/home/cyber` paths, passwords, SSH keys, tokens, SSIDs, emails, real IPs, or real MAC addresses in any created file (negative tests construct synthetic RFC 5737 / locally-administered placeholder strings dynamically at runtime).
- Zero shell invocation (`shell=True`, `os.system`, `/bin/sh -c`) anywhere in validator or descriptors.
- All descriptors enforce `run_as_root = false` and fixed `args` arrays.
- Atomic settings write preserves prior valid configuration on every error path.
- `systemd-logind` contract mandates `interactive=true` user confirmation and forbids `sudo`/raw shutdown fallbacks.

## Decisions and tradeoffs
- Standardized descriptor `architectures` tags on `["x86_64", "aarch64"]` to match `config/targets/*.toml` `architecture` fields (mapping clearly to Debian `amd64` / `arm64`).
- Used `/usr/bin/cyberdeck-shell --view settings` and `--view network` as honest candidate descriptors rather than assuming GTK/NetworkManager packages (`nm-connection-editor`) before Phase 02/05 provider selection.
- Enforced strict stdlib-only Python (`tomllib`, `json`, `ipaddress`, `tempfile`, `os.replace`) so host validation runs immediately on Windows Python 3.13 with zero third-party installs.

## Next exact action
1. Have `@reviewer` review Phase 06 owned files and re-run `py -3 -m py_compile` and `py -3 -m unittest tests/fixtures/apps/test_app_configs.py -v`.
2. Once Phases 01–05 produce a booted Debian 13 (`trixie`) `virtual-x86_64` VM with Cage + Slint shell:
   - Verify Debian 13 package availability and actual executable paths for `terminal`, `files`, `settings`, and `network` (run `validate_app_configs.py --apps-dir /etc/cyberdeck/apps.d --check-exec-exists --target-arch x86_64` inside Linux).
   - Wire Rust launcher/settings/power/network modules against these v1 schemas and execute live VM tests (app launch, focus return, atomic save/reload, `systemd-logind` denials + disposable-VM shutdown, D-Bus network provider absent/offline states).
