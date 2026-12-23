# Phase 14B-b07 + Phase 14C — MicroSD-Free RAM-Boot with Touch-First First-Boot UI (`p14b-b07`)

- **Physical rollback preserved:** **`p14b-b04`** (`c32c329`, run `51426653979`).
- **Fixes over `p14b-b06`:** Installed `libfontconfig1-dev`, `libwayland-dev`, and `libxkbcommon-dev` on the Ubuntu CI host before `cargo test` (`pkg-config --modversion fontconfig`), removed non-existent `seat` group from `SupplementaryGroups` (integrating `systemd-logind.service` directly), replaced unprivileged `ExecStartPost` `systemctl` handoff with strict systemd ordering (`Before=cyberdeck-desktop-autostart.service` + `ConditionPathExists=/var/lib/cyberdeck/password-initialized`), and enforced exclusive `/dev/tty1` (`Conflicts=getty@tty1.service`) + `RuntimeDirectoryMode=0700` for `cyberdeck-setup`.

- **Target:** Lenovo TB-X304L (Qualcomm MSM8917-PMI8937, ARM64, 2 GiB DDR, 1280×800 display)
- **Host constraint:** Windows 11 Home (PowerShell 5.1; no WSL, no Docker Desktop, no microSD card, no physical keyboard, no OTG adapter)
- **Reused verified kernel/DTB:** Phase 13E `p13e-b03-r3` (run `51411496290`, `Image.gz-dtb`) — no kernel rebuild required
- **Reused verified Debian rootfs:** Phase 14A `p14a-b01` (run `51412505612`, `rootfs-tablet-arm64.tar.xz`, `136.59 MiB`, SHA-256 `410266f9c9320b6cedab1b189d8f99ff3cdf259789dae16f8b7db3d5b97320bb`) — no full Debian rebuild required
- **Physical `p14b-b04` results (PARTIAL PASS):**
  - Native ARM64 kernel boot: **PASS**
  - Bidirectional USB CDC-ACM (`1K`, `1M`, `16M`): **PASS**
  - Full `143,225,252`-byte Debian rootfs transfer + SHA-256 + RAM extraction: **PASS**
  - `switch_root` into Debian + `systemd` startup + first-boot password prompt displayed: **PASS**
  - Blocker resolved in `p14b-b05`: blocking `tty` password prompt replaced with restricted unprivileged touch-first graphical setup (`cyberdeck-firstboot` + `VirtualKeyboard` + `cyberdeck-provision` helper).
  - Touchscreen physical validation, graphical first-boot, and desktop launch remain **`NOT_STARTED`** until tested on TB-X304L.
- **Safety:** `allow_flash=false`, zero internal eMMC writes/mounts, zero permanent installation, `p13d-b01` preserved as designated rolling rollback.

---

## 1. USB Transport Evaluation (Task 1)

Verified against `p13e-b02/reports/kernel.config` (carried into `p13e-b03-r3`):

| Option | Kernel Config | Windows 11 Home Inbox Driver | Physical Enumeration Proof | Decision |
|---|---|---|---|---|
| **A. Framed Raw-Binary USB CDC-ACM (`CDFT` v1)** | `CONFIG_USB_CONFIGFS_ACM=y`, `CONFIG_USB_F_ACM=y`, `CONFIG_USB_U_SERIAL=y` | **`usbser.sys` (built-in)** | Yes (`VID_1D6B:PID_0104`, `COM11` enumerated on TB-X304L) | **SELECTED for `p14b-b01`** (zero kernel rebuild, zero drivers, zero firewall/IP setup) |
| **B. USB CDC-ECM** | `CONFIG_USB_CONFIGFS_ECM=y`, `CONFIG_USB_F_ECM=y` | **None** (Linux/macOS only) | No | **Rejected** |
| **C. USB NCM / RNDIS** | `CONFIG_USB_CONFIGFS_NCM=n`, `CONFIG_USB_CONFIGFS_RNDIS=n` | Inbox `UsbNcm.sys` (needs `os_desc` `WINNCM`) / legacy RNDIS | No | **Deferred fallback** (~15–35 MiB/s if CDC-ACM throughput proves too slow in physical test; requires kernel rebuild) |
| **D. Mass Storage / FunctionFS** | `CONFIG_USB_CONFIGFS_MASS_STORAGE=n`, `CONFIG_USB_CONFIGFS_F_FS=n` | N/A | No | **Rejected** (not compiled in kernel) |

