# Running the CyberDeck OS `virtual-x86_64` VM

This guide covers Windows-native QEMU direct-kernel boot and automated serial smoke testing for verified `virtual-x86_64` artifact bundles.

> **Important: Not a standalone ISO.**
> The `virtual-x86_64` bundle (`kernel`, `initramfs`, `rootfs.ext4`, plus metadata files) uses **QEMU direct Linux boot** (`boot_method: "qemu-direct-linux"`, `standalone_iso: false`). It is **not** a standalone bootable ISO or partitioned BIOS/UEFI disk image, and it must **never** be flashed or booted on the Lenovo TB-X304L tablet.

## Verified Desktop & Console Recovery Bundles (`virtual-build-008`, `677c2c1a248a`)

Run from `D:\tab\CyberDeckOS` on Windows 11 Home with QEMU 11.2.0, Git for Windows OpenSSL, and Python 3 installed.

Launch the **1280x800 Wayland/Slint Desktop** in an interactive SDL window with a user-supplied development password for `cyber`:

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\scripts\windows\Start-Virtual.ps1 -ArtifactDir .\artifacts\virtual-x86_64\virtual-x86_64-20261221T112143Z-677c2c1a248a -Mode gui -Display sdl -GraphicsDevice virtio-vga -ConfigureDevLogin -SerialMode file -SerialLog .\work\desktop-sdl\serial.log
```

To boot the desktop bundle directly into **console recovery mode** (`cyberdeck.console=1`, skipping auto-launch of Cage/Slint on `tty1`), add `-ConsoleRecovery`. To launch the dedicated **minimal console recovery edition** (`virtual-x86_64-20261221T111046Z-677c2c1a248a`), pass that artifact directory with `-Mode console` or `-Mode gui -Display sdl`.

Enter a unique development password twice in PowerShell, then sign in as `cyber` in QEMU. The VM receives the password hash on a temporary read-only disk. The default disposable overlay discards account changes after shutdown. Omit `-ConfigureDevLogin` for the guest tty1 password setup. Keep retained overlays private because they contain the password hash.

Add `-VerboseConsole` for verbose kernel/systemd console diagnostics or inspect `journalctl -k -b` from a privileged recovery session. Tty2 (`Ctrl+Alt+F2`) and serial remain consoles.

---

## 1. Safety Rules Before Launching Any VM

- Always pass a verified bundle directory (`artifacts\virtual-x86_64\<build-id>`). Both `scripts/windows/Start-Virtual.ps1` and `scripts/ci/qemu_smoke.py` validate `manifest.json`, file sizes, and SHA-256 digests before launching QEMU.
- Never point QEMU `-drive` at a physical disk or removable drive.
- Never mutate release payloads in place. Both scripts create a disposable raw copy or QCOW2 overlay (`-DiskMode auto|copy|overlay`) inside a temporary run directory (default on `D:` under `work\vm-runs\`) and re-hash the original bundle files afterward.
- Keep the default `-nic none` (external networking disabled) for smoke tests and initial inspection. Enable QEMU user-mode networking only manually with explicit user approval.
- Do not install Hyper-V, WSL, or Docker Desktop to obtain QEMU acceleration. TCG software emulation (`-accel tcg`) is the default.

---

## 2. Windows-Native Interactive Launch (`Start-Virtual.ps1`)

### Prerequisites
- Windows 11 Home (Windows PowerShell 5.1).
- Python 3.11+ (`py -3`) for pre-flight verification via `scripts/ci/qemu_smoke.py --verify-only`.
- Manually installed QEMU for Windows (`qemu-system-x86_64.exe`, optionally `qemu-img.exe` for QCOW2 overlays). `Start-Virtual.ps1` searches `PATH`, `C:\Program Files\qemu`, `C:\Program Files (x86)\qemu`, and `D:\qemu`, or accepts `-QemuPath`. It will **not** auto-install QEMU, Hyper-V, WSL, or Docker Desktop.

### Commands

Preview and verify a bundle without launching QEMU (`-DryRun`):

```powershell
powershell -NoProfile -File .\scripts\windows\Start-Virtual.ps1 `
  -ArtifactDir .\artifacts\virtual-x86_64\<build-id> `
  -Mode console `
  -DryRun
```

Launch in console mode (default `-nic none`, `-accel tcg`, 2048 MiB RAM, 2 vCPUs, disposable copy/overlay):

```powershell
powershell -NoProfile -File .\scripts\windows\Start-Virtual.ps1 `
  -ArtifactDir .\artifacts\virtual-x86_64\<build-id> `
  -Mode console
```

Launch in graphical window mode (`-vga std`) once a desktop/GUI bundle exists:

```powershell
powershell -NoProfile -File .\scripts\windows\Start-Virtual.ps1 `
  -ArtifactDir .\artifacts\virtual-x86_64\<build-id> `
  -Mode gui
```

