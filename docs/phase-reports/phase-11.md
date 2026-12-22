# Phase 11 — Lenovo TB-X304L Native Linux Compatibility Research

- **Status:** `PASS` (research, source/commit pinning, DTS inspection, boot header verification, Debian 13 `arm64` snapshot lock probe, and compatibility matrix complete; zero writes, zero flashing, zero automatic `fastboot boot`)
- **Date (UTC):** `2026-12-22T17:52:00Z`
- **Target:** `tablet-tbx304l` (`Lenovo TB-X304L`, device `X304L`, Qualcomm `MSM8917`)
- **Phase 12 Gate:** Do **NOT** begin Phase 12 until user reviews these findings.

---

## 1. Verified Upstream Sources & Pinned Commit Hashes

Fetched directly from GitHub REST API on `2026-12-22`:

| Repository | URL | Branch | Pinned Commit SHA | Commit Date (UTC) | License | Role |
| --- | --- | --- | --- | --- | --- | --- |
| `msm89x7-mainline/linux` | `https://github.com/msm89x7-mainline/linux` (Codeberg upstream mirror) | `msm89x7/7.1.3` | `ff52314fba7f37c54a1d859572ead3784be6e241` | `2026-12-09T21:56:12Z` | GPL-2.0 (`NOASSERTION` via API) | **Primary mainline-fork kernel + TB-X304x DTS** |
| `msm8916-mainline/lk2nd` | `https://github.com/msm8916-mainline/lk2nd` | `main` | `de1b35f4bf19b2ea47339fa30e2fd54ca4d0cfca` | `2026-12-18T15:56:38Z` | Mixed (MIT/BSD/GPL-2.0) | Secondary bootloader (`lk2nd-msm8952` lists `TB-X304x`) |
| `lenovo-devs/android_device_lenovo_TBX304` | `https://github.com/lenovo-devs/android_device_lenovo_TBX304` | `lineage-16.0` | `8672d5cbffbe4556f1e6183eeaaf0156e372ce6a` | `2020-12-12T10:14:39Z` | Unspecified (`None`) | Reference LineageOS device tree (`lineageos_tbx304_defconfig`) |
| `lenovo-devs/android_kernel_lenovo_msm8953` | `https://github.com/lenovo-devs/android_kernel_lenovo_msm8953` | `lineage-17.1` | `331772c6dd08d087cfa2e50ad69185f11bc5f47d` | `2020-05-30T13:48:02Z` | GPL-2.0 (`NOASSERTION` via API) | Downstream 3.18 kernel reference |
| `HighwayStar/android_device_lenovo_TBX304-twrp` | `https://github.com/HighwayStar/android_device_lenovo_TBX304-twrp` | `android-9.0` | `c8f98a62e7dd87cbee44cf66010641208bca29e4` | `2020-12-06T16:17:07Z` | Unspecified (`None`) | TWRP `BoardConfig.mk` boot offset cross-check |
| `SevenMaxs/android_device_lenovo_tb_x304l` | `https://github.com/SevenMaxs/android_device_lenovo_tb_x304l` | `twrp` | `e7f80449ca8a43f18bdc3775d242dedf116aa7d4` | `2018-03-07T17:28:59Z` | Unspecified (`None`) | TB-X304L-specific TWRP `BoardConfig.mk` cross-check |

---

## 2. Exact TB-X304x Device Tree & `lk2nd` Findings

- **Exact Mainline-Fork DTS Confirmed:** `arch/arm64/boot/dts/qcom/msm8917-lenovo-tbx304x.dts` (`msm89x7-mainline/linux` @ `ff52314fba7f`)
  - `compatible = "lenovo,tbx304x", "qcom,msm8917";`
  - `model = "Lenovo Tab 4 10 (tbx304x)";`
  - `qcom,board-id = <0x1000b 0>;`
  - `qcom,msm-id = <QCOM_ID_MSM8917 0>;`
  - Includes: `msm8917.dtsi`, `pm8937.dtsi`, `pmi8950.dtsi`, `msm8937-qdsp6.dtsi`.
  - **Note on TB-X304L vs TB-X304F:** Both share `tbx304x` display/touch/PMIC board definitions, while `TB-X304L` adds the LTE modem (`MSM8917` vs `APQ8017`). Do **not** substitute another MSM8917 device's DTB.
- **`lk2nd` Findings:** `Documentation/devices.md` lists `Lenovo Tab 4 10x (TB-X304x)` under `lk2nd-msm8952`. No standalone `*x304*` `.dts` file exists in `lk2nd` `main` (`LK2ND_X304_FILES: []`); `lk2nd-msm8952` uses runtime detection/quirks rather than a dedicated file. **Do NOT flash `lk2nd` during initial bring-up.**

---

## 3. Verified Kernel Architecture & Android Boot Image Parameters

Cross-checked identically across **both** `HighwayStar/android_device_lenovo_TBX304-twrp` and `SevenMaxs/android_device_lenovo_tb_x304l` `BoardConfig.mk` AND Phase 10 live Fastboot `getvar`:

