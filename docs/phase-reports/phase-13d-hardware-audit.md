# Phase 13D — Hardware Dependency & Clock Chain Audit (`p13d-b01`)

- **Target:** Lenovo `TB-X304L` (`MSM8917-PMI8937 QRD SKU5`, MSM ID `303`, Board ID `0x1000B`)
- **Pinned Kernel:** `msm89x7-mainline/linux` @ `ff52314fba7f37c54a1d859572ead3784be6e241` (`Linux 7.1.3`)
- **Physical Evidence:** `diagnostics/phase13-attempt03/pstore/console-ramoops` (`303` lines) and `dmesg-ramoops-0.enc.z` (`7,234` B raw DEFLATE after pstore header)

---

## 1. Confirmed Physical Execution (`p13c-b02` Attempt 03)

- `native_kernel_execution = PASS` — `Linux 7.1.3-cyberdeck-tbx304l-p13c-gff52314fba7f-dirty`
- `smp_initialization = PASS` — all 4 Cortex-A53 cores activated
- `initramfs_unpack = PASS` — unpacked cleanly
- `init_launch_reached = PASS` — `Run /init as init process` at `0.232200s`
- `persistent_logging = PASS` — `ramoops@8ee00000` (`512 KiB`, `no-map`), `printk: legacy console [ramoops-1] enabled`
- `stable_boot = FAILED_KERNEL_OOPS` — NULL pointer dereference at `10.313922s` (`x0 = 0x0`, instruction `f9400001` in `clk_hw_get_rate+0x0/0x2c`)
- `display = FAILED_PROBE` — `msm-mdss 1a00000.display-subsystem: probe ... failed with error -110`
- `gpu = FAILED_PROBE` — `adreno 1c00000.gpu: probe ... failed with error -110`
- `usb = UNVERIFIED` — oops occurred before USB UDC completed probe

Note on `Kernel image misaligned at boot`: stock Lenovo `aboot` loaded the image at `0x80080000` rather than `0x80000000` (non-fatal warning; `lk2nd-msm8952` guarantees `0x80000000`).

---

## 2. Clock Dependency Chain Trace (Root Cause of `10.313922s` Oops)

Verified directly in pinned source `ff52314fba7f37c54a1d859572ead3784be6e241`:

1. **DTS wiring (`msm8917.dtsi` / compiled `msm8917-lenovo-tbx304l-cyberdeck.dts`):**
   - `mailbox@b011000` (`qcom,msm8939-apcs-kpss-global`, `syscon`):
     - `clocks = <&a53pll>, <&gcc GCC_GPLL0_EARLY>, <&rpmcc RPM_SMD_XO_CLK_SRC>`
     - `clock-names = "pll", "aux", "ref"`
   - `clock-controller@1800000` (`qcom,gcc-msm8917`): `clocks = <&xo_board>, <&sleep_clk>, <&dsi0pll>, <&dsi0pllbyte>`
   - `clock@b016000` (`qcom,msm8939-a53pll`)
   - `/remoteproc/smd-edge/rpm-requests/clock-controller` (`qcom,rpmcc-msm8917`)
2. **Driver registration order:**
   - `drivers/clk/qcom/gcc-msm8917.c`: `core_initcall(gcc_msm8917_init)` (level 1) — provides `gpll0_early` (`GCC_GPLL0_EARLY`, DT cell `0x8f`).
   - `drivers/mailbox/qcom-apcs-ipc-mailbox.c`: `postcore_initcall(qcom_apcs_ipc_init)` (level 2).
   - `drivers/pinctrl/qcom/pinctrl-msm8917.c`: `arch_initcall(msm8917_pinctrl_init)` (level 3).
   - `drivers/clk/qcom/a53-pll.c` & `apcs-msm8916.c`: `module_platform_driver` (level 6).
