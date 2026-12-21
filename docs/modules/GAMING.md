# CyberDeck OS — Gaming Module Design & Operational Spec (Phase 07)

Status: **Design spec only** (runtime, RetroArch, controller, and Moonlight/Sunshine tests are `BLOCKED` / `NOT_STARTED` pending Phase 06 VM, Phase 01 package locks, legal test media, and authorized streaming host).

Profile definition: [gaming.toml](../../config/profiles/gaming.toml)

## 1. Scope and Hard Boundaries
- Optional module layered on top of `desktop`; **strictly excluded** from `console.toml` and `desktop.toml` to keep the base footprint minimal.
- **No ROMs, BIOS files, firmware dumps, or copyrighted game assets** are distributed, bundled, downloaded automatically, or committed to this repository. Users must supply their own legally obtained files.
- **No Steam Deck / SteamOS UI copying**: CyberDeck uses its own restrained industrial Rust + Slint interface designed in Phase 05.
- **Honest hardware expectations**: Lenovo TB-X304L (`tablet-tbx304l`) uses a Qualcomm MSM8917 (Snapdragon 425) with reported ~2 GB RAM. It **cannot run modern PC games locally**. Modern PC games run on the user's own PC via optional remote streaming (Moonlight/Sunshine), not locally on the tablet or in QEMU TCG emulation.
- **No false performance claims**: No FPS figures, hardware video decode acceleration, Steam/Proton compatibility, or Switch/PS2 emulation support are claimed or promised.

## 2. RetroArch and Core Verification Plan
All package candidates in [gaming.toml](../../config/profiles/gaming.toml) carry `lock_status = "PENDING_PHASE_01_VERIFICATION"`:
- Frontend candidate: `retroarch`
- Metadata candidate: `libretro-core-info`
- Initial open/representative core candidates: `libretro-gambatte` (GB/GBC), `libretro-nestopia` (NES), `libretro-snes9x` (SNES), `libretro-mgba` (GBA)
- Input diagnostics candidate: `evtest`

Before enabling any core in the UI:
1. Verify exact Debian 13 (`trixie`) package availability, license component (`main` vs `contrib`/`non-free`), and pinned version separately for `amd64` and `arm64` in Phase 01.
2. Confirm the installed RetroArch binary path, Wayland video backend compatibility under Cage, PipeWire audio backend routing, and actual installed `.so` core files on the target filesystem.
3. Verify installed package sizes on the built rootfs rather than estimating.
4. Keep unavailable cores visibly disabled with an honest unavailable status — never show non-functional launch entries.

## 3. Legal User-Supplied Library Index Contract
The library index is a versioned data file stored in the user's own data directory (never hardcoded to `/home/cyber` and never committed to Git).

Required schema fields (v1 contract):
```toml
schema_version = 1
library_root = "<explicit-user-configured-absolute-path>"
saves_dir = "<explicit-user-data-saves-path>"

[[entries]]
id = "stable-lowercase-slug"
title = "Human-Readable Title"
relative_path = "homebrew/example-demo.gb"
core_id = "libretro-gambatte"
favorite = false
# last_played_unix_ms omitted or integer when played
```

Mandatory safety and validation invariants:
1. **Explicit library root**: Every entry uses a `relative_path` resolved against the user-configured `library_root`.
2. **Path boundary enforcement**: Canonicalize (`realpath`) both `library_root` and the resolved entry path; reject symlinks escaping `library_root`, absolute paths, drive-letter prefixes, NUL bytes, and `..` traversal components.
3. **No direct game file execution**: Discovery inspects metadata and extension allowlists only. Never `exec` a ROM/ISO/entry file directly and never inspect executable bits to run it.
4. **No shell command strings**: Launching builds a fixed argument array passed directly to `std::process::Command` (or equivalent), mapping `core_id` through a trusted local allowlist to a verified `.so` core path:
   - Example shape (to verify against exact RetroArch CLI flags in Phase 07 VM run): `["/usr/bin/retroarch", "-L", "<verified-core-so-path>", "--", "<validated-entry-path>"]`
   - Reject arbitrary user-supplied CLI flags containing shell interpreters or untrusted executable paths.
5. **Failure handling**: Gracefully handle deleted/moved files (mark entry `MISSING`), unsupported file extensions (`UNSUPPORTED`), malformed index TOML/JSON (preserve prior valid index), and duplicate IDs (reject).
6. **Session tracking**: Run RetroArch as the non-root logged-in user; record process exit code and wall-clock session duration honestly. Store saves and states strictly inside `saves_dir`.
7. **Media and cover art**: Support user-supplied or properly licensed local cover art with a clean fallback placeholder graphic; avoid heavy continuous animations. Provide `recent` and `favorite` filters.

## 4. Keyboard and Controller Mapping
- Primary navigation must work with keyboard alone (`arrows`/`Tab`/`Enter`/`Esc`) so VM console/GUI validation never requires a physical controller.
- Controller mappings use real detected Linux input devices (`/dev/input/event*` via evdev/SDL/RetroArch autoconfig) inspected optionally with `evtest`.
- Keep physical controller testing strictly separate from VM virtual input testing: a QEMU virtual input device is **not** tablet USB OTG controller evidence.

## 5. Optional Moonlight / Sunshine Remote Streaming
- **Client candidate**: `moonlight-qt` (`lock_status = "PENDING_PHASE_01_VERIFICATION"`). Availability in Debian 13 `trixie` for both `amd64` and `arm64` is currently **unverified**; if absent or missing required dependencies, record the exact blocker or evaluate an audited upstream build rather than exposing a fake button.
- **Host requirement**: User-operated Sunshine server on the user's own gaming PC over an authorized local network.
- **Credentials & pairing**: No default host addresses, no default pairing PINs, no stored passwords, and no automatic network discovery of unknown hosts.
- **Streaming preset profiles** (all `validated = false` until tested with a live client and host):
  | Profile ID | Resolution | Target FPS | Intended Starting Use | Validation Status |
  | --- | --- | --- | --- | --- |
  | `low_480p` | `854x480` | `30` | Default conservative start on `tablet-tbx304l` | `UNVALIDATED_PRESET` |
  | `med_720p` | `1280x720` | `30` | Escalation only after 480p decode/latency is measured | `UNVALIDATED_PRESET` |
  | `high_1080p` | `1920x1080` | `60` | Validated desktop/VM clients on fast local LAN only | `UNVALIDATED_PRESET` |
- Bitrate settings remain configurable and unset/unbenchmarked until live client validation measures actual decode quality and latency on each target.

## 6. Planned Verification Matrix (Phase 07 Gates)
| Check | Type | Current Status | Notes |
| --- | --- | --- | --- |
| Profile TOML parse & base-exclusion check | Local static check | Executed in Phase 07/08 prep | See [phase-07.md](../phase-reports/phase-07.md) |
| Library parser, path boundary, missing file, duplicate ID, safe argv unit tests | Rust/Python unit tests | `NOT_STARTED` | Requires Phase 07 implementation code |
| RetroArch launch in QEMU VM | VM runtime | `BLOCKED` | Pending Phase 06 VM + Phase 01 package lock |
| Legal homebrew ROM/demo gameplay | VM runtime | `NOT_STARTED` | Requires legal user-supplied test ROM/demo |
| Physical controller input | Hardware | `NOT_STARTED` | Separate from VM virtual input |
| Moonlight/Sunshine live stream + latency | Network / Authorized Host | `BLOCKED` | Pending client availability + authorized Sunshine host |
| Tablet `arm64` decode / performance | Tablet Hardware | `NOT_STARTED` | Pending Phases 10–14 |
