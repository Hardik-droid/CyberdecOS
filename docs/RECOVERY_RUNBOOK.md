# CyberDeck OS: TB-X304L Recovery Runbook and Preflight Checklist

Status: TEMPLATE / BLOCKED (pending physical TB-X304L evidence, Phase 10-12 completion, and verified recovery assets)
Target: `tablet-tbx304l` (Lenovo Tab 4 10 LTE TB-X304L, Qualcomm MSM8917, Debian `arm64`)
Policy: `allow_flash = false` (`config/targets/tablet-tbx304l.toml`)

> **Critical safety statement:** This document contains **zero** flash, erase, format, unlock, relock, EDL write, or raw block write commands. Nothing in this runbook authorizes touching a physical tablet. Every hardware operation requires separate, explicit user approval and verified evidence.

## 1. Honest Backup and Stock-Image Status

Do not assume a working rollback path exists until proven on the physical unit:

- **Stock firmware URL:** **NONE verified or provided.** No download URL, mirror, hash, or local stock image path is claimed or fabricated in this repository.
- **Personal data backup:** **NONE exists.** Do not claim user data, `boot`, `recovery`, `modem`, `efs`, or `persist` images have been backed up until a verified local read-only backup actually exists with recorded SHA-256 digests in gitignored `recovery/`.
- **Existing LineageOS 17.1 state:** Reported as **bootlooping** historically. LineageOS 17.1 is **NOT** a verified fallback or guaranteed restore path.
- **Observed local recovery file (unverified):** `D:\tab\platform-tools-latest-windows\platform-tools\twrp.img` was observed by directory listing only. Its SHA-256 digest, model compatibility, boot header, and provenance are **UNVERIFIED**. Do not trust it by filename.
- **Official vendor avenue (not downloaded or verified here):** Lenovo Rescue and Smart Assistant (LMSA) is documented only as a user-operated avenue to investigate independently if official stock recovery media is needed.

## 2. Forbidden Partitions (Never Modify)

Per `AGENTS.md`, `config/targets/tablet-tbx304l.toml`, `docs/PARTITIONS.md`, and `scripts/windows/Verify-TabletRelease.ps1`, the following partition classes are strictly forbidden from any write, erase, format, or overwrite operation:

- Primary bootloader: `primary-bootloader`, `bootloader`, `aboot`, `abootbak`, `sbl1`, `sbl1bak`
- Power / security firmware: `rpm`, `rpmbak`, `tz`, `tzbak`, `trustzone`, `hyp`, `hypbak`, `key-storage`, `keymaster`, `keymasterbak`, `sec`, `cmnlib`, `cmnlib64`
- Radio / modem / NV calibration: `modem`, `radio`, `non-hlos`, `dsp`, `apdp`, `msadp`, `dpo`, `efs`, `fsg`, `fsc`, `modemst1`, `modemst2`
- Persistent calibration / config: `persist`, `persistent-calibration`, `config`, `devinfo`
- Partition table: `gpt`, `pgpt`, `sgpt`, `primary-gpt`, `backup-gpt`

Never relock the bootloader. Never run blanket erase or raw block writes to an unverified device path.

## 3. Mandatory Preflight Gate (All Items Required)

Every checkbox below must be verified with recorded evidence before even proposing a single reversible physical boot test:

