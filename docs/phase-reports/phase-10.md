# Phase 10 — Read-Only TB-X304L Hardware Discovery
Status: `PASS` (both live read-only ADB and Fastboot discovery `PASS`; zero writes, zero reboots, zero root escalation)
Target: `tablet-tbx304l`
Environment: Windows 11 Home, Windows PowerShell 5.1, `D:\tab\platform-tools-latest-windows\platform-tools\{adb.exe,fastboot.exe}`

## Live Read-Only Fastboot Discovery (`2026-12-22T17:45:16Z`)
- **Command:** `powershell -NoProfile -ExecutionPolicy Bypass -File .\scripts\windows\Collect-DeviceDiagnostics.ps1 -Mode Fastboot` (exit `0`)
- **Sanitized output:** `diagnostics/phase10-20261222T174516Z/sanitized-diagnostics.txt` (`Total redacted: 0`)
- **Verified Fastboot Variables:**
  - `product`: `MSM8917`
  - `unlocked`: **`yes`**
  - `secure`: `yes`
  - `variant`: `QRD eMMC`
  - `max-download-size`: `0x1ff00000` (`535,822,336` B / ~`511 MiB`)
  - `partition-size:boot`: `0x4000000` (`67,108,864` B / `64 MiB`)
  - `partition-size:recovery`: `0x4000000` (`67,108,864` B / `64 MiB`)
  - `partition-size:system`: `0x100000000` (`4,294,967,296` B / `4 GiB`, `ext4`)
  - `partition-size:userdata`: `0x23f579e00` (`9,652,641,280` B / ~`8.99 GiB`, `ext4`)

## Live Read-Only ADB Discovery (`2026-12-22T17:19:50Z`)
- **Command:** `powershell -NoProfile -ExecutionPolicy Bypass -File .\scripts\windows\Collect-DeviceDiagnostics.ps1 -Mode Auto` (exit `0`)
- **Sanitized output:** `diagnostics/phase10-20261222T171950Z/sanitized-diagnostics.txt` (`Total redacted: 0`; raw file kept local-only in gitignored `diagnostics/`)
- **Verified Identity & Platform:**
  - `ro.product.model`: `Lenovo TB-X304L`
  - `ro.product.device`: `X304L`
  - `ro.build.display.id`: `lineage_TBX304-userdebug 10 QQ3A.200805.001 eng.tomin.20210408.172254 test-keys` (**currently booted cleanly in Android 10 / LineageOS, NOT bootlooping**)
  - `ro.product.cpu.abilist`: `arm64-v8a,armeabi-v7a,armeabi`
  - `ro.board.platform`: `msm8937` / `Hardware`: `Qualcomm Technologies, Inc MSM8917` (4x Cortex-A53 `0xd03`)
  - `uname -a`: `Linux localhost 3.18.140-perf-g2d1bc91f6d9d-dirty #3 SMP PREEMPT Thu Apr 8 17:25:09 +08 2021 aarch64`
  - `MemTotal`: `1921200 kB` (~`1.83 GiB`), `SwapTotal`: `1048572 kB`
- **Verified Block / Partition Mapping (`/dev/block/bootdevice/by-name`):**
  - `boot` -> `/dev/block/mmcblk0p21`
  - `recovery` -> `/dev/block/mmcblk0p22`
  - `system` -> `/dev/block/mmcblk0p24`
  - `cache` -> `/dev/block/mmcblk0p25`
  - `userdata` -> `/dev/block/mmcblk0p48` (mounted via `/dev/block/dm-0` -> `/data`)
  - Protected/radio/bootloader partitions (NEVER write): `modem` (`mmcblk0p1`), `sbl1` (`p4`), `tz` (`p8`), `aboot` (`p19`), `persist` (`p26`), `keymaster` (`p41`)
- **Verified Subsystems:**
  - Display: `/sys/class/graphics/fb0`, `fb1`
  - Power supply: `battery` (`qpnp-smbcharger-16`), `bms` (`qpnp-fg-17`), `usb` (`78db000.usb`)
  - Audio: `c051000.sound` (`card0`)
  - Wi-Fi: `wlan0`, `p2p0` (`a000000.qcom,wcnss-wlan`)