> **Important note on Phase 13E serial result:** Enumeration of `COM11` alone did NOT prove data transfer (`p13e-b02` received 0 bytes from shell-based writes). That is why `p14b-b01` replaces shell writes with a single persistent raw `termios` C binary (`cyberdeck-usb-rx`) and gates the actual rootfs behind staged `1K -> 1M -> 16M` verified transfers.

---

## 2. CDFT v1 Framed Binary Protocol

Implemented identically in:
- Device receiver: `scripts/linux/cyberdeck_usb_rx.c` (static ARM64 C99, zero shell execution)
- Windows sender: `scripts/windows/Send-TabletRootfs.ps1` (PowerShell 5.1, `SerialPort.BaseStream`)

Header (`16` bytes, little-endian):
- `[0..3]` Magic `CDFT` (`0x54464443`)
- `[4]` Version `0x01`
- `[5]` Opcode (`HELLO=0x01`, `DATA=0x02`, `FINISH=0x03`, `ABORT=0x04`, `READY=0x81`, `ACK=0x82`, `VERIFY=0x83`)
- `[6..7]` `payload_len` (`0..4096`, bounded below `u_serial.c` 8192-byte `kfifo`)
- `[8..11]` `seq` (monotonic `u32`; `seq == expected_seq - 1` re-ACKs idempotently)
- `[12..15]` IEEE 802.3 CRC-32 over header bytes `[0..11]` + payload

End-to-end integrity:
1. Per-chunk CRC-32 check; `ST_BAD_CRC` triggers immediate retransmission.
2. Exact byte-count check against `HELLO.total_bytes` on `FINISH`.
3. Cryptographic SHA-256 verification via direct `fork`+`execv` of fixed `sha256sum` binary (no shell).
4. Any mismatch/abort/timeout immediately unlinks the partial output file.

---

## 3. Worst-Case RAM Budget (Task 5, 2 GiB DDR)

| Component | Estimate (MiB) | Notes |
|---|---:|---|
| Physical DDR total | 2,048 | Lenovo TB-X304L spec |
| Reserved memory + kernel (`no-map`, `image_size`, TZ/slab) | ~126–190 | Upper bound estimated until live `/proc/meminfo` |
| **Available DDR upper bound** | **~1,858–1,922** | Checked live at boot via `/proc/meminfo` |
| `rootfs-tablet-arm64.tar.xz` (RAM buffer) | 136.59 (budget 144) | Freed via `rm -f` immediately after extraction |
| XZ decompression dictionary | 64 | Worst-case decoder allowance |
| Extracted Debian 13 rootfs (`tmpfs`) | 638.29 (budget 672) | 222 packages (`p14a-b01`) |
| `systemd` + D-Bus + Cage + Slint (`pixman`/`winit-software`) | 256 | Conservative runtime allowance |
| Safety margin | 192 | Hard refusal gate if `MemAvailable < 1,328 MiB` |
| **Peak during extraction** | **~1,136** | **Reclaimed to ~928 MiB steady-state** |

---

## 4. Initramfs Boot Stages (`tablet-ramboot-init.sh`)

