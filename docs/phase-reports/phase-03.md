# Phase 03 — QEMU Boot, Automated Serial Smoke Test
Status: BLOCKED
Target: `virtual-x86_64` (Debian 13 `trixie` `amd64`, generic kernel, QEMU direct-kernel boot)
Source commit: none (Git repository initialized with 0 commits; no commit performed in this session)
Environment: Windows 11 Home, Windows PowerShell 5.1.26100.10248, Python 3.13.7 (via `py -3`), QEMU 11.2.0 (`v11.2.0-12142-g6a538989ad`) & `qemu-img` 11.2.0 installed at `C:\Program Files\qemu\` (not on `PATH`), no WSL, no Docker Desktop, no tablet access

> **Honest status note:** Local harness implementation, PowerShell launcher upgrade for QEMU 11.2.0 (SDL display + serial logging + comma/space escaping + serial log retention), syntax/fail-closed checks, and 29 Python `unittest` tests (including mocked `Popen` simulations) passed. **Actual QEMU guest boot execution is `BLOCKED`** because no real Phase 02 `virtual-x86_64` artifact bundle exists yet (`artifacts/virtual-x86_64/<build-id>/` awaits GitHub Actions CI build from the verified Phase 01 lock). Synthetic test fixtures and mocked `Popen` runs in this phase are NOT evidence of a real QEMU boot or Linux kernel execution.

## What changed
- Upgraded `scripts/windows/Start-Virtual.ps1` (Windows PowerShell 5.1, `Set-StrictMode -Version Latest`, CRLF endings, spaces- and commas-in-path safe):
  - Added `-Display <auto|sdl|gtk|none>` (`auto` maps to `sdl` in `-Mode gui`, `none` in `-Mode console`).
  - Added `-SerialLog <path>` and `-SerialMode <stdio-and-log|file|stdio>` (default `stdio-and-log`, writing to `<repo>\work\vm-runs\<runId>\serial.log` or user-supplied `-SerialLog`).
  - Uses QemuOpts backends with doubled-comma (`,,`) escaping for BOTH `-chardev stdio,id=cdserial0,logfile=<esc>,signal=off -serial chardev:cdserial0` and `-chardev file,id=cdserial0,path=<esc> -serial chardev:cdserial0` (empirically verified on QEMU 11.2.0; avoids the `-serial file:` non-QemuOpts comma asymmetry flagged in #47 and #50).
  - Creates the `-SerialLog` parent directory before launch.
  - Fixed `#50` cleanup bug: when `-KeepOverlay` is off and the default `<runDir>\serial.log` is used, `finally` removes disposable `kernel`, `initramfs`, and disk/overlay files while preserving `serial.log` (verified against QEMU 11.2.0 fast-fail exit on a synthetic non-bootable bundle).
  - Validates `-SerialLog` rejects control characters (`\r`, `\n`, `\x00`).
  - Keeps fail-closed `qemu_smoke.py --verify-only` pre-flight, `-nic none` default, `-no-reboot`, disposable QCOW2 overlay / raw copy, post-run SHA-256 verification of original bundle, and refuses to install QEMU/Hyper-V/WSL/Docker Desktop.
- Minor hardening in `scripts/ci/qemu_smoke.py` (Python 3.11+ stdlib only, LF endings):
  - On EOF after log truncation (`log_truncated=True`), classifies against the rolling 8 KiB tail buffer (`eof_text`) instead of the truncated prefix so late markers/failures are not missed if they arrive right at EOF without trailing whitespace.
  - Pre-flight verifier, disposable copy/overlay, fixed argument array (`shell=False`, `-nic none`, `-no-reboot`), post-run integrity verification, and stream-safe live marker matching remain aligned with `scripts/linux/verify-artifacts.sh` and `distro/init/cyberdeck-smoke-test.{service,sh}`.
- Maintained `tests/vm/test_qemu_smoke.py` (`unittest`, LF endings): 29 tests covering pre-flight verification, negative security/integrity cases, serial classification, command builder safety, and mocked `Popen` simulations (explicitly labeled unit-test simulations, NOT real QEMU boot).

## Files changed
- `scripts/windows/Start-Virtual.ps1`
- `scripts/ci/qemu_smoke.py`
- `tests/vm/test_qemu_smoke.py` (unchanged in Wave 2/3; re-verified)
- `docs/phase-reports/phase-03.md`

No files outside assigned ownership were modified. No commits or pushes were made.

