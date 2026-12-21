# Phase 03 — QEMU Boot, Automated Serial Smoke Test
Status: PASS (verified locally on Windows 11 Home QEMU 11.2.0 with real Debian 13.8 bundle; CI `virtual-build-004` re-run pending for `qemu_smoke.py` fix)
Target: `virtual-x86_64` (Debian 13 `trixie` `amd64`, generic kernel `6.12.122+deb13-amd64`, QEMU direct-kernel boot)
Source commit: `015e2858cca5` (artifact bundle) + local uncommitted fix in `scripts/ci/qemu_smoke.py`, `distro/init/cyberdeck-smoke-test.sh`, `tests/vm/test_qemu_smoke.py`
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

## Live Real-QEMU Execution Evidence (2026-12-21)

### Root Cause of CI Run `50717902840` Trailing Bracket Failure
- Raw byte inspection of `artifacts/virtual-x86_64/virtual-x86_64-20261221T025947Z-015e2858cca5/vm-serial.log` (offset `45158`, `45,298` bytes):
  ```text
  [   14.758602] smoke-test.sh[354]: CYBERDECK_BOOT_OK:virtual-x86_64-20261221T025947Z-015e2858cca5[   14.786562] [drm] Initialized bochs-drm 1.0.0 for 0000:00:01.0 on minor 0
  ```
- Every guest check inside `smoke-test.sh` passed; `bochs-drm`'s kernel `printk` timestamp `[   14.786562]` interleaved directly onto `ttyS0` without a newline.
- Fix without weakening identity matching:
  - `scripts/ci/qemu_smoke.py`: recognizes **only** exact Linux kernel `printk` timestamps (`\[\s*\d+\.\d+\]`) as interleaving boundaries (and holds back incomplete timestamps ending a live chunk until `]`). Exact `build_id` equality stays enforced (`id[`, `id[garbage]`, `id-spoof[   14.786562]`, and `id.extra[   14.786562]` all fail closed with `BAD_ARTIFACT`).
  - `distro/init/cyberdeck-smoke-test.sh`: emits a trailing space before `\n` on both markers for future builds.
  - `tests/vm/test_qemu_smoke.py`: added regression test covering the exact real CI line, chunk-split mid-timestamp, and spoof rejections.
  - `py -3 -m unittest tests/vm/test_qemu_smoke.py tests/vm/test_verify_artifacts.py tests/vm/test_pipeline_integration.py` -> **exit `0`** (`79` tests ran, `OK (skipped=1)` Windows symlink skip).

### Executed Real QEMU 11.2.0 Runs (Windows 11 Home, TCG, `-nic none`, `-no-reboot`)
- **Boot #1** (`2026-12-21T04:39:42Z` -> `04:40:19Z`, `37.035s`, `simulated: false`, disposable QCOW2 overlay):
  - Exit code: `0`, Status: **`PASS`**
  - Observed marker: `CYBERDECK_BOOT_OK:virtual-x86_64-20261221T025947Z-015e2858cca5` (at kernel `t=29.247662s`)
  - Verified guest lines: `Linux version 6.12.122+deb13-amd64`, `EXT4-fs (vda): mounted filesystem ee4afacb-1b2f-4200-83f3-8280c98c1ce5 r/w`, `systemd 257.13-1~deb13u1`, `Detected virtualization qemu.`
  - `log_bytes_captured`: `44,684` (`log_truncated: false`), `source_integrity_preserved: true`
  - Evidence: `work/phase03-run1/vm-serial.log`, `work/phase03-run1/result.json`
- **Boot #2** (`2026-12-21T04:40:19Z` -> `04:40:54Z`, `34.398s`, `simulated: false`, fresh independent disposable QCOW2 overlay):
  - Exit code: `0`, Status: **`PASS`**
  - Observed marker: `CYBERDECK_BOOT_OK:virtual-x86_64-20261221T025947Z-015e2858cca5`
  - `log_bytes_captured`: `44,684` (`log_truncated: false`), `source_integrity_preserved: true`
  - Evidence: `work/phase03-run2/vm-serial.log`, `work/phase03-run2/result.json`
- **Negative tampered-artifact test** (`2026-12-21T04:40:54Z` -> `04:40:56Z`, `work/phase03-neg-tampered` with `TAMPERED` appended to copied `boot-instructions.md`, original bundle untouched):
  - Exit code: `2`, Status: **`BAD_ARTIFACT`**, `qemu_launched: false`
  - Reason: `Size mismatch for 'boot-instructions.md': manifest=1435, actual=1443`
  - Evidence: `work/phase03-neg-result.json` (temp tampered dir deleted cleanly afterward).
- **Interactive QEMU 11.2.0 SDL GUI launch** (`2026-12-21T04:41:13Z`, daemon PID `32480`, `MainWindowTitle: QEMU`):
  - Command: `Start-Virtual.ps1 -ArtifactDir ... -Mode gui -Display sdl -SerialMode file -SerialLog work/interactive-sdl/serial.log -DiskMode overlay -KeepOverlay`
  - Real overlay: `work/vm-runs/run-20261221T044110Z-7990640d/rootfs-overlay.qcow2` (`-nic none`, smoke arg disabled for normal boot).
  - Live serial log verified growing (`27,597+` bytes, mounted `EXT4-fs (vda)` r/w). Window left open for user interaction.

### Remaining Caveats
- Note: `cyberdeck-smoke-test.sh` and `qemu_smoke.py` fixes are verified locally; commit/push a new tag (`virtual-build-004`) if a green GitHub Actions `build-virtual.yml` badge is desired.
- This is a console-only Debian 13 `amd64` VM (`virtual-x86_64.gui` stays `NOT_STARTED` until Phase 05 Rust + Slint shell under Cage/Wayland). Does NOT claim TB-X304L hardware compatibility.