| Parameter | Verified Value | Cross-Check Source |
| --- | --- | --- |
| Kernel Architecture | `arm64` (`aarch64`, `armv8-a`) | Phase 10 `uname -a` + `BoardConfig.mk` |
| Boot Image Format | Android `boot.img` v0 (`Image.gz-dtb` / appended DTB) | `HighwayStar` & `SevenMaxs` `BoardConfig.mk` |
| `BOARD_KERNEL_BASE` | `0x80000000` | Both `BoardConfig.mk` files |
| `BOARD_KERNEL_PAGESIZE` | `2048` | Both `BoardConfig.mk` files |
| `BOARD_KERNEL_OFFSET` | `0x00008000` | Both `BoardConfig.mk` files |
| `BOARD_KERNEL_TAGS_OFFSET` | `0x00000100` | Both `BoardConfig.mk` files |
| `BOARD_RAMDISK_OFFSET` | `0x01000000` | Both `BoardConfig.mk` files |
| `boot` partition size | `0x4000000` (`67,108,864` B / **`64 MiB`**) | Phase 10 Fastboot == both `BoardConfig.mk` files |
| `recovery` partition size | `0x4000000` (`67,108,864` B / **`64 MiB`**) | Phase 10 Fastboot == both `BoardConfig.mk` files |
| `system` partition size | `0x100000000` (`4,294,967,296` B / **`4 GiB`**, `ext4`) | Phase 10 Fastboot == `SevenMaxs` |
| `userdata` partition size | `0x23f579e00` (`9,652,641,280` B / **~`8.99 GiB`**, `ext4`) | Phase 10 Fastboot ≈ `SevenMaxs` (`-512` B) |
| `max-download-size` | `0x1ff00000` (~`511 MiB`) | Phase 10 Fastboot |
| Boot Device | `7824900.sdhci` | Phase 10 `/proc/mounts` == both `BoardConfig.mk` |
| Early UART Console | `earlycon=msm_hsl_uart,0x78B0000` (`blsp1_uart1`) | `SevenMaxs` + `msm8917-lenovo-tbx304x.dts` |
| Bootloader Unlock | **`unlocked: yes`** | Phase 10 Fastboot |

---

## 4. TB-X304L Hardware Compatibility Matrix (`msm8917-lenovo-tbx304x.dts`)

| Subsystem | DTS Node / Binding / Driver (`ff52314fba7f`) | Status (Source vs. Physical Runtime) |
| --- | --- | --- |
| **Display Panel & Backlight** | `mdss` + `mdss_dsi0` (`lenovo,tbx304x-panel`), `pmi8950_wled` (4 strings, external PFET), `lcd_3v3` (`gpio46`), reset `gpio60`. **3 panel drivers in tree:** `panel-lenovo-tbx304x-jd9364-boe.c`, `panel-lenovo-tbx304x-nt35521s-boe.c`, `panel-lenovo-tbx304x-nt35521s.c`. `simple-framebuffer` at `0x90001000` (`800x1280`, `r8g8b8`). | DTS & driver **present** (`RUNTIME_UNTESTED`) |
| **GPU** | `&gpu` (Adreno 308 / Freedreno A3xx) | DTS enabled (`RUNTIME_UNTESTED`; start with Slint software renderer) |
| **Touchscreen** | `goodix,gt911` on `blsp1_i2c3` (`reg = 0x5d`, IRQ `gpio65`, reset `gpio64`, `AVDD28=pm8937_l10`, `VDDIO=pm8937_l5`, `800x1280` inverted X/Y) | DTS enabled (`RUNTIME_UNTESTED`) |
| **eMMC Storage** | `sdhc_1` (`7824900.sdhci`, `vmmc=pm8937_l8`, `vqmmc=pm8937_l5`) | DTS enabled + Phase 10 confirmed (`RUNTIME_UNTESTED` on mainline) |
| **microSD Slot** | `sdhc_2` (`vmmc=pm8937_l11`, `vqmmc=pm8937_l12`, CD `gpio67` active-high) | DTS enabled (`RUNTIME_UNTESTED`) |
| **USB (Device/OTG)** | `&usb` (`dr_mode = "otg"`, `extcon = &pmi8950_smbcharger`, ChipIdea `ci-hdrc`) + `&usb_hs_phy` (`pm8937_l2`/`l7`/`l13`) | DTS enabled (`RUNTIME_UNTESTED`; ideal for USB gadget networking/SSH in Phase 13!) |
| **Wi-Fi / Bluetooth** | `&wcnss` (`pm8937_l5`) + `&wcnss_iris` (`qcom,wcn3620`, `pm8937_l7`/`l19`/`l9`/`l5`), `&wcnss_mem` | DTS enabled (`RUNTIME_UNTESTED`; requires device firmware blobs — **do not redistribute**) |
| **Audio / Speakers** | `&adsp`, `&apr`, `&lpass_codec`, `&wcd_codec`, dual `awinic,aw8738` amps (`gpio62` right, `gpio68` left), model `lenovo-tbx304` | DTS enabled (`RUNTIME_UNTESTED`) |
| **Battery / Charging** | `&pmi8950_fg` + `&pmi8950_smbcharger`, `simple-battery` (`7000 mAh`, `2 A` max, `3.4–4.4 V`) | DTS enabled (`RUNTIME_UNTESTED`) |
| **Buttons** | `pm8937_resin` (`KEY_VOLUMEDOWN`), `gpio-keys` `gpio91` (`KEY_VOLUMEUP`) | DTS enabled (`RUNTIME_UNTESTED`) |
| **LTE Modem** | Not enabled in `msm8917-lenovo-tbx304x.dts` | **`UNSUPPORTED / UNTESTED`** (last priority) |

