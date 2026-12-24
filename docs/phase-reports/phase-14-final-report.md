# Phase 14 Consolidated Final Release (`p14-final-b01`)

- **Target:** Lenovo TB-X304L (MSM8917-PMI8937, ARM64, Adreno 308, 2 GiB RAM, 1280×800 display, Goodix GT911 touch)
- **Rollback baseline preserved:** `p14b-b07` (`fc41cf3`, run `51441277991`, artifact `17710061171` — physically booted desktop baseline) and `p14c-b02` (`3762131`, run `51593993994`, artifact `17772656585`).
- **Safety:** `allow_flash=false`, zero eMMC writes/mounts, zero permanent installation.

## Consolidated Changes in `p14-final-b01`
1. **Consolidated Kernel (`cyberdeck-p14-final.fragment.conf`):** Adds `ZRAM`, `CRYPTO_LZ4`, `ZRAM_DEF_COMP_LZ4`, `SWAP`, `USB_CONFIGFS_NCM`, `USB_F_NCM`, `USB_CONFIGFS_RNDIS`, `USB_F_RNDIS`, `INPUT_UINPUT`, `CPU_FREQ` governors, `PM_SLEEP`, and `FW_LOADER` on top of the verified `p13e-b03-r3` kernel config.
2. **All 4 ARM64 Rust Binaries Rebuilt Together:** `cyberdeckd`, `cyberdeckctl`, `cyberdeck-shell` (with built-in Terminal, Diagnostics, File Manager CRUD, tablet nav bar, VirtualKeyboard, honest labels), and `cyberdeck-firstboot`.
3. **All 3 Static ARM64 C Helpers (`-D_FORTIFY_SOURCE=3 -Werror`):** `cyberdeck-usb-rx`, `cyberdeck-provision`, `cyberdeck-devd` (live HMAC-SHA256 + malformed-CRC + allowlist integration test in CI).
4. **Power & ZRAM (Phase 14G):** `cyberdeck-zram-setup.sh` + `cyberdeck-zram.service` (512 MiB LZ4 swap when `zram0` exists, graceful no-op otherwise) and `cyberdeck-power-helper.sh` (brightness clamped >= 5%, battery/thermal/cpufreq status, power profiles).
5. **Unified Windows Launcher (`Phase14Final.py`):** Auto-discovers downloaded artifacts, verifies SHA-256, confirms temporary `fastboot boot` with explicit `YES`, sends staged `1K->1M->16M->ROOTFS` via `CDFT` v1, proxies authenticated `CDDV` v1 dev commands, prints clear recovery.

## Feature Verification Matrix
- **Physically verified (on `p14b-b07` / `p14b-b04`):** native ARM64 boot, USB `CDFT` transfer, RAM Debian 13, first-boot UI, graphical desktop, basic touch response.
- **CI-verified (not yet physical):** `p14-final-b01` consolidated kernel, ZRAM/NCM/RNDIS/UINPUT, built-in Terminal & Diagnostics, tablet nav bar, File Manager CRUD, `cyberdeck-devd` HMAC channel, `cyberdeck-power-helper.sh`.
- **Blocked / Missing firmware / Deferred:** Wi-Fi (`WCN36XX=m`, missing `WCNSS_qcom_wlan_nv.bin`), Bluetooth (`BT_QCA=m`, WCNSS firmware), Audio (`SND_SOC_*=m`, ADSP firmware), Adreno 308 GPU acceleration (`a300_*.fw` + render node check), camera & LTE/SIM modem (unverified), suspend/resume (requires physical validation), Phase 15 visual redesign.

## Physical Acceptance Checklist
- [ ] `Phase14Final.py doctor` & `prepare` verify boot image + `rootfs-tablet-arm64.tar.xz`.
- [ ] Temporary `fastboot boot cyberdeck-p14-final-tbx304l.img` + `Phase14Final.py transfer`.
- [ ] Touch first-boot wizard sets `cyber` password; `root` stays locked.
- [ ] Built-in Terminal runs `whoami`, `uname -a`, `free -m`, `pwd`, `ls` via VirtualKeyboard.
- [ ] Home/Back/Terminal/Files/Settings/Diagnostics/KB/Exit nav bar works without traps.
- [ ] File Manager mkdir/rename/copy/move/delete works inside managed dirs.
- [ ] `Phase14Final.py dev status` & `diagnose` succeed over `CYBERDECK-DEV`.
- [ ] ZRAM (`cat /proc/swaps`), brightness (`cyberdeck-power-helper status`), and thermal readings verified.
- [ ] Internal eMMC (`/dev/mmcblk0*`) remains unmounted and untouched.
- [ ] Recovery: hold Power 10–15s to clear volatile RAM.