## Wave 3 Harness Upgrade (Dev Login, Quiet Boot, 1280x800 `virtio-vga`, Multi-Phase Markers, QMP Screendump)
Status: **Offline/option-parse verified** (new Wave 3 Phase 04/05 guest boots remain pending CI `build-virtual.yml` run; earlier Phase 03 real Debian 13.8 boot evidence above remains intact).

### Changes
- `scripts/windows/Start-Virtual.ps1` (PS 5.1 StrictMode, CRLF, pure ASCII, spaces+commas safe):
  - Added `-ConfigureDevLogin`: prompts twice via `Read-Host -AsSecureString` (never prompts in `-DryRun`), verifies match & min 8 chars, rejects NUL/CR/LF, copies via BSTR directly into mutable `char[]` -> UTF-8 `byte[]` with `Marshal::ZeroFreeBSTR` and `[Array]::Clear` in `finally`, pipes plaintext ONLY via `ProcessStartInfo` stdin (never argv/env/disk) into `C:\Program Files\Git\usr\bin\openssl.exe passwd -6 -stdin`, validates `^\$6\$[A-Za-z0-9./$+=_-]{20,256}$`, creates empty `dev-auth.raw` inside `$runDir`, restricts ACL via `icacls.exe /inheritance:r /grant:r "*<SID>:(R,W,D)"` BEFORE writing the 1 MiB zero-padded `CYBERDECK_DEV_AUTH_V1\ncyber:<hash>\n` payload, attaches via `-drive file=<comma-escaped>,format=raw,if=none,id=cddevauth0,readonly=on -device virtio-blk-pci,drive=cddevauth0,serial=cddevauth`, appends `cyberdeck.dev_login=1`, and unconditionally zeroes the first 4096 bytes and deletes `dev-auth.raw` in `finally` (even when `-KeepOverlay` is set).
  - Replaced `-VerboseBoot` / `-RecoveryConsole` with `-VerboseConsole` and `-ConsoleRecovery` (appends `cyberdeck.console=1`).
  - Interactive `-Mode gui` launches with `console=ttyS0 console=tty0 loglevel=3 quiet systemd.show_status=auto`. This filters both the screen and serial output. Inspect the kernel ring buffer with `dmesg` or the current boot with `journalctl -k -b` as an authorized user before shutdown. For detailed serial capture use `-VerboseConsole`. Smoke boots and serial recovery mode omit the quiet options.
  - Added `-GraphicsDevice <auto|virtio-vga|std>` (`auto` -> `virtio-vga` in `gui` mode, `none` when `-Display none`; `virtio-vga` emits `-device virtio-vga,edid=on,xres=1280,yres=800`, `std` emits `-vga std`).
- `scripts/ci/qemu_smoke.py` (stdlib-only, LF, exact `build_id` equality + Linux `printk`-timestamp boundary fix preserved):
  - Added `--marker-prefix` with strict allowlist (`CYBERDECK_BOOT_OK` -> `CYBERDECK_BOOT_FAIL`, `CYBERDECK_PHASE04_OK` -> `CYBERDECK_PHASE04_FAIL`, `CYBERDECK_PHASE05_OK` -> `CYBERDECK_PHASE05_FAIL`).
  - Added `--graphics-device <none|std|virtio-vga>` (default `none`; `virtio-vga` emits `-device virtio-vga,edid=on,xres=1280,yres=800`).
  - Added optional `--capture-screendump <path>` using local-only QMP (private `0700` Unix socket on Linux, `127.0.0.1:0` loopback TCP with Python listener/`server=off` on Windows because Python 3.13 Windows lacks `AF_UNIX`; zero default exposed port). Records `screendump_path` and `screendump_error` honestly without crashing.
  - Updated `verify_artifact_bundle` to allow optional manifest `profile` values `"console"` and `"desktop"` only (rejecting any other value).
- `tests/vm/test_qemu_smoke.py`: added unit/mock/loopback-QMP/PS 5.1 AST/`-DryRun` tests covering `--marker-prefix`, `virtio-vga` 1280x800, `desktop`/`console` profile validation, `--capture-screendump` success/error/dry-run/wire protocol, and `Start-Virtual.ps1` Wave 3 flags (38 tests total).

### Real-Host Bugs Caught & Fixed During Wave 3 Probes
1. `icacls /inheritance:r /grant:r "*<SID>:(R,W)"` lacks NTFS `DELETE` permission, causing `Remove-Item` in `finally` to fail with `PermissionDenied`; changed to `*<SID>:(R,W,D)` (verified `deleted=True`) and added a stderr warning if the file still exists after removal.
2. QEMU 11.2.0 rejects `serial=cddevauth` on `-drive` (`Block format 'raw' does not support the option 'serial'`); switched to `-drive file=<comma-escaped>,format=raw,if=none,id=cddevauth0,readonly=on -device virtio-blk-pci,drive=cddevauth0,serial=cddevauth` (verified accepted alongside `-device virtio-vga,edid=on,xres=1280,yres=800` and `-qmp tcp:127.0.0.1:<port>,server=off` on fast-fail missing-kernel probe; no guest boot).
3. Python 3.13.7 on Windows reports `hasattr(socket, 'AF_UNIX') == False`, confirming loopback `127.0.0.1:0` (`server=off`) is required for Windows QMP while POSIX uses `0700` `AF_UNIX`.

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