- `RB_STAGE_01_INIT_ENTERED` — PID 1 entered
- `RB_STAGE_02_PROC_OK` — `/proc` mounted
- `RB_STAGE_03_DEV_SYS_RUN_OK` — `devtmpfs` mounted & `[ -c /dev/null ]` verified before any redirection; `/sys`, `/run` mounted
- `RB_STAGE_04_MEM_OK` — Live `/proc/meminfo` budget gate passed
- `RB_STAGE_05_USB_READY` — ConfigFS `cyberdeck_ramboot` bound to UDC, `/dev/ttyGS0` ready
- `RB_STAGE_06_WAIT` / `RB_STAGE_06_STAGE_PASS` / `RB_STAGE_06_ROOTFS_VERIFIED` — Sequential `1K -> 1M -> 16M -> ROOTFS` CDFT v1 transfers + SHA-256 verified
- `RB_STAGE_07_EXTRACT_START` — `tmpfs` `/newroot` mounted, `unxz -c | tar -xpf -`, `.tar.xz` deleted
- `RB_STAGE_08_VALIDATE_OK` — `/sbin/init`, `ld-linux-aarch64.so.1`, `cyberdeckd`, `cyberdeckctl`, `cyberdeck-shell`, `cyberdeck-session`, `firstboot-password.sh` verified
- `RB_STAGE_09_CONFIGURED` — RAM-only `/etc/fstab`, eMMC automount-block udev rule, `cyberdeck-daemon.service`, `cyberdeck-firstboot-password.service`, non-root `.profile` launch hook
- `RB_STAGE_10_SWITCH_ROOT` — `/proc`, `/sys`, `/dev`, `/run` moved into `/newroot`, `exec switch_root /newroot /sbin/init`

---

## 5. Windows Host Instructions (After Manual Temporary Boot)

1. Download and verify `cyberdeck-ramboot-tbx304l-p14b.img` (`SHA256SUMS`).
2. Download and verify `rootfs-tablet-arm64.tar.xz` from Phase 14A run `51412505612` (`410266f9c9320b6cedab1b189d8f99ff3cdf259789dae16f8b7db3d5b97320bb`).
3. Temporarily RAM-boot (NO flashing — operator executes manually when ready):
   ```powershell
   fastboot boot cyberdeck-ramboot-tbx304l-p14b.img
   ```
4. Discover the COM port:
   ```powershell
   .\scripts\windows\Send-TabletRootfs.ps1 -ListPorts
   ```
5. Run staged validation + Debian rootfs transfer:
   ```powershell
   .\scripts\windows\Send-TabletRootfs.ps1 -Port COMx -Stage AllStaged -Path .\rootfs-tablet-arm64.tar.xz
   ```
6. Complete interactive first-boot password setup for `cyber` on `tty1` (no default password exists; `root` stays locked).

---

## 6. Physical Acceptance Criteria & Recovery

Physical test is **NOT_STARTED** (CI cannot mark physical hardware `PASS`):
- [ ] `RB_STAGE_01` through `RB_STAGE_05` visible on physical display, live `MemAvailable >= 1,328 MiB`.
- [ ] `1K`, `1M`, `16M` staged payloads pass CRC-32, exact byte count, and SHA-256.
- [ ] `rootfs-tablet-arm64.tar.xz` (`136.59 MiB`) passes SHA-256 `410266f9...` and extracts cleanly.
- [ ] `switch_root` reaches Debian `systemd` without mounting `/dev/mmcblk0*`.
- [ ] Interactive password setup unlocks `cyber`; `root` remains locked.
- [ ] `cyberdeckd` active and `cyberdeckctl ping` succeeds.
- [ ] Cage + Slint (`WLR_RENDERER=pixman`, `SLINT_BACKEND=winit-software`) renders on the 1280×800 display.

**Recovery:** Because all filesystems and transfers live purely in volatile RAM (`allow_flash=false`, zero eMMC writes), simply **hold Power for ~10–15 seconds** (or Power+VolDown for fastboot) to clear RAM completely and return to stock Android / lk2nd. Designated rollback image remains `p13d-b01`.