- **Permission-denied (unprivileged ADB shell, recorded honestly as `unknown`):** `/proc/partitions`, `/proc/cmdline`, `/proc/device-tree/model`, `/proc/device-tree/compatible`, `/proc/bus/input/devices`.
- **Remaining read-only check before Phase 11/12:** Fastboot `getvar` (`unlocked`, `secure`, `max-download-size`, `partition-size:boot`, `partition-size:recovery`) — requires user to manually enter fastboot/bootloader mode and run `Collect-DeviceDiagnostics.ps1 -Mode Fastboot`.

## Earlier offline prep report (historical)
Source commit: null (uncommitted workspace; git has no commits yet)
Environment: Windows 11 Home, Windows PowerShell 5.1 (NO WSL, NO Docker Desktop, NO tablet connected/queried)
What changed:
  - Implemented strict, read-only Phase 10 PowerShell collector (`scripts/windows/Collect-DeviceDiagnostics.ps1`) targeting `D:\tab\platform-tools-latest-windows\platform-tools` (`adb.exe`, `fastboot.exe`).
    - Fails closed if 0 or >1 devices are detected.
    - Uses `-s <serial>` routing internally without printing or logging raw serials.
    - Enforces a hardcoded read-only allowlist via `Assert-ReadOnlyCommand` (5 single-key `getprop` keys, 15 read-only `/proc`/`/sys`/`/dev/block` queries, 13 read-only fastboot `getvar` queries). NO root escalation, NO reboot, NO writes, NO blanket `getprop`, NO `dumpsys`.
    - Enforces bounded subprocess timeouts (`-TimeoutMs`, default 10000 ms, range 1000–60000 ms) with process kill on timeout.
    - Writes raw output only under gitignored `diagnostics/` and automatically invokes `Sanitize-Diagnostics.ps1` passing in-memory `-KnownSerials`.
    - Includes `-DryRun` flag that outputs the planned read-only actions without invoking `adb.exe` or `fastboot.exe` and without creating output files.
    - Includes optional read-only `-LocalFirmwareDir` SHA-256 inventory (never flashes or executes images).
  - Implemented strict Phase 10 diagnostics sanitizer (`scripts/windows/Sanitize-Diagnostics.ps1`).
    - Redacts caller-supplied serials/SSIDs, `adb`/`fastboot` device-list serials, labeled serial/Android IDs, IMEI/MEID/IMSI/ICCID/EID (labeled and unlabeled 14–20 digit / grouped 2-6-6-1 formats), MAC/BSSID (colon, hyphen, Cisco dot, and labeled 12-hex), IPv4 (including CIDR), IPv6 (full, compressed `::`, zone ID, prefix), Wi-Fi SSIDs/PSKs, email addresses, Authorization/Cookie headers, labeled secrets/tokens, JWTs, and known token prefixes (`ghp_`, `github_pat_`, `gho_`, `ghs_`, `glpat-`, `ya29.`, `AIza`, `AKIA`, `xox*`, `sk-`).
    - Refuses in-place overwrite (`OutputPath == InputPath`). Writes output as UTF-8 without BOM. Emits counts only (never redacted values) in `-SummaryJson`.
  - Added offline synthetic test fixtures (`tests/fixtures/diagnostics/synthetic-raw.txt`, `README.md`) and offline verification harness (`tests/fixtures/diagnostics/Test-SanitizeDiagnostics.ps1`).
Files changed:
  - `scripts/windows/Sanitize-Diagnostics.ps1`
  - `scripts/windows/Collect-DeviceDiagnostics.ps1`
  - `tests/fixtures/diagnostics/README.md`
  - `tests/fixtures/diagnostics/synthetic-raw.txt`
  - `tests/fixtures/diagnostics/Test-SanitizeDiagnostics.ps1`
  - `docs/phase-reports/phase-10.md`
