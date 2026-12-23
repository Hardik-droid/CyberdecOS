# Phase 13C — TB-X304L Boot Chain Compatibility & Root-Cause Report

> **Important:** Do **not** assume the previous black screen proves a display-only failure. Multiple independent defects existed simultaneously in `b04` (panel placeholder, missing WLED backlight driver, wrong mainline `earlycon` driver name, no persistent `ramoops` node, and unverified stock `aboot` header handling).

---

## 1. Physical Evidence Collected (Read-Only Rooted ADB + `console-ramoops.txt`)

- **Device / SoC:** Lenovo `TB-X304L`, `MSM8917-PMI8937 QRD SKU5`, MSM ID `303` (`0x12f`), Board ID `0x1000B`
- **Memory:** `2 GiB` (`0x80000000` + `0x40000000`, `0xC0000000` + `0x40000000`)
- **Display:** `qcom,mdss_dsi_nt35521s_boe_wxga_video` (`800×1280`, 24 bpp, `bl_ctrl_wled`, max `0x0fff`, reset `<1 20 0 2 1 20>`)
- **Touchscreen:** Goodix GT9xx (IC `9111_4011`, I2C `0x5d`, sensor ID `0`, `800×1280`, `gpio64` reset / `gpio65` IRQ)
- **Live Android `cmdline` (serial redacted):**
  `sched_enable_hmp=1 console=null androidboot.hardware=qcom msm_rtb.filter=0x237 ehci-hcd.park=3 lpm_levels.sleep_disabled=1 androidboot.bootdevice=7824900.sdhci loop.max_part=7 buildvariant=userdebug androidboot.emmc=true androidboot.verifiedbootstate=orange androidboot.veritymode=enforcing androidboot.keymaster=1 androidboot.serialno=REDACTED androidboot.boot_reason= androidboot.baseband=msm mdss_mdp.panel=1:dsi:0:qcom,mdss_dsi_nt35521s_boe_wxga_video:1:none:cfg:single_dsi`
- **Live Android `/chosen`:** `linux,initrd-start = 0x83600000`, `linux,initrd-end = 0x836c3e04`
- **Live Android `psci`:** `compatible = "arm,psci-1.0"`, `method = "smc"` (detected `PSCIv1.0`, standard v0.2 function IDs)
- **Live Android `serial@78b0000`:** `compatible = "qcom,msm-lsuart-v14"`, `status = "ok"`, `pmx-uartconsole` uses `gpio4`/`gpio5` (`blsp_uart2`). (`uart@78af000` is `disabled`.)
- **Live Android `ramoops` DT vs. Runtime Module Parameters:**
  - `/reserved-memory/ramoops_region@0`: `reg = <0x0 0x8ee00000 0x0 0x80000>`, `compatible = "removed-dma-pool"`, `no-map`
  - `/soc/ramoops` (downstream 3.18): `record-size = 0x5000`, `ftrace-size = 0x15000` (non-power-of-two!), `console-size = 0x40000`, `pmsg-size = 0x20000`, `dump-oops = 1`
  - `/sys/module/ramoops/parameters/*` (kernel-effective powers of two): `mem_address=0x8ee00000`, `mem_size=0x80000`, `record_size=0x4000` (`16384`), `console_size=0x40000` (`262144`), `pmsg_size=0x20000` (`131072`), `ftrace_size=0x10000` (`65536`), `ecc=0`, `dump_oops=1`, `mem_type=0` (sum = `0x74000` / `475,136` B `<= 0x80000` / `524,288` B)

---

## 2. Eight-Point Boot Chain Comparison (Android 3.18 vs. Mainline `p13c-b01`)

