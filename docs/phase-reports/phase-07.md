# Phase 07 — Gaming Module (Profile & Spec Prep)
Status: BLOCKED
Target: `virtual-x86_64` (primary), `tablet-tbx304l` (secondary, unverified / no hardware access)
Source commit: none (repository has 0 commits; no commits made)
Environment: Windows 11 Home, Windows PowerShell 5.1, Python 3.13.7 (`py -3`), no WSL, no Docker Desktop, no QEMU/Linux builder, no tablet access

## What changed
Created the versioned optional gaming profile, profile hierarchy supporting Phase 09 (`console`, `desktop`, `gaming`, `security`, `dev`, `home-lab`, `full`), and the Phase 07 Gaming module design and operational specification. No runtime emulator, library indexer, controller handler, or streaming client code was implemented or executed in this prep slice.

All Debian 13 (`trixie`) package candidates carry `lock_status = "PENDING_PHASE_01_VERIFICATION"`; no package versions or installed sizes were fabricated. Optional packages remain strictly excluded from `console.toml` and `desktop.toml`.

## Files changed
- `config/profiles/console.toml` (shared Phase 09 base profile, excludes optional modules)
- `config/profiles/desktop.toml` (shared Phase 09 desktop profile, excludes optional modules)
- `config/profiles/gaming.toml` (Phase 07 optional gaming module profile)
- `config/profiles/full.toml` (shared Phase 09 composite profile referencing `desktop`, `gaming`, `security`, `dev`, `home-lab`)
- `docs/modules/GAMING.md` (Phase 07 design and operational spec)
- `docs/phase-reports/phase-07.md` (this report)

(Companion profiles `security.toml`, `dev.toml`, `home-lab.toml` were created in the same owned slice and documented in [phase-08.md](./phase-08.md).)

## Actual commands and results
- Command: `py -3 -` inline stdlib `tomllib` validation script verifying all 7 `config/profiles/*.toml` files (schema, `profile_id` match, Debian 13 `trixie`, `PENDING_PHASE_01_VERIFICATION` on every package, zero `version`/`installed_size_bytes` fields, zero placeholder strings, acyclic `extends`, disjoint `console`/`desktop`/optional package sets, `allow_flash = false` & `requires_authorization = true`, module-specific safety flags, streaming presets `validated = false`, LF line endings, no trailing whitespace, no IPv4/email patterns across profiles and `docs/modules/*.md`)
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
- Base-profile contamination check (asserting `console.toml` and `desktop.toml` are disjoint from all 35 unique optional package names and from each other): `PASS` (via inline validator above).
- Placeholder/fabricated version and size rejection check (asserting no non-`schema_version` version keys, no `installed_size_bytes`/`size_bytes` keys, and no placeholder literals): `PASS`.
- Runtime negative tests for library path traversal, deleted/moved ROMs, duplicate IDs, unsupported extensions, and safe launcher argv handling: `NOT_STARTED` (Phase 07 code not yet implemented).

## Artifact names and verified digests
None. No Debian package, rootfs, `.deb`, emulator binary, ROM, BIOS, or streaming build artifact was produced in this host-side prep slice.

## Runtime evidence
| Gate | Status | Reason |
| --- | --- | --- |
| RetroArch / `libretro-*` Debian 13 `trixie` package lock (`amd64`/`arm64`) | `BLOCKED` | Pending Phase 01 verified Linux builder & signed lock |
| Library index parser & launcher unit tests | `NOT_STARTED` | Requires Phase 07 implementation crate/module |
| RetroArch launch under Cage + PipeWire in QEMU VM | `BLOCKED` | Pending Phase 06 VM and locked packages |
| Legal homebrew ROM/demo gameplay | `NOT_STARTED` | No legal user-supplied test ROM/demo available |
| Physical controller mapping & input test | `NOT_STARTED` | No physical controller test conducted; VM input does not prove USB OTG |
| `moonlight-qt` availability & Sunshine live streaming | `BLOCKED` | Package availability in trixie unverified; no authorized Sunshine host configured |
| `tablet-tbx304l` (`arm64`) emulation / decode latency | `NOT_STARTED` | Pending Phases 10–14; Snapdragon 425 cannot run modern PC games locally |

## Known limitations and untested claims
- Every package entry in `gaming.toml` is a candidate pending Phase 01 Debian 13 (`trixie`) verification; `moonlight-qt` in particular may be absent from trixie or require an audited source build.
- Streaming preset profiles (`low_480p`, `med_720p`, `high_1080p`) are unvalidated preset records (`validated = false`) with no measured bitrate, FPS, or decode latency.
- No FPS, hardware video decode acceleration, Steam/Proton compatibility, or Switch/PS2 emulation claims are made.
- `STATE.json` was intentionally not updated here (outside this worker's ownership).

## Safety review
- `allow_flash = false`, `requires_authorization = true`.
- `distribute_roms = false`, `distribute_bios = false`, `direct_game_file_execution = false`, `default_streaming_credentials = false`, `copy_steamos_ui = false`, `local_modern_pc_games_supported = false`.
- No ROMs, BIOS files, credentials, host addresses, emails, or device identifiers included.
- Zero tablet commands executed.

## Decisions and tradeoffs
- Kept `console.toml` and `desktop.toml` strictly free of gaming packages so optional emulator dependencies cannot bloat baseline console/desktop images.
- Used `extends` composition in `full.toml` (`packages = []`) to avoid duplicate package lists drifting out of sync.
- Omitted `version` and `installed_size_bytes` fields rather than inserting placeholder strings or guessed zeros.

## Next exact action
Complete Phase 01 (`config/sources.lock.json` on a verified Linux builder) and Phases 02–06 (`virtual-x86_64` VM with Cage, PipeWire, shell, and app manager). Then lock exact Debian 13 (`trixie`) versions for `gaming.toml` candidates (checking `moonlight-qt` availability), implement the library indexer and unit tests per [GAMING.md](../modules/GAMING.md), and execute VM verification with a legal user-supplied test ROM/demo and (optionally) an authorized Sunshine host.
