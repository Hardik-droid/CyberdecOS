# Phase 13E — TB-X304L Runtime Resilience, USB Audit & Persistent Log Report

> **Status Summary:**
> - **CI Verification (`p13e-b01` & `p13e-b02`):** `PASS` (`build-phase13e-tbx304l`, runs `51376379050` and `51379849001`)
> - **Local Artifact Download / SHA-256 Verification (`p13e-b02`):** `PASS` (`artifacts/p13e-b02/` files match `SHA256SUMS`, `5/5 OK`)
> - **Physical Hardware Validation (`p13e-b02`, commit `28649173e8f0f3c02ba074341cc10af5a8e56c94`):**
>   - `runtime_stability_300s`: `PASS` (user-confirmed full 300-second physical runtime test on TB-X304L)
>   - `usb_enumeration`: `PASS` (`ci_hdrc.0`, `configured`, `VID_1D6B PID_0104 CYBERDECK-DIAG`, Windows `COM11` opened `115200 8N1`)
>   - `physical_display_fbcon`: `PASS`
>   - `serial_data_transmission`: `FAIL` (optional diagnostic capability — **nonblocking** for Debian integration; `0` bytes received on `COM11` during `p13e-b02`)
>   - `hw_snapshot_worker`: `BLOCKED_NEEDS_ID` (`hw_snapshot=BUSY_OR_DSTATE pid=142` repeatedly observed; prioritized in `p13e-b03` per-probe isolated workers)
>   - `overall_hardware_readiness`: `PARTIAL_PASS`
> - **`p13e-b03` Pre-Tag Status:** `IN_PROGRESS` (CI `PENDING`) — strict review (`#48`, `#49`) identified dual `/dev/ttyGS0` writer race + `gs_close()` `kfifo_reset()`, silent stderr swallowing, missing `tty_mode`, duplicate monolithic `diag_spawn_hw_snapshot_worker`, `elapsed_time` overwrite on `.done` probes, `/proc/<pid>/stat` parsing bug, `diag_safe_halt()` worker leak, and 3 host-side `Capture-DiagSerial.ps1` defects (`RtsEnable = $false`, `ReadExisting()`, no reconnect loop). All being fixed before tagging `p13e-b03`.
> - **No additional serial-only build cycles after `p13e-b03`.** Working kernel/DTB preserved untouched (`p13e-b02` vs `p13d-b01` differs only in `CONFIG_LOCALVERSION`).
> - **Phase 13 Overall Status:** `BLOCKED` — closure and Phase 14 native Debian integration readiness are evaluated after `p13e-b03` physical probe-identification validation
> - **Safety Policy:** `allow_flash = false` — zero flashing, formatting, partition writes, or automatic physical boots
> - **Active Rolling Rollback Generation:** **`p13d-b01`** (commit `922359b2773c`, run `51368373543`, artifact `cyberdeck-tbx304l-p13d-51368373543`, id `17677742955`) — preserved as the single verified rolling rollback
> - **Deferred:** AI integration and major GUI redesign

---

## 1. Local Artifacts & Diagnostics Inventory (Board Post `#16`)

Read-only inventory confirmed by `@usb-auditor` (`#16`):
- `artifacts/p13d-b01/`: PRESENT (`cyberdeck-diag-tbx304l-p13d.img`, `msm8917-lenovo-tbx304l-cyberdeck.dtb`, `reports/kernel.config` [1,367 `=y`, 291 `=m`], `reports/msm8917-lenovo-tbx304l-cyberdeck.dts`, `reports/config-audit.txt`, `reports/dtb-verify.json`, `reports/merge-config.log`, `manifest.json`)
- `artifacts/p13c-b02/`: PRESENT
- `diagnostics/phase13-attempt01/`: `console-ramoops.txt` (`215,452` B), `pmsg-ramoops-0.bin` (`131,060` B)
- `diagnostics/phase13-attempt02/`: `console-ramoops.txt` (`225,005` B)
- `diagnostics/phase13-attempt03/pstore/`: `console-ramoops` (`21,378` B, `7AFEF2AC...`), `dmesg-ramoops-0.enc.z` (`7,234` B, `E301C625...`), `pmsg-ramoops-0` (`131,060` B, `75C63A18...`)
- `diagnostics/phase13-attempt04/pstore/pstore/` (**double-nested**): `console-ramoops` (`95,890` B, `71A53B60...`), `dmesg-ramoops-0.enc.z` (`7,234` B, `E301C625...`), `pmsg-ramoops-0` (`933` B, `0E059D3A...`)

