# CyberDeck OS — Lenovo TB-X304L Partition Safety & Layout Status

> **Critical safety rule:** The actual GPT, partition names, block device numbers, byte sizes, filesystem types, and boot offsets for this physical Lenovo TB-X304L are **UNKNOWN / UNVERIFIED**. This document contains **zero flash, erase, format, `dd`, QFIL, or EDL write commands**. Unknown partition layout blocks **all** flash-related work.

## Layout Verification State

- **Physical `/proc/partitions`:** `UNVERIFIED` (`null`) — Phase 10 not yet executed on hardware.
- **Physical `/dev/block/bootdevice/by-name`:** `UNVERIFIED` (`null`) — Phase 10 not yet executed on hardware.
- **Physical `/proc/mounts`:** `UNVERIFIED` (`null`) — Phase 10 not yet executed on hardware.
- **Fastboot `partition-size:*` / `partition-type:*`:** `UNVERIFIED` (`null`) — Phase 10 not yet executed on hardware.
- **Stock `boot.img` layout & `lk2nd` offset:** `UNVERIFIED` (`null`) — never hardcode offsets from another device or historical note.

## Partition Safety Classification (Conceptual Only — Exact On-Device Names Unverified)

### 1. Forbidden Partitions — NEVER Write, Erase, Format, or Overwrite

Per `AGENTS.md` and `config/targets/tablet-tbx304l.toml`:

| Logical Class | Typical Qualcomm MSM8917 Examples (UNVERIFIED on this unit) | Policy |
| --- | --- | --- |
| Primary bootloader | `sbl1`, `sbl1bak`, `aboot`, `abootbak` | **FORBIDDEN** |
| RPM | `rpm`, `rpmbak` | **FORBIDDEN** |
| TrustZone / hypervisor | `tz`, `tzbak`, `hyp`, `hypbak` | **FORBIDDEN** |
| Key storage / security | `keymaster`, `keymasterbak`, `sec`, `cmnlib`, `cmnlib64` | **FORBIDDEN** |
| Modem / radio | `modem`, `NON-HLOS`, `dsp`, `apdp`, `msadp`, `dpo` | **FORBIDDEN** |
| EFS / NV calibration | `modemst1`, `modemst2`, `fsg`, `fsc` | **FORBIDDEN** |
| Persistent calibration | `persist`, `config`, `devinfo` | **FORBIDDEN** |
| Partition table | Primary & backup `GPT` | **FORBIDDEN** |

> Do **not** assume any example name above exists verbatim on this tablet until Phase 10 inspects the live symlink table.

### 2. Read-Only Discovery Targets (Phase 10 Allowlist Only)

Sizes, types, and offsets remain `null` until Phase 10 executes with user approval:

| Partition | Fastboot Type | Fastboot Size (Bytes) | `/proc/partitions` Block Count | Verified | Notes |
| --- | --- | --- | --- | --- | --- |
| `boot` | `null` | `null` | `null` | `false` | Must confirm exact size before evaluating any `lk2nd` or Linux boot candidate |
| `recovery` | `null` | `null` | `null` | `false` | Recovery backup/path must be verified before any persistent change |
| `system` | `null` | `null` | `null` | `false` | Reported LineageOS 17.1 bootloop; do not treat as working fallback |
| `userdata` | `null` | `null` | `null` | `false` | Do **not** erase automatically; user data risk must be assessed separately |
| `cache` | `null` | `null` | `null` | `false` | Unknown |
| `vendor` (if present) | `null` | `null` | `null` | `false` | Unknown (depends on Android/Treble layout) |

## Community / Historical References Noted (Do Not Trust Blindly)

- `SevenMaxs/android_device_lenovo_tb_x304l` (`https://github.com/SevenMaxs/android_device_lenovo_tb_x304l`) references TWRP backup targets including `/modem` and standard recovery mount points; actual sizes/offsets were **not** retrieved during search and must **not** be copied without checking the real tablet.
- Stock firmware distribution for TB-X304L (e.g., Android 8.1.0 builds) is reported to use Qualcomm QFIL/EDL packages including `prog_emmc_firehose_8917_ddr.mbn`, `boot.img`, and `recovery.img` via official **Lenovo Rescue and Smart Assistant (LMSA)** or community mirrors (such as Lolinet).
  - **Policy:** Never trust community firmware files without verifying provenance and cryptographic digests. Never run QFIL/EDL write tools during Phases 00–14. Official LMSA is documented only as a user-operated stock reference/recovery avenue to investigate later if needed.

## Local Files Observed on Execution Host (Unverified)

- `D:\tab\platform-tools-latest-windows\platform-tools\twrp.img` — observed by filename in directory listing only.
  - **SHA-256:** `null` (not hashed or inspected in this task)
  - **Model / provenance / boot header:** `UNVERIFIED`
  - **Rule:** Do **not** trust this image by filename. In Phase 10, pass `-LocalFirmwareDir` (read-only hashing) only when the user approves inventorying local firmware files.

## Gate Blocking Any Partition Writes

All persistent writes remain blocked (`allow_flash = false` in `config/targets/tablet-tbx304l.toml`) until:
1. Phase 10 confirms exact model, unlock state, accessible mode, and full read-only partition table.
2. Phase 11 pins exact `lk2nd` / kernel commits and stock `boot.img` header layout.
3. Phase 12 builds and validates a matching ARM64 candidate image within verified partition capacity.
4. Phase 13 verifies a reversible boot method and documented working recovery route.
5. The user gives separate, explicit authorization for each hardware write.
