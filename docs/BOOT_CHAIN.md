# CyberDeck OS — Lenovo TB-X304L Boot Chain Research

> **Safety notice:** This document is offline Phase 11 research only. It contains **zero flash, erase, format, unlock, relock, or EDL write commands**. Do not attempt any device writes until Phases 10–11 evidence is complete, exact partition layouts and stock boot headers are verified on the physical unit, and the user grants explicit authorization.

## Current Status

| Gate | Status | Evidence |
| --- | --- | --- |
| Physical tablet identity & accessible mode | `BLOCKED` | Phase 10 not executed on hardware yet |
| Stock `boot.img` header / page size / offsets / cmdline | `UNVERIFIED` (`null`) | No physical dump or verified local stock image inspected |
| Boot partition capacity | `UNVERIFIED` (`null`) | Pending Phase 10 read-only queries |
| Stock bootloader temporary boot compatibility | `UNVERIFIED` | Prior TWRP boot was reported historically; experimental Linux / `lk2nd` temporary boot NOT re-verified |
| Secondary bootloader (`lk2nd`) commit pin | `UNVERIFIED` (`null`) | Search confirmed family/device listing; exact commit SHA & DTS file not directly inspected |
| Native TB-X304L Linux boot image | `NOT_STARTED` | Depends on Phase 11 pins + Phase 12 Linux build |

## Boot Architecture Overview (Candidate Only)

```text
Qualcomm Primary Boot Chain (NEVER MODIFY)
  PBL -> SBL1 -> TZ / RPM / HYP / Keymaster -> aboot (stock OEM bootloader)
                                                   |
                           [Candidate only — UNVERIFIED on this unit]
                                                   v
                              lk2nd (target: lk2nd-msm8952, secondary stage)
                                                   |
                           [Requires verified TB-X304L Linux kernel + DTB]
                                                   v
                       Custom MSM8917 ARM64 Kernel + Board DTB + Diagnostic initramfs
                                                   |
                                   (Later Phase 14, separate Debian 13 arm64 rootfs)
```

### Forbidden Primary Bootloader / Radio Components

Never write, erase, or modify primary bootloader or calibration partitions:
`primary-bootloader` (`sbl1`, `aboot` / stock LK), `rpm`, `trustzone` (`tz`), `hyp`, `key-storage` (`keymaster`), `modem`, `efs`, `persistent-calibration` (`persist`), `gpt`, or `radio`. Exact on-device partition names remain `UNVERIFIED` until Phase 10.

## `lk2nd` Secondary Bootloader Research

- **Repository:** `https://github.com/msm8916-mainline/lk2nd`
- **Documentation file:** `https://github.com/msm8916-mainline/lk2nd/blob/main/Documentation/devices.md`
- **Default branch (observed in search):** `main`
- **Commit SHA pinned:** `null` (`UNVERIFIED` — live repository commit not retrieved offline)
- **Licenses (observed in search):** Mixed per-component licensing — `MIT`, `BSD-3-Clause` (common in DTS files), and `GPL-2.0-only` / `GPL-2.0+` (aggregated in downstream packaging such as postmarketOS as `MIT AND BSD-3-Clause AND GPL-2.0-only`). Inspect exact `LICENSE` and file headers when pinning in Phase 12.
- **Target platform:** `lk2nd-msm8952` is the unified build target covering multiple closely related Qualcomm SoCs, including MSM8952, MSM8937, MSM8917, MSM8920, and APQ8017.
- **Lenovo Tab 4 10 listing (observed in search):** `Documentation/devices.md` lists **`Lenovo Tab 4 10x (TB-X304x)`** under `lk2nd-msm8952`. Search also surfaced the merged commit/PR title `dts: msm8952: Add Lenovo Tab 4 10(TB-X304x) support`.
  - **Unverified details:** exact DTS filename, exact board/compatible strings matched for TB-X304L vs TB-X304F vs TB-X304X, panel detection coverage for Lenovo Tab 4 10 revisions, and exact commit SHA.
- **Documented upstream build invocation (from `Documentation/building.md` search summary; NOT executed here):**
  - `make TOOLCHAIN_PREFIX=arm-none-eabi- lk2nd-msm8952` producing `build-lk2nd-msm8952/lk2nd.img`.
  - Documented debug flags: `DEBUG=` (default `1`, `2` verbose), `DEBUG_FBCON=1` (framebuffer console logging), `LK2ND_FORCE_FASTBOOT=1` (force fastboot menu), `LK2ND_FASTBOOT_DELAY=<ms>`.
  - **Important caveat:** Confirm exact Makefile targets, toolchain version, and flags at the pinned commit before building in Phase 12.