- [ ] **Phase 10 complete:** Read-only diagnostics collected and sanitized (`diagnostics/`), confirming `ro.product.model == TB-X304L`, `ro.board.platform`, exact accessible mode (`fastboot` or `recovery`), and full GPT / partition sizes.
- [ ] **Exactly one device:** Device count verified as exactly `1` (stop immediately on `0` or `>1` devices).
- [ ] **Unlock status verified:** Current bootloader unlock status directly confirmed (`true`) on the physical device, not assumed from historical notes.
- [ ] **Phase 11 complete:** Upstream commits, licenses, stock `boot.img` header fields, page size, offsets, and `lk2nd` placement rules verified and pinned in `device/lenovo-tbx304l/board/hardware.json`.
- [ ] **Phase 12 complete:** ARM64 kernel, TB-X304L DTB, and minimal read-only diagnostic initramfs compiled cleanly for `aarch64-linux-gnu` with verified manifests and zero `x86_64`/`amd64` contamination.
- [ ] **Partition capacity verified:** Exact target partition capacity in bytes verified from the physical tablet (`null` or estimated sizes block progression). Image size is strictly within verified capacity.
- [ ] **Verified recovery path ready:** Known-good, model-matched recovery image or return method tested or independently verified, with SHA-256 recorded locally. LineageOS 17.1 is not counted as verified.
- [ ] **Power and cabling:** Battery charge sufficient and verified (do not test on critically low battery), stable USB data cable connected directly to host port.
- [ ] **Offline guard verifier PASS:** `scripts/windows/Verify-TabletRelease.ps1` executed offline against the candidate manifest and returned exit code `0` (`PASS`) with no duplicate keys, no traversal, valid SHA-256, valid target/arch, non-forbidden partition, and fresh consent.
- [ ] **Fresh explicit consent:** User reviewed the exact single proposed operation, data risk, recovery limits, and destination partition (if any), and gave explicit approval timestamped within the last 24 hours.
- [ ] **No blind commands:** Proposed action reviewed individually against upstream source evidence before execution. Prefer reversible temporary boot when validated on this exact image and stock bootloader.

## 4. Offline Verifier Check (Read-Only, Zero Device I/O)

Run this offline verifier on Windows PowerShell 5.1 before reviewing any tablet release bundle. It never calls device tools and never writes files:

```powershell
powershell -NoProfile -File .\scripts\windows\Verify-TabletRelease.ps1 -ManifestPath '<path-to-manifest.json>' -Json
```

Expected refusal behavior: exit code `1` or `2`, `verdict: "REFUSED"`, explicit error codes and reasons on stderr, and no device serial numbers printed.

## 5. Stop-on-Error Recovery Protocol

If any approved physical test or later approved installation behaves unexpectedly:

1. **STOP immediately.** Do not retry, escalate to raw writes, run blanket erase, or issue guessed recovery commands.
2. **Do not relock** the bootloader.
3. **Preserve evidence locally.** Record the exact step attempted, observed screen state (blank screen does not prove failure; logo does not prove Linux boot), exact command output, UTC timestamp, and bundle SHA-256 inside gitignored `diagnostics/`. Sanitize before sharing.
4. **Revert only via a verified path.** If a temporary boot was used, power-cycle or return to the verified bootloader/recovery mode only after confirming safe steps for the observed mode. If a persistent write failed mid-way, do not reboot blindly into an unknown state; inspect status read-only and seek user review with the verified local recovery image (if one exists) before any recovery write.
5. **Update the hardware matrix** (`tests/hardware/matrix-template.json` copied to a dated run file) accurately with `BROKEN`, `PARTIAL`, or `UNTESTED`, never hiding regressions.
6. **Change one variable at a time.** Do not combine kernel, DTB, initramfs, and userspace edits in a single retry.

## 6. Post-Operation Evidence Record (Template)

Fill this block only after an authorized physical run actually completes:

```text
Run date (UTC):        null
Build ID:              null
Kernel commit SHA:     null
DTB commit SHA:        null
lk2nd commit SHA:      null
Manifest SHA-256:      null
Device model verified: null (never record raw serial, IMEI, MAC, or IP)
Operation type:        null (e.g., temporary boot only / approved persistent write)
Destination partition: null (must never be a forbidden partition)
Recovery image SHA256: null (or NONE if unavailable)
Observed outcome:      null
Sanitized log path:    null
Next authorized step:  null
```

## 7. Explicit User Approval Record (Template)

Do not treat this template as granted approval:

```text
explicit_write_approved: false
consent_timestamp_utc:   null
scope_of_single_action:  null
acknowledged_data_risk:  false
recovery_plan_verified:  false
```