---

## 5. Debian 13 (`trixie`) `arm64` Dependency Lock Verification

Probed directly from the pinned snapshots matching `config/sources.lock.json`:
- **Base `arm64` Index:** `https://snapshot.debian.org/archive/debian/20261220T204557Z/dists/trixie/main/binary-arm64/Packages.xz`
  - Size: `9,614,816` B
  - SHA-256: `5b9a010e6730e4019e90fcb81c92ad59f061955890d691b7d111637d3f8d3dab`
- **Security `arm64` Index:** `https://snapshot.debian.org/archive/debian-security/20261220T231429Z/dists/trixie-security/main/binary-arm64/Packages.xz`
  - Size: `333,116` B
  - SHA-256: `0f0e93aad6be0493820b55af9b9cbc14993f9f17b11f38ba6208fc0bab4ca78c`
- **Result:** **`34 / 34` userspace packages (`console` + `desktop`) VERIFIED present for `arm64`** (`apt 3.0.4`, `cage 0.2.0-2`, `dbus 1.16.6-0+deb13u1`, `dbus-user-session 1.16.6-0+deb13u1`, `foot 1.21.0-2`, `grim 1.4.0+ds-2+b2`, `libc6 2.41-12+deb13u6`, `pipewire 1.4.2-1`, `systemd-sysv 257.13-1~deb13u1`, `wireplumber 0.5.8-2`, `wlr-randr 0.4.1-1`, etc.).
- Only `linux-image-amd64` is absent (expected — replaced by custom `msm89x7-mainline/linux` `arm64` kernel + `msm8917-lenovo-tbx304x.dtb`).

---

## 6. Recovery & Rollback Requirements (Non-Negotiable)

1. **Current Working OS:** LineageOS 17.1 (`Android 10`) boots cleanly and `adb` works. **Do NOT overwrite `boot` (`mmcblk0p21`), `recovery` (`mmcblk0p22`), `system` (`mmcblk0p24`), or `userdata` (`mmcblk0p48`) during Phase 12/13.**
2. **Forbidden Partitions:** Never write to `modem`, `modemst1`, `modemst2`, `fsg`, `fsc`, `sbl1`, `sbl1bak`, `tz`, `tzbak`, `rpm`, `rpmbak`, `aboot`, `abootbak`, `persist`, `keymaster`, `keymasterbak`, `cmnlib*`, `devcfg*`, `sec`, `DDR`.
3. **Verify Backup Before Any Future Persistent Write:** Before Phase 15 ever considers flashing, back up `boot` and `recovery` (read-only) locally and verify SHA-256 checksums.

---

## 7. Recommended Safest Temporary Linux Boot Strategy (Phase 12 -> 13)

1. **Phase 12 (Build only, zero tablet writes):**
   - On GitHub Actions (`ubuntu-24.04`), cross-compile `msm89x7-mainline/linux` (`ff52314fba7f37c54a1d859572ead3784be6e241`) for `ARCH=arm64` with `msm8917-lenovo-tbx304x.dtb` appended (`Image.gz-dtb`).
   - Build a minimal **diagnostic initramfs** (`cyberdeck-diag-arm64`) containing BusyBox + USB gadget Ethernet (`g_ether` / ConfigFS) + telnet/SSH diagnostic shell + `dmesg` capture (no rootfs writes!).
   - Pack into Android `boot.img` v0 using the verified parameters (`--base 0x80000000 --pagesize 2048 --kernel_offset 0x00008000 --ramdisk_offset 0x01000000 --tags_offset 0x00000100`) and enforce `size <= 67,108,864` B (`64 MiB`).
2. **Phase 13 (RAM-only temporary boot, zero persistent writes):**
   - Manually run `fastboot boot cyberdeck-diag-tbx304l.img` (RAM-only — **NOT** `fastboot flash`!).
   - Because `fastboot boot` never touches eMMC, holding Power to reboot returns immediately to your untouched LineageOS 17.1!
   - If the stock bootloader ignores the appended DTB or shows a black screen, try chainloading **`lk2nd-msm8952` temporarily via `fastboot boot lk2nd-msm8952.img`** before ever considering any persistent write.