| Area | Working Android 3.18 | Mainline `b04` (Previous) | Mainline `p13c-b01` (Phase 13C) | Risk / Finding |
| --- | --- | --- | --- | --- |
| **1. ARM64 image placement** | `initrd @ 0x83600000`; `aboot`/LK | `kernel=0x80000000`, `tags=0x83400000`, `ramdisk=0x83600000` | Unchanged (2 MiB aligned for `text_offset=0`, zero overlap) | Stock `aboot` may shift kernel to `0x80080000` without masking down to 2 MiB; `lk2nd-msm8952` (`51344397038`) guarantees `0x80000000`. |
| **2. Kernel compression** | Gzipped Image + appended DTB | `Image.gz-dtb` (`CONFIG_RD_GZIP=y`) | `Image.gz-dtb` (`CONFIG_RD_GZIP=y`) | Verified ARM64 header magic & `image_size` via `android_bootimg.py`. |
| **3. Device tree handoff** | Vendor `msm8917-qrd-sku5` DTB | Upstream `msm8917-lenovo-tbx304x.dts` (panel placeholder!) | Child DTS [msm8917-lenovo-tbx304l-cyberdeck.dts](file:///d:/tab/CyberDeckOS/device/lenovo-tbx304l/dts/msm8917-lenovo-tbx304l-cyberdeck.dts) (upstream preserved untouched) | Sets exact `lenovo,tbx304x-nt35521s-boe`, adds `ramoops@8ee00000`, enables `blsp1_uart2` (`serial@78b0000`). |
| **4. Qualcomm firmware init** | `modem`, `adsp`, `wcnss`, `venus`, `qseecom` | Upstream `msm8917.dtsi` + `msm8917-lenovo-tbx304x.dts` | Same (no unverified firmware writes; `clk_ignore_unused pd_ignore_unused`) | Android `venus_region` (`0x8F800000..0x90000000`) overlaps `lk2nd_mem` (`0x8F600000..0x8F900000`); harmless for RAM-only diag where Venus is unused, must be reconciled before video decode. |
| **5. PSCI support** | `arm,psci-1.0`, `method = "smc"` | `arm,psci-1.0`, `method = "smc"` | Exact match | Verified compatible. |
| **6. Reserved-memory conflicts** | `other_ext` `0x85B00000..0x86800000`, `modem` `0x86800000..0x8B800000`, `adsp_fw` `0x8B800000..0x8C900000`, `wcnss_fw` `0x8C900000..0x8D000000`, `ramoops` `0x8EE00000..0x8EE80000`, `venus` `0x8F800000..0x90000000`, `splash` `0x90000000..0x91400000` | Checked 7 upstream regions only | Checks **9 regions** (adds `android_ramoops_region` & `android_splash_region`) + DTB sibling non-overlap check | Zero conflicts with kernel/tags/ramdisk. `ramoops@8ee00000` has generous clearance between `0x8E800000` and `0x8F600000`. |
| **7. Display handoff** | `qcom,mdss_dsi_nt35521s_boe_wxga_video`, `bl_ctrl_wled`, continuous splash | **Broken:** `lenovo,tbx304x-panel` placeholder + **missing `CONFIG_BACKLIGHT_QCOM_WLED`** | **Fixed:** exact `lenovo,tbx304x-nt35521s-boe`, `CONFIG_BACKLIGHT_QCOM_WLED=y`, `CONFIG_DRM_MSM_MDP5=y`, `CONFIG_DRM_MSM_DSI=y`, `CONFIG_DRM_MSM_DSI_28NM_PHY=y`, `CONFIG_DRM_FBDEV_EMULATION=y`, `CONFIG_FRAMEBUFFER_CONSOLE=y` | `panel-lenovo-tbx304x-nt35521s-boe.c` calls `drm_panel_of_backlight()`; without `CONFIG_BACKLIGHT_QCOM_WLED=y`, probe defers/fails. |
| **8. USB controller init** | `78db000.usb` (`msm_otg`) | `usb@78db000` (`qcom,ci-hdrc`), write-only CDC-ACM + delayed UDC retry | Preserved unchanged; write-only CDC-ACM, zero shell/getty | Headless boot still completes into `/run/cyberdeck-diag.log` + USB CDC-ACM even if panel fails. |

---

## 3. Early Console Correction

- Previous `b04` cmdline used `earlycon=msm_hsl_uart,0x78B0000` — **`msm_hsl_uart` does NOT exist in mainline `drivers/tty/serial/msm_serial.c`**.
- Mainline declares `OF_EARLYCON_DECLARE(msm_serial_dm, "qcom,msm-uartdm", ...)` at line 1758 of `drivers/tty/serial/msm_serial.c`.
- `p13c-b01` uses:
  `console=ttyMSM1,115200n8 console=tty0 earlycon=msm_serial_dm,0x78b0000 loglevel=7 clk_ignore_unused pd_ignore_unused cyberdeck.diag_timeout=120`
  (Putting `console=tty0` last preserves `/dev/console` on the tablet screen while mirroring kernel printk to `ttyMSM1` and `pstore-ramoops`.)

---

## 4. Safety Policy

- `allow_flash = false`
- No automatic physical boot, flashing, formatting, or partition writes.
- Do not modify or rebuild Debian, QEMU, the desktop, `b03` generic ARM64 VM, `b04`, or `lk2nd`.