Actual commands and results:
  - `powershell -NoProfile -ExecutionPolicy Bypass -File 'D:\tab\CyberDeckOS\tests\fixtures\diagnostics\Test-SanitizeDiagnostics.ps1'` | Windows PowerShell 5.1 | exit `0` | stdout | PASS (all 3 AST checks, SHA-256 immutability, UTF-8 no-BOM check, 44 total redactions, 0/42 fake sensitive patterns survived, 8/8 benign diagnostic lines preserved, in-place overwrite refused exit `2`, `-DryRun -Json` checks passed, static guard checks passed).
  - `powershell -NoProfile -ExecutionPolicy Bypass -File 'D:\tab\CyberDeckOS\scripts\windows\Collect-DeviceDiagnostics.ps1' -DryRun` | Windows PowerShell 5.1 | exit `0` | stdout | PASS (confirmed `adb.exe present: True`, `fastboot.exe present: True`, sanitizer present, 21 planned read-only ADB actions, 14 planned read-only Fastboot actions, zero device I/O invoked).
  - Live `adb.exe` / `fastboot.exe` device queries | SKIPPED (intentionally NOT executed) | N/A | N/A | BLOCKED pending physical tablet connection and explicit user approval.
Negative/regression tests:
  - Fixed real bug caught on first test run: `[Console]::Out.WriteLine` inside `Sanitize-Diagnostics.ps1` broke in-process PowerShell capture (`& $SanitizerPath -SummaryJson`) used by both `Test-SanitizeDiagnostics.ps1` and `Collect-DeviceDiagnostics.ps1`; switched stdout outputs to `Write-Output`.
  - In-place overwrite negative test (`-InputPath $fixture -OutputPath $fixture`): refused with exit code `2`.
  - Static source assertions confirmed no `dumpsys`, no blanket `getprop`, and no destructive/root verbs in collector executable code.
  - Note: live 0-device / >1-device / timeout / permission-denied tests against `adb.exe`/`fastboot.exe` cannot run safely without running those binaries (deferred until user-approved Phase 10 execution or mock binary test if desired).
Artifact names and verified digests:
  - None (Phase 10 produces scripts and local-only diagnostics, not OS image artifacts).
  - Unverified local file observed by directory listing only: `D:\tab\platform-tools-latest-windows\platform-tools\twrp.img` (NOT hashed, NOT inspected, NOT executed; provenance/compatibility `UNVERIFIED`).
Runtime evidence:
  - Offline sanitizer & `-DryRun` tests executed on Windows 11 Home / PowerShell 5.1 only.
  - **NO** physical tablet evidence collected. Model, accessible mode (`adb`/`recovery`/`fastboot`), bootloader unlock status, partition layout, kernel version, and LineageOS bootloop status remain **NOT VERIFIED**.
Known limitations and untested claims:
  - Regex-based sanitization cannot guarantee catching arbitrary unlabeled custom secrets or novel non-standard formats; always inspect sanitized output manually before sharing externally.
  - Live `adb.exe` / `fastboot.exe` subprocess execution paths (`Parse-AdbDevices`, `Parse-FastbootDevices`, `Invoke-BoundedProcess`, `-LocalFirmwareDir`) are syntax-checked and code-reviewed only; NOT runtime-tested yet.
  - `adb` / `fastboot` on the physical tablet may return partial/permission-denied outputs without root; inaccessible paths must be recorded as `unknown` rather than escalated.
Safety review:
  - Zero `adb.exe` or `fastboot.exe` invocations occurred during this session.
  - Zero real serials, IMEIs, MACs, IPs, SSIDs, emails, or tokens appear in any created file; all fixture identifiers are synthetic `FAKE TEST DATA` (`.invalid` domains, RFC 5737 `192.0.2.x`, RFC 3849 `2001:db8::`, locally administered `02:*` MACs, synthetic `FAKE*` serials/tokens).
  - Collector refuses non-allowlisted commands, root escalation, reboot, writes, blanket `getprop`, and `dumpsys`.
Decisions and tradeoffs:
  - Chose fail-closed explicit allowlist over dynamic command construction to eliminate shell injection and accidental state mutation.
  - Kept `fastboot oem device-info` outside the auto-run allowlist because OEM implementations vary; stick strictly to standard `fastboot getvar` queries first.
  - Kept raw diagnostics in gitignored `diagnostics/` and never modified raw inputs in place.
Next exact action:
  - Connect the single Lenovo TB-X304L tablet only when the user explicitly approves read-only Phase 10 discovery, verify the user wants `twrp.img` hashed read-only or left untouched, and run `scripts\windows\Collect-DeviceDiagnostics.ps1 -DryRun` followed (after approval) by live read-only collection in the accessible mode (`-Mode Adb` or `-Mode Fastboot` or `-Mode Auto`). Do NOT reboot, unlock, erase, or flash.