3. **Failure mechanism in `p13c-b02`:**
   - `# CONFIG_MSM_GCC_8917 is not set` prevented `qcom,gcc-msm8917` from registering at all.
   - `qcom_apcs_ipc_probe` deferred waiting for `aux` (`GCC_GPLL0_EARLY`); `qcom-iommu`, `adreno`, and `msm-mdss` deferred waiting for GCC clocks.
   - At `t = 10.31s`, `driver_deferred_probe_timeout` expired: `iommu@1e20000`/`iommu@1f08000` logged `failed to get iface clock`; `adreno` and `msm-mdss` failed with `-110`.
   - `deferred_probe_work_func` then forced `qcom_apcs_ipc_probe` -> registered child `qcom-apcs-msm8916-clk` (`drivers/clk/qcom/apcs-msm8916.c`).
   - `qcom_apcs_msm8916_clk_probe()` called `devm_clk_register_regmap()` with parent index 0 `{ .fw_name = "aux", .name = "gpll0_vote" }`. Because `gcc` never registered, parent `clk_hw *` was `NULL`.
   - Inside `__clk_register()` (`drivers/clk/clk.c:4029`), `mux_div_recalc_rate()` (`drivers/clk/qcom/clk-regmap-mux-div.c:213`) called `clk_hw_get_rate(NULL)` (`drivers/clk/clk.c:581`), which dereferenced `hw->core` (`ldr x1, [x0]`, `f9400001`).
4. **Fix strategy (root cause, zero workarounds):**
   - Enable `CONFIG_MSM_GCC_8917=y` and `CONFIG_PINCTRL_MSM8917=y`.
   - Do **not** patch `clk_hw_get_rate()`, inject fake clock rates, or disable APCS/SMP/cpufreq.

---

## 3. Complete 20-Subsystem DTB vs. `p13c-b02` `kernel.config` Audit

| # | Subsystem | Enabled DTB `compatible` | Kconfig Symbol | `p13c-b02` State | Phase 13D Action / Notes |
| --- | --- | --- | --- | --- | --- |
| 1 | MSM8917 GCC | `qcom,gcc-msm8917` | `CONFIG_MSM_GCC_8917` | **`n` (MISSING)** | **Fixed → `=y`** (mandatory pre-compile check) |
| 2 | MSM8917 Pinctrl | `qcom,msm8917-pinctrl` | `CONFIG_PINCTRL_MSM8917` | **`n` (MISSING)** | **Fixed → `=y`** (mandatory pre-compile check) |
| 3 | A53 PLL | `qcom,msm8939-a53pll` | `CONFIG_QCOM_A53PLL` | `y` | Retained `=y` (mandatory) |
| 4 | APCS IPC & Clk | `qcom,msm8939-apcs-kpss-global` | `CONFIG_QCOM_APCS_IPC`, `CONFIG_QCOM_CLK_APCS_MSM8916` | `y`, `y` | Retained `=y` (mandatory) |
| 5 | RPM SMD Clocks | `qcom,rpmcc-msm8917` | `CONFIG_QCOM_CLK_SMD_RPM`, `CONFIG_QCOM_SMD_RPM`, `CONFIG_QCOM_SMEM` | `y`, `y`, `y` | Retained `=y` (mandatory) |
| 6 | Regulators | `qcom,rpm-pm8937-regulators`, `qcom,pm8937-regulators`, `qcom,pmi8950-lab-ibb` | `CONFIG_REGULATOR_QCOM_SMD_RPM`, `CONFIG_REGULATOR_QCOM_SPMI`, `CONFIG_REGULATOR_QCOM_LABIBB` | `y`, `y`, **`n`** | RPM & SPMI retained `=y`; `LABIBB` left `n` (NT35521S BOE uses `lcd_3v3` GPIO46 + `pmi8950_wled`, not LAB/IBB) |
| 7 | Power Domains | `qcom,msm8917-rpmpd` | `CONFIG_QCOM_RPMPD`, `CONFIG_QCOM_GDSC` | `y`, `y` | Retained `=y` |
| 8 | Qualcomm IOMMU | `qcom,msm8917-iommu` | `CONFIG_QCOM_IOMMU`, `CONFIG_ARM_SMMU` | `y`, `y` | Retained `=y` (now receives GCC iface clock) |
| 9 | Adreno GPU | `qcom,adreno-306.32` | `CONFIG_DRM_MSM`, `CONFIG_DRM_MSM_GPU_STATE` | `y`, `y` | Retained `=y` (requires `a300_pfp.fw`/`a300_pm4.fw` in full OS; diag expects probe/fw note) |
| 10 | MDSS | `qcom,mdss` | `CONFIG_DRM_MSM` | `y` | Retained `=y` |
| 11 | MDP5 | `qcom,msm8917-mdp5` | `CONFIG_DRM_MSM_MDP5` | `y` | Retained `=y` |
| 12 | DSI & PHY | `qcom,mdss-dsi-ctrl`, `qcom,dsi-phy-28nm-8937`, `lenovo,tbx304x-nt35521s-boe` | `CONFIG_DRM_MSM_DSI`, `CONFIG_DRM_MSM_DSI_28NM_PHY`, `CONFIG_DRM_PANEL_LENOVO_TBX304X_NT35521S_BOE` | `y`, `y`, `y` | Retained `=y` |
| 13 | WLED Backlight | `qcom,pmi8950-wled` | `CONFIG_BACKLIGHT_QCOM_WLED` | `y` | Retained `=y` |
| 14 | USB Controller & PHY | `qcom,ci-hdrc`, `qcom,usb-hs-28nm-femtophy` | `CONFIG_USB_CHIPIDEA*`, **`CONFIG_PHY_QCOM_USB_HS_28NM`** | `y`, **`n` (MISSING)** | **Fixed → `=y`** (`PHY_QCOM_USB_HS` did NOT match `femtophy`!) |
| 15 | PMIC | `qcom,spmi-pmic-arb`, `qcom,pm8937`, `qcom,pmi8950`, `qcom,pm8941-*` | `CONFIG_SPMI_MSM_PMIC_ARB`, `CONFIG_MFD_SPMI_PMIC`, `CONFIG_PINCTRL_QCOM_SPMI_PMIC` | `y`, `y`, `y` | Retained `=y` (`rtc0`, `pwrkey`, `resin` already probed in Attempt 03!) |
| 16 | eMMC / SDHC | `qcom,sdhci-msm-v4` | `CONFIG_MMC_SDHCI_MSM` | `y` | Retained `=y` (never mounted in diag initramfs) |
| 17 | I2C | `qcom,i2c-qup-v2.2.1` | `CONFIG_I2C_QUP` | `y` | Retained `=y` |
| 18 | Goodix Touchscreen | `goodix,gt911` | `CONFIG_TOUCHSCREEN_GOODIX` | `y` | Retained `=y` (depends on pinctrl `gpio64`/`gpio65` now fixed) |
| 19 | Thermal Sensors | `qcom,msm8937-tsens`, `qcom,spmi-temp-alarm` | `CONFIG_QCOM_TSENS`, `CONFIG_QCOM_SPMI_TEMP_ALARM` | `y`, `y` | Retained `=y` |
| 20 | Battery & Charger | `qcom,pmi8950-smbchg`, `qcom,pmi8996-fg` | **`CONFIG_CHARGER_QCOM_SMBCHG`**, `CONFIG_BATTERY_PMI8994_FG` | **`n` (MISSING)**, `n` | **`SMBCHG` fixed → `=y`** (directly required by `usb@78db000` `extcon` + `vbus-supply`!). `BATTERY_PMI8994_FG` kept `n` for minimal diag (defer to Phase 14 power bring-up). |

