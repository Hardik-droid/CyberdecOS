# CyberDeck OS — Developer Workstation Spec (Phase 08B)

Status: **Design spec only** (package lock, local compilation smoke tests, project directory launcher, remote SSH offload, and Debian `glibc` ABI verification are `BLOCKED` / `NOT_STARTED` pending Phase 06 VM and Phase 01 package locks).

Profile definition: [dev.toml](../../config/profiles/dev.toml)

## 1. Scope and Footprint Strategy
- Optional module layered on `desktop`; **strictly excluded** from `console.toml` and `desktop.toml`.
- Uses Debian's signed APT packages wherever practical rather than opaque curl-pipe-shell installers.
- Acknowledges constrained targets (2 GB RAM on `virtual-x86_64` default and reported on `tablet-tbx304l`): large Rust, C++, or kernel builds should be **offloaded to an explicitly configured authorized remote SSH builder**.

## 2. Optional Candidate Tool Groups (Debian 13 `trixie`)
All candidates carry `lock_status = "PENDING_PHASE_01_VERIFICATION"`; versions and sizes are intentionally unset:

| Tool Group | Package Candidates | Notes |
| --- | --- | --- |
| Rust / Cargo | `rustc`, `cargo` | Compare packaged version against `rust-toolchain.toml` before building workspace crates |
| Go | `golang-go` | Verify availability and arch support in trixie |
| C / C++ | `gcc`, `g++`, `gdb` | Native compiler and optional debugger |
| Build systems | `pkgconf`, `make`, `cmake` | Confirm `pkgconf` vs `pkg-config` transition naming in trixie |
| Python | `python3`, `python3-venv`, `python3-pip` | Respect PEP 668 externally managed environments; use `venv` |
| VCS & Editor | `git`, `neovim` | Launched inside Wayland terminal with safe argv |
| Remote offload | `openssh-client` | Strict `known_hosts`, key-agent, `BatchMode`, bounded timeouts |
| ABI inspection | `binutils`, `file` | `readelf` / `objdump` / `file` checks for target ELF & `glibc` ABI |

## 3. User-Configured Project Directories
- Project listing is strictly scoped to explicit directories configured in the user's versioned settings TOML (never hardcoded to `/home/cyber`).
- Paths containing **spaces** and Unicode characters must be handled cleanly without shell interpolation.
- Validate canonicalized paths on import/selection to avoid accidental traversal outside configured roots when using managed actions; preserve ordinary user navigation inside the native terminal/file manager.
- Reject duplicate project entries, missing directories (mark `MISSING`), and invalid metadata cleanly.

## 4. Safe Editor and Terminal Launch
- Launch `neovim` (or another verified installed editor) and the native Wayland terminal using **fixed argument arrays** (`std::process::Command` / non-shell API).
- Never concatenate project directory names or filenames into a shell command string (`sh -c`).
- Pass paths with spaces or shell metacharacters as literal list elements.
- Capture/bound tool output logs when invoked from helper runners; always expose real exit codes and avoid hiding nonzero build failures.
- Project templates are provided only when actually usable and tested with the locked installed tool versions (no stub/broken templates).

## 5. Remote SSH Build Offload
- Reuses the same strict OpenSSH discipline as Phase 01 `Invoke-BuildBackend.ps1` and Phase 08C Home Lab:
  - Explicit SSH config host alias configured by the user (no silent default host, no auto-discovery).
  - `BatchMode=yes`, `StrictHostKeyChecking=yes` (never `no` / `accept-new` silently on untrusted automation paths).
  - Key-agent authentication only; **never store raw passwords or private keys in repo configs**.
  - Explicit connection and command timeouts.
  - Exclude `artifacts/`, `work/`, `diagnostics/`, `recovery/`, and unnecessary `.git` metadata when syncing sources.
  - Build inside a native Linux filesystem on the remote builder, not an NTFS mount; verify artifacts/digests before delivery.

## 6. Target Debian `glibc` ABI Check
Before deploying any locally compiled or offloaded Linux binary onto `virtual-x86_64` (`amd64` / `x86_64-linux-gnu`) or `tablet-tbx304l` (`arm64` / `aarch64-linux-gnu`):
1. Confirm ELF class and machine with `file` and `readelf -h` (reject `x86_64` binaries for `arm64` tablet and vice versa).
2. Inspect dynamic loader and `NEEDED` shared libraries with `readelf -l` and `readelf -d`.
3. Inspect required symbol versions (`GLIBC_*`) with `readelf -V` (or `objdump -T`) and verify the highest required symbol version does not exceed the `libc6` version shipped in the locked target Debian 13 (`trixie`) rootfs.
4. Confirm no unintended host-only library paths (`RPATH`/`RUNPATH`) are embedded.

## 7. Planned Verification Matrix (Phase 08B Gates)
| Check | Type | Current Status | Notes |
| --- | --- | --- | --- |
| Profile TOML parse & base-exclusion check | Static validation | Executed | See [phase-08.md](../phase-reports/phase-08.md) |
| Debian 13 `trixie` package lock per arch | Phase 01 Linux builder | `BLOCKED` | Pending verified Linux builder |
| Tiny C or Rust compile + run inside VM | VM runtime | `BLOCKED` | Pending Phase 06 VM + toolchain packages |
| Tiny Python script run inside VM | VM runtime | `BLOCKED` | Pending Phase 06 VM |
| Paths-with-spaces, import, exit code, log cap tests | Unit + VM | `NOT_STARTED` | Requires Phase 08B implementation |
| `readelf` / `glibc` ABI verification on built ELF | Linux builder / VM | `BLOCKED` | Pending Linux ELF artifacts |
| Remote SSH build offload test | Authorized remote host | `BLOCKED` | No authorized remote SSH builder configured |