### Supported Options and Exit Codes
- `-ArtifactDir <path>`: Required path to `artifacts\virtual-x86_64\<build-id>`.
- `-Mode console|gui`: Serial console (`-display none -serial stdio`) or virtual display (`-vga std -serial stdio`).
- `-MemoryMB <256..16384>`: Guest RAM in MiB (default: `2048`).
- `-Smp <1..16>`: Guest vCPU count (default: `2`).
- `-Accel tcg|whpx|kvm`: QEMU accelerator (default: `tcg`).
- `-DiskMode auto|copy|overlay`: `auto` selects QCOW2 overlay if `qemu-img.exe` is found, otherwise a raw copy of `rootfs.ext4`.
- `-WorkDir <path>`: Parent directory for disposable run files (defaults to `work\vm-runs` inside the repo, keeping large files on `D:`).
- `-QemuPath <path>`: Explicit path to `qemu-system-x86_64.exe`.
- `-KeepOverlay`: Retain the disposable run directory after exit for debugging.
- `-EnableSmokeArg` / `-SmokeArg <flag>`: Off by default for interactive runs so test-only systemd units (`cyberdeck-smoke-test.service`) stay disabled during normal boots.
- Exit codes: `0` success, `2` missing/invalid `-ArtifactDir` or failed bundle verification, `3` `qemu-system-x86_64.exe` not found, `4` original bundle hashes changed after QEMU exited (integrity failure).

---

## 3. Automated Serial Smoke Harness (`qemu_smoke.py`)

`scripts/ci/qemu_smoke.py` (Python 3.11+ stdlib only) validates the bundle, creates a disposable copy or overlay, launches QEMU with fixed arguments (`shell=False`, `-nic none`, `-no-reboot`, `cyberdeck.smoke=1`), captures a bounded serial log, checks for `CYBERDECK_BOOT_OK:<build-id>` vs panic/mount-fail/emergency-shell/timeout/early-exit, terminates QEMU cleanly, and re-hashes the original bundle.

Validate a bundle offline without QEMU:

```powershell
py -3 scripts\ci\qemu_smoke.py `
  --artifact-dir .\artifacts\virtual-x86_64\<build-id> `
  --verify-only --json
```

Preview planned QEMU arguments without launching:

```powershell
py -3 scripts\ci\qemu_smoke.py `
  --artifact-dir .\artifacts\virtual-x86_64\<build-id> `
  --dry-run --json
```

Run two consecutive fresh automated smoke boots once a real bundle and QEMU binary exist:

```powershell
py -3 scripts\ci\qemu_smoke.py `
  --artifact-dir .\artifacts\virtual-x86_64\<build-id> `
  --serial-log .\work\phase03-run1\vm-serial.log `
  --json-out .\work\phase03-run1\result.json `
  --json

py -3 scripts\ci\qemu_smoke.py `
  --artifact-dir .\artifacts\virtual-x86_64\<build-id> `
  --serial-log .\work\phase03-run2\vm-serial.log `
  --json-out .\work\phase03-run2\result.json `
  --json
```

Useful flags: `--timeout` (default `180.0` seconds), `--memory-mb` (`2048`), `--smp` (`2`), `--accel` (`tcg|kvm|whpx`), `--disk-mode` (`auto|copy|overlay`), `--max-log-bytes` (2 MiB default), `--qemu-bin`, `--qemu-img-bin`, `--temp-parent`.

Exit codes: `0` (`PASS`), `1` (`KERNEL_PANIC`, `ROOT_MOUNT_FAIL`, `EMERGENCY_SHELL`, `EARLY_EXIT`, `TIMEOUT`), `2` (`BAD_ARTIFACT`), `3` (`QEMU_NOT_FOUND`).

Note: `vm-serial.log` is written strictly from real QEMU execution; never fabricate it.

---

## 4. Reference Direct-Boot QEMU Command (Equivalent Arguments)

When running manually with a **disposable copy** (`test-rootfs.ext4`) of a verified bundle (never the original payload and never a physical disk):

```text
qemu-system-x86_64 -machine q35 -accel tcg -m 2048 -smp 2 \
  -kernel kernel -initrd initramfs \
  -drive file=test-rootfs.ext4,format=raw,if=virtio \
  -append "root=/dev/vda rw rootwait console=ttyS0" \
  -display none -serial stdio -monitor none -nic none -no-reboot
```

For graphical mode once supported, replace `-display none` with `-vga std` and append `console=tty0 console=ttyS0`.

---

## 5. Future Linux or Optional WSL Note

WSL is **not required** and is not installed, launched, or configured by CyberDeck OS scripts. On a native Linux host (such as an authorized CI runner or remote Linux builder), or if you optionally choose to run inside WSL in the future, the **exact same** `virtual-x86_64` bundle format and `scripts/ci/qemu_smoke.py` harness apply:

```bash
python3 scripts/ci/qemu_smoke.py \
  --artifact-dir artifacts/virtual-x86_64/<build-id> \
  --accel tcg \
  --serial-log work/phase03-run1/vm-serial.log \
  --json-out work/phase03-run1/result.json \
  --json
```

Use `--accel kvm` only on a Linux host with verified KVM support. Do not expect nested virtualization on CI runners. Keep release bundle digests unchanged after testing.

---

## 6. Standalone ISO / Bootable Disk Status

No hybrid ISO or partitioned BIOS/UEFI disk image exists in `v0.1.0-unreleased`. A standalone ISO may be added only after integrating a real bootloader and passing an independent firmware boot test.