---

## 2. Nine-Item USB Hardware Audit (`p13d-b01` DTB + `kernel.config` + Linux `ff52314fba7f`, `#16`)

Compared against `p13c-b02`, `p13d-b01` already included all 5 previously missing built-ins (`CONFIG_MSM_GCC_8917=y`, `CONFIG_PINCTRL_MSM8917=y`, `CONFIG_PHY_QCOM_USB_HS_28NM=y`, `CONFIG_CHARGER_QCOM_SMBCHG=y`, `CONFIG_QCOM_PMIC_SEC_WRITE=y`). **Zero missing/wrong `=m` USB symbols and zero DT mismatches were found in `p13d-b01`.**

| # | Subsystem | Result | Key Evidence (`msm89x7-mainline/linux @ ff52314fba7f`) |
| --- | --- | --- | --- |
| 1 | ChipIdea controller & glue (`ci_hdrc_msm.c`) | `PASS` | DT `/soc@0/usb@78db000` (`qcom,ci-hdrc`, `okay`) matches `msm_ci_dt_match`. `CONFIG_USB_CHIPIDEA=y`, `MSM=y`, `GENERIC=y`, `HOST=y`, `UDC=y`, `NPCM/IMX/TEGRA=y`. (`USB_CHIPIDEA_PCI` irrelevant; `USB_EHCI_MSM` does not exist in `ff52314fba7f` — superseded by `ci_hdrc_msm` + `USB_EHCI_HCD=y`.) |
| 2 | USB PHY (`phy-qcom-usb-hs-28nm.c`) | `PASS` | DT `/soc@0/phy@6c000` (`qcom,usb-hs-28nm-femtophy`, `okay`, `phandle=<0x7f>`, `phys=<0x7f>`, `phy-names="usb-phy"`). Clocks (`xo-board` 19.2 MHz, `GCC_USB_HS_PHY_CFG_AHB_CLK`, `GCC_USB2A_PHY_SLEEP_CLK`), resets (`GCC_QUSB2_PHY_BCR`, `GCC_USB2_HS_PHY_ONLY_BCR`), and regulators (`pm8937_l2` 1.2V, `l7` 1.8V, `l13` 3.075V) match driver. `CONFIG_GENERIC_PHY=y`, `CONFIG_PHY_QCOM_USB_HS_28NM=y`, `CONFIG_REGULATOR_QCOM_SMD_RPM=y`, `CONFIG_RESET_CONTROLLER=y`. |
| 3 | `extcon` provider | `PASS` | DT `usb@78db000` `extcon=<0x59 0x59>` -> `pmi8950_smbcharger` (matches upstream `msm8917-lenovo-tbx304x.dts`). Registers `EXTCON_USB`, `EXTCON_USB_HOST`, `EXTCON_CHG_USB_SDP/DCP/CDP`. `CONFIG_EXTCON=y` (`EXTCON_QCOM_SPMI_MISC=y` also set, not required by `pmi8950-smbchg`). |
| 4 | SMBCHG provider (`qcom-smbchg.c`) | `PASS` (runtime caveat) | DT `pmic@2/smbchager@1000` (`qcom,pmi8950-smbchg`, `okay`, `monitored-battery=<0x58>` 4.4V/2.0A). Attempt 04 log line 639 confirmed `SCHG_LITE` (`smbchg_lite = true`). All 16 non-NULL `smbchg_irqs[]` names verified present in DTB's 31 `interrupt-names`. `MFD_SPMI_PMIC=y`, `SPMI=y`, `SPMI_MSM_PMIC_ARB=y`, `REGMAP_SPMI=y`, `POWER_SUPPLY=y`, `CHARGER_QCOM_SMBCHG=y`, `QCOM_PMIC_SEC_WRITE=y`. Schedules `detect_work` after **2000 ms**. Caveat: if `smbchg_init()` fails (SPMI sec write/IRQ), both `extcon` and `otg-vbus` vanish and `ci_hdrc` defers forever. |
| 5 | VBUS regulator | `PASS` | DT child `otg-vbus { phandle=<0x80>; }` under `pmi8950_smbcharger`, referenced as `vbus-supply=<0x80>`. Matches `otg_rdesc.of_match = "otg-vbus"`. (`CONFIG_REGULATOR_QCOM_USB_VBUS` unset and not needed.) |
| 6 | USB clocks & resets (`gcc-msm8917.c`) | `PASS` | `usb@78db000`: `GCC_USB_HS_AHB_CLK` (128), `GCC_USB_HS_SYSTEM_CLK` (130), `assigned-clock-rates=80000000` (`0x4c4b400`, MSM8917 table, not MSM8937 57.14 MHz), `GCC_USB_HS_BCR` (3). `phy@6c000`: `GCC_USB_HS_PHY_CFG_AHB_CLK` (129), `GCC_USB2A_PHY_SLEEP_CLK` (127), `GCC_QUSB2_PHY_BCR` (2), `GCC_USB2_HS_PHY_ONLY_BCR` (4). `MSM_GCC_8917=y`, `PINCTRL_MSM8917=y`, `QCOM_A53PLL=y`, `QCOM_CLK_APCS_MSM8916=y`, `QCOM_CLK_SMD_RPM=y`. |
| 7 | USB role & `dr_mode` | `PASS` (keep `otg`) | DT `dr_mode="otg"`, no `usb-role-switch` (matches upstream). `USB_ROLE_SWITCH=y`, `USB_OTG=y`. Per `core.c:749-758` and `otg.c:132-146`, `ci_get_platdata()` still defers on `extcon` regardless of `dr_mode`, and `ci_hdrc_msm_probe` does not set `CI_HDRC_DUAL_ROLE_NOT_OTG` or `CI_HDRC_FORCE_VBUS_ACTIVE_ALWAYS`. Do **not** blindly switch `dr_mode` to `"peripheral"`. |
| 8 | ConfigFS & CDC-ACM | `PASS` (all `=y`) | `CONFIG_CONFIGFS_FS=y`, `CONFIG_USB_CONFIGFS=y`, `CONFIG_USB_CONFIGFS_ACM=y`, `CONFIG_USB_F_ACM=y`, `CONFIG_USB_LIBCOMPOSITE=y`, `CONFIG_USB_U_SERIAL=y`, `CONFIG_USB_CONFIGFS_SERIAL=y`, `CONFIG_USB_F_SERIAL=y`, `CONFIG_USB_CONFIGFS_ECM=y`, `CONFIG_USB_F_ECM=y`, `CONFIG_USB_U_ETHER=y`. Zero `=m`. |
| 9 | UDC registration & binding | `PASS` | `CONFIG_USB_GADGET=y`, `CONFIG_USB_CHIPIDEA_UDC=y`; `ci_hdrc_probe()` -> `ci_hdrc_gadget_init()` -> `usb_add_gadget_udc()`. |