### Additional Module/Firmware Observations (Not Changed for Minimal Diag)
- `CONFIG_QCOM_Q6V5_MSS=m`, `CONFIG_QCOM_WCNSS_PIL=m`, `CONFIG_WCN36XX=m`, `CONFIG_QCOM_APR=m`, `CONFIG_VIDEO_QCOM_VENUS=m`, `CONFIG_SND_SOC_MSM8916_WCD_*=m`, `CONFIG_QCOM_Q6V5_ADSP=n` — require userspace/firmware blobs (`wcnss`, `modem`, `adsp`, `venus`) and are intentionally left out of the RAM-only diagnostic build.
- `regulatory.db` error `-2` in Attempt 03 is expected/benign without rootfs firmware files.
- `remoteproc:smd-edge` / `qcom-smsm` `can't parse "mboxes" property` messages are benign upstream DT notes when modem/ADSP are not yet started.

---

## 4. Diagnostic Observability Improvements (`tablet-diag-init.sh`)

- Monotonic heartbeat markers at **`1, 5, 10, 15, 30, 60, 120` seconds** (capped at `DIAG_TIMEOUT`).
- Emits each marker + live snapshot (`uptime`, `clk_summary` line count, `devices_deferred` count & top 12 entries, `usb_udc`, `drm`, `fb`, `input_count`) to `/dev/kmsg` (only after `DEV_OK=1`), `/run/cyberdeck-diag.log`, and write-only USB CDC-ACM (`/dev/ttyGS0`).
- Zero persistent storage writes; zero shell/getty; zero premature `/dev/null` redirections.

---

## 5. Safety Policy

- `allow_flash = false`
- No automatic physical boot, flashing, formatting, or partition writes.
- Debian, QEMU, desktop, `lk2nd`, `b03`, `b04`, and `p13c-b02` artifacts remain untouched.