## Actual commands and results
All commands executed on `2026-12-21T02:34:22Z` (UTC) in `D:\tab\CyberDeckOS` under Windows PowerShell 5.1.26100.10248, Python 3.13.7, and QEMU 11.2.0 (`C:\Program Files\qemu\`):

- QEMU 11.2.0 capability probes (`qemu-system-x86_64.exe --version`, `qemu-img.exe --version`, `-display help`, `-chardev help`, `-accel help`)
  - Exit code: `0`
  - Observed: `QEMU emulator version 11.2.0 (v11.2.0-12142-g6a538989ad)`, `qemu-img version 11.2.0`; display backends include `none`, `gtk`, `sdl`; chardev backends include `stdio`, `file`; accelerators include `tcg`, `whpx`.
- Empirical QEMU 11.2.0 option/comma-escaping probes (temp dir with spaces & commas, synthetic missing kernel so QEMU fails fast, NO guest boot; temp dir deleted after):
  - `-chardev stdio,id=cdserial0,logfile=<,,>,signal=off -serial chardev:cdserial0` with `-display none` and `-display sdl`: exit `1` on missing kernel, `logfile created=True`, exact filename `serial,log test.txt`.
  - `-chardev stdio` with unescaped comma: exit `1` (`Invalid parameter 'test dir\serial'`).
  - `-chardev file,id=cdserial0,path=<,,> -serial chardev:cdserial0`: exit `1` on missing kernel, `logfile created=True`.
  - `-serial file:<,,>`: exit `1` (`open ...,,... failed`, `logfile created=False`). `-serial file:<unescaped>`: exit `1` on missing kernel, `logfile created=True`.
  - `-drive file=<,,>,format=raw,if=virtio`: exit `1` on missing kernel (parsed cleanly).
- `py -3 -m py_compile scripts/ci/qemu_smoke.py tests/vm/test_qemu_smoke.py`: exit `0`
- `py -3 -m unittest tests/vm/test_qemu_smoke.py -v`: exit `0` (`Ran 29 tests in 1.951s`, `OK`)
- PS 5.1 AST parse on `scripts/windows/Start-Virtual.ps1`: `AST parse errors: 0`
- `Start-Virtual.ps1 -DryRun -Mode gui -ArtifactDir <temp-comma-space-bundle> -SerialLog <temp-comma-space-log>` (synthetic bundle, deleted after):
  - Exit code: `0`
  - Observed: `DryRun: Mode=gui, Display=sdl, SerialMode=stdio-and-log, DiskMode=overlay, Format=qcow2, Accel=tcg, Networking=disabled (-nic none)`, `QEMU Found: True`, `QEMU Path: C:\Program Files\qemu\qemu-system-x86_64.exe`, `-vga std -display sdl`, `-chardev "stdio,id=cdserial0,logfile=...,,...,signal=off" -serial chardev:cdserial0`.
- `Start-Virtual.ps1 -DryRun -Mode console -ArtifactDir <temp-comma-space-bundle>`:
  - Exit code: `0`
  - Observed: `Display=none`, `SerialMode=stdio-and-log`, `DiskMode=overlay`, `Format=qcow2`, `Serial Log: <temp-run-dir>\serial.log`.
- `Start-Virtual.ps1 -DryRun -Mode gui -SerialMode file -ArtifactDir <temp-comma-space-bundle> -SerialLog <temp-comma-space-log>`:
  - Exit code: `0`
  - Observed: `-chardev "file,id=cdserial0,path=...,,..." -serial chardev:cdserial0`.
- `Start-Virtual.ps1 -DryRun -ArtifactDir 'D:\tab\CyberDeckOS\work\missing dir with spaces'`:
  - Exit code: `2` (fail-closed)
- `py -3 scripts/ci/qemu_smoke.py --dry-run --artifact-dir <temp-comma-space-bundle> --json`:
  - Exit code: `0`, `status: "PASS"`, `qemu_launched: false`, `disk_mode: "overlay"`, `drive_format: "qcow2"`, `qemu_command[0]: "C:\\Program Files\\qemu\\qemu-system-x86_64.exe"`, `source_integrity_preserved: true`.
- `Start-Virtual.ps1 -Mode console -ArtifactDir <synthetic-nonbootable-bundle> -WorkDir <temp-work>` (fast-fail test of #50 cleanup fix, deleted after):
  - `qemu-img` created `rootfs-overlay.qcow2` cleanly; QEMU exited `1` (`qemu: linux kernel too old to load a ram disk` because fixture is synthetic text, NOT a real kernel); disposable `kernel`, `initramfs`, and `rootfs-overlay.qcow2` were removed while `serial.log` survived cleanup.

## Negative/regression tests
- All 29 unit tests in `tests/vm/test_qemu_smoke.py` cover tampered digest, missing file, extra payload, path traversal, wrong target/arch/boot_method, duplicate names/keys, size mismatch, unsafe `smoke_arg`, serial classification (valid marker, mismatched build-id, suffix mismatch, kernel panic, root mount fail, emergency shell, guest `CYBERDECK_BOOT_FAIL:<reason>`, timeout, early exit), split-chunk marker, truncated log tail detection, post-run source mutation, overlay mode `qemu-img` invocation, and clean termination (simulated `Popen`, NOT real QEMU boot).
- `#50` default `serial.log` preservation verified directly via `Start-Virtual.ps1` invocation against QEMU 11.2.0 (synthetic non-bootable kernel; NOT a guest boot).
- Comma- and space-containing paths verified empirically on QEMU 11.2.0 for `-chardev stdio,logfile=`, `-chardev file,path=`, and `-drive file=`.

## Artifact names and verified digests
- Real Phase 02 build artifacts: **NONE** (awaiting GitHub Actions `build-virtual.yml` run).
- All synthetic fixtures and temp dirs created during verification were deleted afterward.

## Runtime evidence
- Real QEMU direct-kernel boot: **BLOCKED / NOT_STARTED**
- Two consecutive fresh QEMU boots with independent mutable copies/overlays: **NOT_STARTED**
- Guest `systemd` PID 1 / D-Bus / `udev` / Debian 13 `amd64` / root mount check (`CYBERDECK_BOOT_OK:<build-id>`): **NOT_STARTED**
- Real guest `vm-serial.log`: **NONE** (never fabricated)
- Mocked subprocess launcher simulations (`simulated=true`): **PASS** in `tests/vm/test_qemu_smoke.py` only.

## Known limitations and untested claims
- **Phase 03 acceptance gates remain open** until a real Phase 02 `virtual-x86_64` bundle is built on GitHub Actions (`ubuntu-24.04`) and booted in QEMU (both CI smoke test and local Windows QEMU 11.2.0 SDL + console runs).
- `qemu_smoke.py` keeps `build_id` regex `^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$` (accepting uppercase `T`/`Z` from `build-virtual.sh`); `@linux-ci-builder` is aligning `common.sh`/`Invoke-BuildBackend.ps1` (#48).
- Note on `Start-Virtual.ps1`: when `-KeepOverlay` is off and default `<runDir>\serial.log` is preserved, an empty-ish run directory holding only `serial.log` remains under `work\vm-runs\` (gitignored) so serial evidence is not lost.
- `virtual-x86_64` QEMU tests never prove Qualcomm MSM8917 / Lenovo TB-X304L hardware compatibility.

## Safety review
- Zero tablet/ADB/Fastboot commands executed.
- Zero WSL, Hyper-V, Docker Desktop, or QEMU installations performed.
- No `shell=True`, `Invoke-Expression`, or `cmd /c`; fixed argument arrays only.
- External networking disabled by default (`-nic none`).
- Original release payloads are never mutated directly; disposable copy or QCOW2 overlay is used and original SHA-256 hashes are re-verified after exit.
- No passwords, tokens, keys, emails, device serials, MACs, or private IP addresses appear in any owned file.

## Next exact action
1. Once coordinator/user pushes to GitHub and `build-virtual.yml` produces a verified Phase 02 `virtual-x86_64` bundle (with CI `vm-serial.log` and `smoke-result.json`), download and verify it into `artifacts/virtual-x86_64/<build-id>/`.
2. Run two consecutive fresh local Windows QEMU 11.2.0 smoke boots + one tampered-copy negative test:
   ```powershell
   py -3 scripts/ci/qemu_smoke.py --artifact-dir artifacts/virtual-x86_64/<build-id> --serial-log work/phase03-run1/vm-serial.log --json-out work/phase03-run1/result.json --json
   py -3 scripts/ci/qemu_smoke.py --artifact-dir artifacts/virtual-x86_64/<build-id> --serial-log work/phase03-run2/vm-serial.log --json-out work/phase03-run2/result.json --json
   ```
3. Launch interactively with SDL GUI + serial log via `Start-Virtual.ps1`:
   ```powershell
   powershell -NoProfile -ExecutionPolicy Bypass -File scripts/windows/Start-Virtual.ps1 -Mode gui -Display sdl -SerialMode stdio-and-log -ArtifactDir artifacts/virtual-x86_64/<build-id>
   ```
4. Update `STATE.json` and `docs/phase-reports/phase-03.md` only after real guest boot markers and checksums are captured.