**Evidence-backed guard added to Phase 13E (`#19`, `#20`):** Added 5 already-`=y` symbols to `REQUIRED_BUILTIN` in [kconfig_audit.py](file:///d:/tab/CyberDeckOS/scripts/linux/kconfig_audit.py) so they cannot regress silently (`55` mandatory symbols total, `9/9` tests in [test_kconfig_audit.py](file:///d:/tab/CyberDeckOS/tests/vm/test_kconfig_audit.py)):
- `CONFIG_USB_CHIPIDEA_MSM`
- `CONFIG_CONFIGFS_FS`
- `CONFIG_USB_LIBCOMPOSITE`
- `CONFIG_USB_U_SERIAL`
- `CONFIG_QCOM_PMIC_SEC_WRITE`

---

## 3. Android Charger-Mode Overwriting CyberDeck `console-ramoops` (`#16`)

### Direct Forensic Proof
- **Attempt 03 `console-ramoops`** (`21,378` B, `7AFEF2AC...`): CyberDeck `7.1.3-cyberdeck-tbx304l-p13c-gff52314fba7f-dirty`, ending at `10.315841s` Oops.
- **Attempt 04 `console-ramoops`** (`95,890` B, `71A53B60...`): stock Android charger-mode `3.18.140-perf-g2d1bc91f6d9d-dirty` (`androidboot.mode=charger`, `ramoops: attached 0x80000@0x8ee00000, ecc: 0/0`, `pstore: decompression failed;returned -5`, `charger: last_kmsg not found. Cold reset?`, ending `charger: [46826] rebooting`).
- **Attempt 03 & 04 `dmesg-ramoops-0.enc.z`**: **byte-for-byte identical** (`7,234` B, SHA-256 `E301C62580C388068283CA253B611505260ED217D4C94310A58DEC5FCD72D516`). Decoded payload (`====229812.666716-C\n` + raw deflate `wbits=-15`, 311 lines) is `Oops#1 Part1` from **`p13c-b02`**, **not** `p13d-b01`.
- **`pmsg-ramoops-0`**: overwritten from `131,060` B (`75C63A18...`) to `933` B (`0E059D3A...`) by Android charger-mode userspace.
- **Conclusion:** Attempt 04 contains **no `p13d-b01` log**. If `p13d-b01` exited cleanly without panicking, `dmesg-ramoops-0.enc.z` was never updated and its `console-ramoops` was wiped by the subsequent 46.9s charger-mode boot.

### Root Mechanism (`fs/pstore/ram.c`)
Both CyberDeck and stock Android 3.18 attach to the **exact same physical DRAM range `0x80000@0x8ee00000`**. `ramoops` partitions it into `dmesg` dump zones (`0x10000` = 4×`0x4000`, written **only** on panic/oops), `console` (`cprz`, `0x40000` circular ring buffer written continuously on **every** boot), `pmsg` (`mprz`, `0x20000`), and `ftrace` (`0x10000`). When the tablet powers off or reboots with USB VBUS attached, LK boots Android with `androidboot.mode=charger`, immediately overwriting `console-ramoops` and `pmsg-ramoops-0`, failing to decompress 7.1.3's deflate dump (`-5`), and leaving the stale `p13c-b02` `dmesg-ramoops-0.enc.z` untouched because charger-mode did not panic.

### RAM-Only Log Recovery Procedure (Avoiding Charger-Mode Overwrites)
1. Unplug USB **before** CyberDeck halts/reboots — or hold **Vol Down** continuously through reset/power-on to enter **fastboot** directly (never allow LK to boot Android/charger-mode with USB attached).
2. Immediately `fastboot boot` RAM recovery (e.g. TWRP) with **zero intermediate Android boots**.
3. Pull all `/sys/fs/pstore/*` files into a flat timestamped directory (avoid nested `pstore/pstore/`).
4. Immediately verify `Linux version`, `build_id=`, `boot_id=`, and SHA-256 of every pulled file (treat `dmesg-ramoops-*` as stale unless its kernel version/timestamp matches).

---

## 4. Phase 13E Implementation Summary (`p13e-b01` -> `p13e-b02`)

### `p13e-b01` (Commit `8911458217568fda248be2c61b2a5b398ec81f55`, 7 Files — `#17`, `#18`, `#20`, `#21`)
- **[tablet-diag-init.sh](file:///d:/tab/CyberDeckOS/distro/init/tablet-diag-init.sh):**
  - 10 exact boot stage markers (`CD_STAGE_01_INIT_ENTERED` .. `CD_STAGE_10_RUNTIME_READY`) + `CD_STAGE_XX_..._FAIL reason=<exact>` emitted to console, `/run/cyberdeck-diag.log`, and `/dev/kmsg` (strictly gated on `DEV_OK=1` & char device).
  - Unique `BUILD_ID` (`CYBERDECK_BUILD_ID`) and `BOOT_ID` (`/proc/sys/kernel/random/boot_id` with fallback) logged at startup, stage markers, and every heartbeat.
  - Nonblocking background `diag_usb_worker` (`< /dev/null &`) writing atomically (`tmp.$$` + `mv -f`) to `/run/usb-diag.state`; `mv` and `rm` added to `REQUIRED_APPLETS`.
  - Default `DIAG_TIMEOUT_DEFAULT=300` (clamped `15..600`), heartbeat schedule `1 5 10 15 30 60 120 180 240 300`.
- **[cyberdeck-diag.fragment.conf](file:///d:/tab/CyberDeckOS/device/lenovo-tbx304l/kernel/cyberdeck-diag.fragment.conf):** `CONFIG_LOCALVERSION="-cyberdeck-tbx304l-p13e"` (no new kernel symbols, `dr_mode` untouched).
- **[kconfig_audit.py](file:///d:/tab/CyberDeckOS/scripts/linux/kconfig_audit.py) & [test_kconfig_audit.py](file:///d:/tab/CyberDeckOS/tests/vm/test_kconfig_audit.py):** Added 5 verified USB guards + negative `n`/`m` `subTest`s (`55` mandatory `=y`).
- **[android_bootimg.py](file:///d:/tab/CyberDeckOS/scripts/linux/android_bootimg.py):** `DEFAULT_CMDLINE` updated `cyberdeck.diag_timeout=120` -> `cyberdeck.diag_timeout=300`.
- **[build-phase13e-tbx304l.yml](file:///d:/tab/CyberDeckOS/.github/workflows/build-phase13e-tbx304l.yml):** Dedicated `p13e-*` / `workflow_dispatch` workflow, fail-closed `kconfig_audit.py` + DTB verify before `Image.gz`, exact `REQUIRED_APPLETS` match (including `mv`/`rm`), conditional `phase-13e-runtime-usb.md` copy, zero `fastboot` commands, `allow_flash: false`.

### `p13e-b02` D-State & Heartbeat-First Hardening (Commit `28649173e8f0f3c02ba074341cc10af5a8e56c94`, 3 Files — `#25`, `#26`, `#29`, `#30`, `#34`, `#35`, `#36`)
Independent read-only audit (`#25`) caught two PID 1 resilience gaps in `p13e-b01`, both closed in `p13e-b02`:
1. **Heartbeat BEFORE potentially blocking probes:** `main()` now emits `CD_STAGE_10_RUNTIME_READY` and the initial pure-`/proc` heartbeat (`t=0s hb_count=0`) immediately after `CD_STAGE_01..05`, strictly **before** launching `hw_probes_worker`, `hw_snapshot_worker`, or `usb_worker`.
2. **D-state isolation in PID 1:** One-shot probes moved into background `diag_hw_probes_worker()` (atomic `/run/hw-probes.log`). Periodic `sysfs`/`debugfs`/`input` reads moved into background `diag_collect_hw_snapshot_to_file()` (atomic `/run/hw-snapshot.state`); if still alive on the next heartbeat, PID 1 logs `hw_snapshot=BUSY_OR_DSTATE pid=...` instead of blocking or spawning duplicates. Shutdown uses `diag_stop_bg_pid_nowait` (`SIGTERM` -> 2s poll -> `SIGKILL`, zero `wait`).
3. **D-state-safe UDC unbind:** `diag_usb_cdc_teardown()` runs `printf '\n' > "${USB_GADGET_DIR}/UDC"` asynchronously with `diag_wait_bg_pid_bounded_nowait "usb_unbind" "${unbind_pid}" 2` (max 2s poll -> `SIGKILL`, zero synchronous `timeout`, zero `wait`).
4. **Build ID bump:** Default `CYBERDECK_BUILD_ID` and workflow `manifest.json` `"build_id"` bumped to `"p13e-b02"`.
5. **Pre-commit verification (`#30`, `#36`):** `61/61` unit tests (`42` VM/DTB/Kconfig/bootimg + `22` init tests post-bump = **`64/64` total** across `p13e-b02`!), `bash -n`, PyYAML, `CRLF=0`.

---

## 5. CI Verification Metadata (`#28`, `#38`)

### `p13e-b01` (Superseded by `p13e-b02`; preserved for history)
- **Branch / Commit / Tag:** `phase12-arm64-tablet` / `8911458217568fda248be2c61b2a5b398ec81f55` (`8911458`) / `p13e-b01` (`8625959665316281bf5815515cc9ad818f402424`)
- **Run / Job:** [Run `51376379050`](https://github.com/Hardik-droid/CyberdecOS/actions/runs/51376379050) (`run_number: 1`, `completed / success`), Job `158734355081` (`Build & Verify TB-X304L Phase 13E Diagnostic Image`)
- **Isolation:** ONLY `build-phase13e-tbx304l` triggered.
- **Timestamps:** Run `2026-12-23T16:02:51Z -> 16:14:16Z` (11m 25s); Job `16:02:54Z -> 16:14:14Z` (11m 20s)
- **Steps (all `success`):** step 5 Kconfig/DTB `16:03:41Z -> 16:04:04Z` (23s); step 6 `Image.gz`/`vmlinux`/`Image.gz-dtb` `16:04:04Z -> 16:14:03Z` (9m 59s); step 7 initramfs `16:14:03Z -> 16:14:06Z`; step 8 pack+verify `16:14:06Z -> 16:14:07Z`; steps 9–11 uploads `16:14:07Z -> 16:14:14Z`.

| Artifact Name | ID | Size (Bytes) | Zip SHA-256 | Created (UTC) | Expires (UTC) |
| --- | --- | --- | --- | --- | --- |
| `cyberdeck-tbx304l-p13e-51376379050` | `17682362121` | `28,289,931` | `794880ed9353dcc426c97fbe5164eb429466c60f47611de88cfe20193c657195` | `2026-12-23T16:14:11Z` | `2027-01-22T16:14:09Z` |
| `cyberdeck-tbx304l-p13e-debug-symbols-51376379050` | `17682566690` | `10,940,351` | `cc5429ba0586aa00bb3e4037636df7f41aefc0816eaf15e7c27d965ef17584e7` | `2026-12-23T16:14:14Z` | `2027-01-22T16:14:12Z` |
| `cyberdeck-tbx304l-p13e-reports-51376379050` | `17681489706` | `906,341` | `c7504a0898783ea6cfadcfeaf58f1882e3c45dbd30a81b0bab83106dec0e1405` | `2026-12-23T16:14:08Z` | `2027-01-06T16:14:07Z` |

### `p13e-b02` (Latest Phase 13E CI-green candidate)
- **Branch / Commit / Tag:** `phase12-arm64-tablet` / `28649173e8f0f3c02ba074341cc10af5a8e56c94` (`2864917`) / `p13e-b02` (`526408af93440dbd7d1e7cc94c5e49e2b5bc2913`)
- **Committed Files (3 only, `+459/-95`):** `distro/init/tablet-diag-init.sh`, `tests/hardware/test_tablet_diag_init.py`, `.github/workflows/build-phase13e-tbx304l.yml`
- **Run / Job:** [Run `51379849001`](https://github.com/Hardik-droid/CyberdecOS/actions/runs/51379849001) (`run_number: 2`, `run_attempt: 1`, `event: push`, `completed / success`), Job `158746437593` (`Build & Verify TB-X304L Phase 13E Diagnostic Image`)
- **Isolation:** ONLY `build-phase13e-tbx304l` triggered (zero `build-phase12-arm64`, `build-virtual`, `build-lk2nd-tbx304l`, or `build-phase13d-tbx304l` runs created).
- **Timestamps:** Run `2026-12-23T16:18:51Z -> 16:29:55Z` (11m 04s); Job `16:18:55Z -> 16:29:54Z` (10m 59s)

| # | Step | Window (UTC) | Result |
| --- | --- | --- | --- |
| 1 | Set up job | `16:18:56Z -> 16:18:58Z` | `success` |
| 2 | Checkout repository | `16:18:58Z -> 16:19:02Z` | `success` |
| 3 | Install ARM64 kernel cross-compiler & verification tools | `16:19:02Z -> 16:19:36Z` | `success` |
| 4 | Fetch pinned `msm89x7-mainline/linux` (`ff52314fba7f37c54a1d859572ead3784be6e241`) | `16:19:36Z -> 16:22:28Z` | `success` |
| 5 | Pre-compile Kconfig audit & DTB verification (fail fast before `Image.gz`) | `16:22:28Z -> 16:22:58Z` (30s) | `success` |
| 6 | Cross-compile `Image.gz`, `vmlinux` & assemble `Image.gz-dtb` | `16:22:58Z -> 16:29:32Z` (6m 34s) | `success` |
| 7 | Build RAM-only ARM64 diagnostic initramfs (`busybox-static`, stage markers, nonblocking USB worker) | `16:29:32Z -> 16:29:42Z` | `success` |
| 8 | Pack & verify `cyberdeck-diag-tbx304l-p13e.img` + `SHA256SUMS` | `16:29:42Z -> 16:29:43Z` | `success` |
| 9 | Upload Phase 13E diagnostic reports (always) | `16:29:43Z -> 16:29:45Z` | `success` |
| 10 | Upload verified Phase 13E artifact bundle | `16:29:45Z -> 16:29:48Z` | `success` |
| 11 | Upload Phase 13E unstripped debug symbols artifact | `16:29:48Z -> 16:29:51Z` | `success` |
| 22 | Post Checkout repository | `16:29:51Z -> 16:29:51Z` | `success` |
| 23 | Complete job | `16:29:51Z -> 16:29:52Z` | `success` |

| Artifact Name | ID | Size (Bytes) | Zip SHA-256 | Created (UTC) | Expires (UTC) | Expired |
| --- | --- | --- | --- | --- | --- | --- |
| `cyberdeck-tbx304l-p13e-51379849001` | `17684280907` | `28,293,915` | `f8ee3a3e135e4940fc1a271e73d88927809de382bbe00f0bcf82b06306f136f1` | `2026-12-23T16:29:48Z` | `2027-01-22T16:29:45Z` | `False` |
| `cyberdeck-tbx304l-p13e-debug-symbols-51379849001` | `17683263750` | `10,940,364` | `cbc64f0d880a07a8e04eaae30cf430a5ec00b929b26af372b7a6b5dd755dc2bc` | `2026-12-23T16:29:51Z` | `2027-01-22T16:29:48Z` | `False` |
| `cyberdeck-tbx304l-p13e-reports-51379849001` | `17682869756` | `906,337` | `c42069906d5d5ff26c6994703be0a53002ddb5f2248a99c4b24f124c8f11d6f7` | `2026-12-23T16:29:45Z` | `2027-01-06T16:29:43Z` | `False` |

---

## 6. Local Verification Status & PowerShell Commands

- **Pre-commit host verification:** `PASS` (see `#30`, `#36`)
- **Local artifact download / SHA-256 verification (`p13e-b02`):** `PASS` — `artifacts/p13e-b02/` files match `SHA256SUMS`
- **Physical TB-X304L 300s runtime test (`p13e-b02`):** `PASS` — user-confirmed full 300-second physical runtime test (2026-12-23). No raw serial log is attached to this record.
- **USB serial transmission:** `OPTIONAL` diagnostic capability, not a mandatory OS functionality gate.

```powershell
Set-Location d:\tab\CyberDeckOS
gh auth login
$dest = "d:\tab\CyberDeckOS\artifacts\p13e-b02"
gh run download 51379849001 -R Hardik-droid/CyberdecOS -n cyberdeck-tbx304l-p13e-51379849001 -D $dest
Get-Content "$dest\SHA256SUMS" | ForEach-Object {
  $parts = $_ -split '\s+', 2
  $actual = (Get-FileHash -Algorithm SHA256 "$dest\$($parts[1])").Hash.ToLower()
  $status = if ($actual -eq $parts[0].ToLower()) { 'OK' } else { 'FAIL' }
  "$($parts[1]): $status ($actual)"
}
python3 scripts/linux/android_bootimg.py verify --image "$dest\cyberdeck-diag-tbx304l-p13e.img"
python3 scripts/linux/tbx304l_dtb_verify.py --dtb "$dest\msm8917-lenovo-tbx304l-cyberdeck.dtb" --no-dtc
Get-Content "$dest\reports\config-audit.txt"
Get-Content "$dest\reports\dtb-verify.json"
```

---

## 7. Rolling Rollback & Safety Policy

- **Active rolling rollback generation:** `p13d-b01` (commit `922359b2773c`, run `51368373543`, artifact `cyberdeck-tbx304l-p13d-51368373543`, id `17677742955`) — preserved as the single verified rolling rollback. `p13e-b02` is recorded as a physically validated candidate; promotion is evaluated at Phase 13 closure.
- `allow_flash = false`.
- No automatic physical boot, flashing, formatting, or partition writes.
- Do not modify or rebuild Debian, QEMU, the desktop, `b03` generic ARM64 VM, `b04`, or `lk2nd`.

## 8. Updated Phase 13E Acceptance Criteria for `p13e-b03` and Closure

### Physical validation record (`p13e-b02`)
- The user confirmed that `p13e-b02` completed the full 300-second physical runtime test (`PASS`).
- Physical native Linux boot: `PASS`.
- Overall hardware integration validation: `IN_PROGRESS`.
- USB serial transmission is an optional diagnostic capability. It is **not** a mandatory OS functionality gate. Treat a serial failure as nonblocking unless it indicates a broader USB defect.

### `p13e-b03` implementation (pre-tag consolidated fixes)
- Default `BUILD_ID=p13e-b03`.
- Single serialized persistent `/dev/ttyGS0` writer (beacon worker owns the FD; no concurrent full-`LOG_FILE` `cat` replay or `gs_close()` `kfifo_reset()` race) transmitting the 3-line `\r\n` beacon (`CYBERDECK_SERIAL_ALIVE` / `BUILD_ID=p13e-b03` / `UPTIME=<seconds>`) plus bounded incremental log chunks, capturing stderr to tmpfs, recording `tty_present` + `tty_mode` (`ls -ld`) + `writer_state` + `last_ok_uptime` + `bytes_written` + `writes_ok` + `writes_fail` + `reason` in `/run/serial-beacon.state`, shown on console. Failures are nonblocking.
- Host capture ([Capture-DiagSerial.ps1](file:///d:/tab/CyberDeckOS/scripts/windows/Capture-DiagSerial.ps1)): `$serial.RtsEnable = $true`, raw `BaseStream.Read` into `FileStream` with periodic progress, reconnect loop until `$deadline`, strictly read-only.
- Per-probe isolated workers: `clk_summary`, `devices_deferred`, `udc`, `drm`, `fb`, `input` (duplicate monolithic `diag_spawn_hw_snapshot_worker` retired from `main()`), each single-slot, recording `name`, `start_time`, `elapsed_time` (frozen on completion), `state`, `pid`, `wchan`, `proc_state` (parsed after `) `), `summary`, and `reason` to identify the blocked hardware probe.
- Final markers: `CD_RUNTIME_300S_PASS` -> 20-second visible hold (`FINAL_HOLD_SEC` default `20`) -> `CD_SHUTDOWN_REQUESTED` -> async bounded shutdown (stops beacon + all 6 probe PIDs with zero `wait`).
- No kernel or DTB configuration changes in `p13e-b03`.

### `p13e-b03` implementation constraints
1. Do not modify working kernel or DTB configurations without evidence of a concrete defect.
2. Prioritize identifying the blocked hardware probe (per-probe isolated workers: `clk_summary`, `devices_deferred`, `udc`, `drm`, `fb`, `input`; single-slot PID tracking).
3. Treat USB serial transmission as nonblocking unless its failure indicates a broader USB defect.
4. Do not start additional serial-only build cycles (`p13e-b04`) after `p13e-b03`.
5. Preserve one verified rolling rollback (`p13d-b01`).
6. Keep `allow_flash=false`.
7. AI integration and major GUI redesign remain deferred.
8. Do not expand the current scope.

### Explicit Phase 13 Closure Criteria & Phase 14 Go/No-Go Gate
1. `p13e-b03` tablet-only CI `PASS` and artifact verified locally (`SHA256SUMS` + `android_bootimg.py verify` + `tbx304l_dtb_verify.py --no-dtc`).
2. Physical 300s TB-X304L runtime validation `PASS` emitting `CD_RUNTIME_300S_PASS`, holding summary visible for 20 seconds, then emitting `CD_SHUTDOWN_REQUESTED` and shutting down cleanly.
3. Blocked hardware probe (`hw_snapshot=BUSY_OR_DSTATE pid=142` in `p13e-b02`) identified with concrete evidence (`probe name`, `wchan`, `proc_state`, `elapsed_time`) from the isolated per-probe workers.
4. Physical native Linux boot `PASS` (`p13e-b02` 300s runtime test already `PASS`; `targets.tablet-tbx304l.boot = "PASS"`, `gui = "NOT_STARTED"`).
5. Overall hardware integration validation remains `IN_PROGRESS` until display/GPU/probe results are evaluated.
6. USB serial beacon/transmission is optional and nonblocking; failure is **not** a Phase 13 closure blocker unless it reveals a broader USB defect (zero additional serial-only builds after `p13e-b03`).
7. One verified rolling rollback preserved (`p13d-b01`, commit `922359b2773c`, run `51368373543`, artifact `17677742955`); promote only after all mandatory closure criteria pass.
8. `allow_flash=false`; no permanent flashing, formatting, or partition writes.
9. All reusable regression tests pass.
- **Go/No-Go Gate for Phase 14 (Native Debian Integration):** Proceed **GO** only when criteria 1–3 and 7–9 are met and the identified blocking probe is understood as non-fatal or has a targeted fix plan; do **not** start Phase 14 automatically.