### Secondary Payload Placement & Safety Rules

- `lk2nd` is a **secondary bootloader** — its presence in the repository does **not** prove display, storage, or mainline Linux kernel support on the TB-X304L.
- General upstream `lk2nd` documentation for MSM89x7 devices describes placing `lk2nd` at the beginning of the `boot` partition and placing the OS kernel/initramfs image at a **512 KiB offset** (so the OS image does not overwrite `lk2nd` when loaded via `lk2nd`'s fastboot interface).
  - **Status for TB-X304L:** `UNVERIFIED`. Do **NOT** hardcode `512 KiB` or any other offset for this tablet until both the exact pinned `lk2nd` source for `TB-X304x` and the actual physical `boot` partition size are verified.
- **Temporary vs. persistent boot:**
  - Upstream `lk2nd` documentation describes testing via tethered temporary boot before considering any persistent write, noting that some OEM bootloaders reject tethered boot, reboot, or fall back to normal boot/EDL.
  - Although historical TWRP boot was previously reported on this tablet, **whether stock `aboot` supports temporary boot of `lk2nd.img` or a custom ARM64 Linux boot image is `UNVERIFIED`**.
  - Never assume `lk2nd` can chain-load a second stage without writing until confirmed against the exact `lk2nd` source and tested with explicit authorization in Phase 13.
  - No `boot` partition write commands are listed or authorized in Phase 11.

## Stock Boot Image Header (Unverified)

All fields below require direct read-only acquisition and inspection with vetted Android boot-image parsing tools (or verified matching stock firmware) before Phase 12 packaging can pass:

| Field | Value | Verified |
| --- | --- | --- |
| Android boot header version | `null` | `false` |
| Page size (bytes) | `null` | `false` |
| Kernel load offset / base | `null` | `false` |
| Ramdisk load offset | `null` | `false` |
| Tags / DTB offset | `null` | `false` |
| Kernel command line | `null` | `false` |
| Appended DTB vs separate `dt.img` / QCDT | `null` | `false` |
| Physical `boot` partition size (bytes) | `null` | `false` |
| Physical `recovery` partition size (bytes) | `null` | `false` |
| `max-download-size` (fastboot) | `null` | `false` |

If Phase 12 starts before these fields are verified, Phase 12 may compile raw kernel/DTB/initramfs outputs only and must keep final boot-image packaging `BLOCKED`.

## Early Console & Debug Strategy (Candidate Only)

| Channel | Status on TB-X304L | Notes |
| --- | --- | --- |
| Hardware UART | `UNVERIFIED` | MSM8917 BLSP UART works on family boards; physical test pads, voltage level, and case access on TB-X304L unknown |
| `lk2nd` framebuffer console (`DEBUG_FBCON=1`) | `UNVERIFIED` | Depends on `lk2nd` initializing the specific panel revision present on this unit |
| Linux early framebuffer / `simplefb` / DRM console | `UNVERIFIED` | Requires verified reserved-memory / display handoff or MSM8917 MDSS + exact panel timings |
| USB gadget (networking / serial console) | `UNVERIFIED` | MSM8917 uses ChipIdea `qcom,ci-hdrc` (not DWC3); depends on PHY/VBUS/role wiring. Do **not** promise ADB in native Linux |

## Initial Root Filesystem Strategy

1. **First bring-up (Phases 12–13):** RAM-resident minimal diagnostic initramfs only (read-only storage enumeration, kernel/DT/memory/console checks, no automatic read-write mounts, no partitioning, no format).
2. **Removable media (optional):** microSD rootfs only after `sdhci-msm` detection, card-slot power/detect GPIO, and boot path are proven on hardware.
3. **Internal eMMC:** Read-only inspection first. Persistent Debian 13 `arm64` installation requires a verified GPT layout, tested recovery path, and separate explicit user approval (Phases 14–15).

## Known Entry Modes (Community-Reported, Unverified on This Unit)

- **Fastboot:** Community docs report holding `Volume Up + Power` during boot; verify read-only behavior on physical device in Phase 10.
- **EDL (9008):** Qualcomm MSM8917 supports Emergency Download mode (community docs report USB plug-in with `Volume Up` while powered off). **EDL writes are strictly forbidden** under project safety rules during Phases 00–14.
- **Current device state:** LineageOS 17.1 was previously reported bootlooping; do **not** treat LineageOS as a working fallback.
