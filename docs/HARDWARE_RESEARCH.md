# CyberDeck OS — Lenovo TB-X304L Hardware & Upstream Port Research

> **Evidence boundary:** This document records **Phase 11 offline web research** performed on `2026-12-21` via `search_web`. It does **not** constitute physical hardware verification, live Git clone inspection, or mainline kernel compilation. Every unverified value, commit SHA, regulator, panel timing, IC revision, and partition parameter remains explicitly `UNVERIFIED` / `null`. Contains **zero flash commands**.

## Target Identity

- **Project target ID:** `tablet-tbx304l` (`config/targets/tablet-tbx304l.toml`)
- **Reported device:** Lenovo Tab 4 10 LTE (`TB-X304L`)
- **Target OS:** Minimal Debian 13 (`trixie`) `arm64` (`aarch64-linux-gnu`), custom MSM8917 kernel + verified board DTB.
- **External port policy:** External trees (including postmarketOS `pmaports`) are inspected **for hardware/driver/DT evidence only**. CyberDeck OS packaging and distribution remain **Debian-native**.

## Baseline Source Inventory

| Source | Exact URL | Role | Branch (Observed) | License (Observed) | Commit SHA | Verification Tier |
| --- | --- | --- | --- | --- | --- | --- |
| `msm8916-mainline/lk2nd` | `https://github.com/msm8916-mainline/lk2nd` | Secondary bootloader (`lk2nd-msm8952` target covers MSM8917) | `main` | `MIT`, `BSD-3-Clause`, `GPL-2.0-only` / `GPL-2.0+` (mixed) | `null` (`UNVERIFIED`) | `SEARCH_OBSERVED` |
| `lk2nd` device list | `https://github.com/msm8916-mainline/lk2nd/blob/main/Documentation/devices.md` | Lists `Lenovo Tab 4 10x (TB-X304x)` under `lk2nd-msm8952` | `main` | Same as repo | `null` (`UNVERIFIED`) | `SEARCH_OBSERVED` |
| `msm89x7-mainline/linux` (GitHub mirror) | `https://github.com/msm89x7-mainline/linux` | Read-only mirror of mainline-fork kernel for MSM8917/8937/8940/SDM429/439/QM215 | `UNVERIFIED` (active dev branches mentioned; exact branch not pinned) | `GPL-2.0` (Linux kernel license; exact `COPYING` not fetched directly) | `null` (`UNVERIFIED`) | `SEARCH_OBSERVED` |
| `msm89x7-mainline/linux` (upstream Codeberg) | `https://codeberg.org/msm89x7-mainline/linux` | Upstream origin of the GitHub mirror above | `UNVERIFIED` | `GPL-2.0` (expected; verify directly) | `null` (`UNVERIFIED`) | `SEARCH_OBSERVED` |
| `postmarketOS/pmaports` | `https://gitlab.postmarketos.org/postmarketOS/pmaports` | Hardware/driver reference only (no official `lenovo-tb-x304l` mainline package confirmed in search) | `master` (implied by query; verify directly) | `GPL-3.0` (`LICENSE` file noted in search) | `null` (`UNVERIFIED`) | `SEARCH_OBSERVED` |
| postmarketOS porting guide | `https://postmarketos.org/porting/` (`https://wiki.postmarketos.org/wiki/Porting_to_a_new_device`) | General porting workflow documentation | N/A | N/A | N/A | `SEARCH_OBSERVED` |
| `SevenMaxs/android_device_lenovo_tb_x304l` | `https://github.com/SevenMaxs/android_device_lenovo_tb_x304l` | Historical TWRP recovery device tree for TB-X304L (`BoardConfig.mk`, fstab/partition refs) | 1 branch (exact name `UNVERIFIED`) | **No explicit root license file observed** (`UNVERIFIED`) | `null` (`UNVERIFIED`) | `SEARCH_OBSERVED` |
| `HighwayStar/android_device_lenovo_TBX304-twrp` | `https://github.com/HighwayStar/android_device_lenovo_TBX304-twrp` | Historical OmniROM-based TWRP tree for TB-X304 series | `UNVERIFIED` | `UNVERIFIED` | `null` (`UNVERIFIED`) | `SEARCH_OBSERVED` |
| `lenovo-devs/android_device_lenovo_TBX304` | `https://github.com/lenovo-devs/android_device_lenovo_TBX304` | Community LineageOS device tree for TB-X304 | `UNVERIFIED` (LineageOS 16.0 / 17.1 family) | `UNVERIFIED` (do not assume license) | `null` (`UNVERIFIED`) | `SEARCH_OBSERVED` |
| `lenovo-devs/android_kernel_lenovo_msm8953` | `https://github.com/lenovo-devs/android_kernel_lenovo_msm8953` | Community downstream kernel tree (named `msm8953`, hosts `tbx304` branches) | `lineage-16.0-tbx304`, `lineage-17.1-tbx304` (referenced in community threads) | `UNVERIFIED` (verify `COPYING` directly) | `null` (`UNVERIFIED`) | `SEARCH_OBSERVED` |
| `lenovo-devs/android_device_lenovo_tb-common` | `https://github.com/lenovo-devs/android_device_lenovo_tb-common` | Shared Lenovo tablet LineageOS configs | `UNVERIFIED` | `UNVERIFIED` | `null` (`UNVERIFIED`) | `SEARCH_OBSERVED` |
| `lenovo-devs/proprietary_vendor_lenovo` | `https://github.com/lenovo-devs/proprietary_vendor_lenovo` | Proprietary vendor blobs (do **not** redistribute; inspect provenance/licensing only) | `UNVERIFIED` | Proprietary / `UNVERIFIED` | `null` (`UNVERIFIED`) | `SEARCH_OBSERVED` |
| Lenovo official specs (search ref) | `lenovo.com` (via search result) | TB-X304L vs TB-X304F spec comparison | N/A | Reference only | N/A | `SEARCH_OBSERVED` |
| `nura.eco` wiki mirror | Secondary mirror surfaced by search | Reports `lenovo-tb-x304l` notes under `qcom-msm89x7` (Wi-Fi/touch/screen/battery reported working; audio partial; BT/camera/GPS/LTE not working/untested) | N/A | N/A | N/A | **`SECONDARY_MIRROR_UNVERIFIED`** |

> **Important honesty note on `nura.eco`:** Queries against `site:wiki.postmarketos.org` returned no indexed hits, while `nura.eco` appeared with postmarketOS-derived wiki text referencing `lenovo-tb-x304l` and `qcom-msm89x7`. Treat all `nura.eco` claims strictly as secondary, unverified leads until checked directly against `gitlab.postmarketos.org/postmarketOS/pmaports`, `codeberg.org/msm89x7-mainline/linux`, and the physical TB-X304L.

> **Important note on `msm89x7-mainline/linux`:** Search did **not** confirm an existing upstream `tb-x304l` `.dts` file inside `msm89x7-mainline/linux` (other MSM8917 boards like `msm8917-xiaomi-riva.dts` are documented in mainline/fork trees). Assume a minimal board DTS may need to be authored from verified `msm8917.dtsi` + TB-X304L downstream/hardware evidence in Phase 12 until the live repo tree is inspected.

## Lenovo TB-X304L vs. TB-X304F Differences

Never assume `TB-X304F` device trees, firmware blobs, modem partitions, or board configs are interchangeable with `TB-X304L`.

| Feature | Lenovo TB-X304L (LTE — our target) | Lenovo TB-X304F (Wi-Fi only) | Verification |
| --- | --- | --- | --- |
| SoC | Qualcomm Snapdragon 425 (**MSM8917**) | Qualcomm Snapdragon 425 (**APQ8017** — modem omitted/disabled) | Official spec reported; confirm physical unit in Phase 10 |
| Cellular Modem / LTE | Integrated LTE/3G/2G baseband | None | Official spec reported; LTE Linux support `UNTESTED` |
| SIM / Card Slot | Hybrid/dual slot (Nano-SIM + microSD, regional variants exist) | Dedicated microSD slot only | Official spec reported |
| Navigation | GPS + GLONASS/Beidou + A-GPS | No cellular A-GPS | Official spec reported |
| RAM | 2 GB LPDDR3 (reported; confirm exact `/proc/meminfo` bytes in Phase 10) | 2 GB LPDDR3 (reported) | `UNVERIFIED` on physical unit |
| Storage | 16 GB or 32 GB eMCP (reported; confirm exact size in Phase 10) | 16 GB or 32 GB eMCP (reported) | `UNVERIFIED` on physical unit |
| Display Panel | 10.1" IPS LCD, **1280 x 800** (16:10, ~350 nits reported) | 10.1" IPS LCD, **1280 x 800** (16:10, ~350 nits reported) | Spec reported; exact panel IC/revisions `UNVERIFIED` |
| Partitions / Firmware | Includes cellular/modem partitions and LTE firmware | Different/absent modem requirements | `UNVERIFIED` — compare only after Phase 10 dump |

### Search-Snippet Discrepancies Caught & Corrected

1. **Display resolution typo:** One search summary line printed `1280 x 1280` alongside `16:10` and `1280 x 800`. The Lenovo Tab 4 10 is **1280 x 800** (16:10), not 1280 x 1280. Exact timing/orientation still `UNVERIFIED` on hardware.
2. **USB controller error in search summary:** One MSM8917 summary snippet erroneously referenced `DWC3` (`usb_dwc3_qcom`). Primary Linux kernel DTS documentation confirms **MSM8916/MSM8917 uses the ChipIdea USB high-speed dual-role controller (`qcom,ci-hdrc` / `CONFIG_USB_CHIPIDEA` / `ci_hdrc_msm`)** at base address `0x078d9000` on MSM8916-family `.dtsi` (confirm exact MSM8917 register/IRQ/PHY/clock values in the actual `msm8917.dtsi` at build time!).
3. **Kernel naming mismatch:** The community downstream kernel repo is named `lenovo-devs/android_kernel_lenovo_msm8953`, even though it contains `tbx304` branches (`lineage-16.0-tbx304`, `lineage-17.1-tbx304`). Do **not** infer that TB-X304L uses an MSM8953 SoC or MSM8953 DTB.

## Subsystem Research Matrix (MSM8917 Family vs. TB-X304L Specifics)

| Subsystem | MSM8917 Family Upstream Status | TB-X304L Specific Evidence | Hardware Status |
| --- | --- | --- | --- |
| CPU (`aarch64`) | Quad-core Cortex-A53; supported in mainline/`msm89x7-mainline` | Reported MSM8917; confirm `/proc/cpuinfo` & `ro.board.platform` | `UNVERIFIED` |
| SoC DTS (`msm8917.dtsi`) | Exists in `arch/arm64/boot/dts/qcom/` in `msm89x7-mainline` / mainline kernel | No confirmed upstream `lenovo-tb-x304l` DTS observed in search | `UNVERIFIED` |
| Reserved memory map | Platform-dependent (`trustzone`, `modem`, `rmtfs`, `wcnss`, `fb`) | Must match physical TB-X304L memory map; **never guess** | `UNVERIFIED` (`null`) |
| PMIC & Regulators | `PM8937` SPMI family common with MSM8917/MSM8937 | Exact PMIC chip, regulator tree, voltages, and sequencing on TB-X304L unknown | `UNVERIFIED` (`null`) |
| Clocks (GCC), Pinctrl, GPIOs, IRQs | MSM8917 GCC/pinctrl drivers present in mainline/fork | Board-specific GPIO/IRQ wiring unknown | `UNVERIFIED` (`null`) |
| Storage (eMMC / microSD) | `sdhci-msm` working across MSM89x7 family | Exact eMMC size/vendor, microSD card-detect GPIO & power rail unknown | `UNVERIFIED` |
| USB (gadget / OTG) | ChipIdea `qcom,ci-hdrc` (`ci_hdrc_msm`) + ULPI PHY | Exact VBUS/ID/OTG/mux wiring on TB-X304L unknown | `UNVERIFIED` |
| UART Console | BLSP UART working on MSM89x7 family | Physical pads / test access on TB-X304L unknown | `UNVERIFIED` |
| Display (MDSS / MDP5 / DSI) | `msm` DRM/KMS works on MSM8917 family; panel-specific | Exact panel vendor/IC(s), DSI lane count, init sequence, timings, backlight IC unknown | `UNVERIFIED` (`null`) |
| GPU (Adreno 308) | Freedreno Mesa A3xx supports Adreno 308; community notes `FD_MESA_DEBUG=noblit,inorder` quirk package (`soc-qcom-msm89x7-adreno-a3xx-quirks`) for compositor stability | Not tested on TB-X304L; start with Slint software renderer per Architecture Contract | `UNVERIFIED` |
| Video Encode/Decode (VPU) | Reported limited/broken on MSM8917 mainline | Assume software decode only until proven | `UNVERIFIED` |
| Touchscreen | Board-specific I2C controller + IRQ/reset GPIOs | Controller IC, firmware, coordinates, orientation unknown | `UNVERIFIED` (`null`) |
| Wi-Fi / Bluetooth | `qcom_wcnss` (`WCN36xx`, e.g., WCN3620) working on family with device-specific firmware/NV & MAC setup | Exact WCN chip, firmware files, licensing, NV calibration & MAC injection unknown | `UNVERIFIED` |
| Audio / Codec / Speakers | Platform-dependent; secondary mirror notes partial on TB-X304L | Codec, routing, speaker amp, jack detect unknown | `UNVERIFIED` |
| Battery / Charger / Thermal | PM8937-family drivers exist; charger ICs vary by OEM | Fuel gauge / charger IC / thermistors unknown; **no unverified charger sequencing** | `UNVERIFIED` |
| LTE Modem | Complex QMI/rmtfs/firmware stack; last priority in Phase 13 | Secondary mirror lists not working/untested; modem firmware proprietary | `UNVERIFIED` |

## Exact Missing Evidence Before Phase 12 Packaging / Phase 13 Boot

1. **Direct Phase 10 read-only device dump** (sanitized) confirming `ro.product.model`, `ro.product.device`, `ro.board.platform`, `ro.build.display.id`, `ro.product.cpu.abilist`, `uname -a`, `/proc/cpuinfo`, `/proc/meminfo`, `/proc/partitions`, `/proc/cmdline`, `/proc/device-tree/model`, `/proc/device-tree/compatible`, `/proc/mounts`, partition symlinks, `/proc/bus/input/devices`, and fastboot `getvar` outputs (`product`, `unlocked`, `secure`, `max-download-size`, `partition-size:boot`, `partition-size:recovery`).
2. **Direct inspection of live Git commits** (on Linux/authorized host with Git access) to pin exact SHA-1 commit hashes and verify license files for:
   - `msm8916-mainline/lk2nd` (especially `Documentation/devices.md` and the `TB-X304x` DTS file!)
   - `codeberg.org/msm89x7-mainline/linux` (branch, `COPYING`, `msm8917.dtsi`, check for any Lenovo TB-X304 DTS)
   - `gitlab.postmarketos.org/postmarketOS/pmaports` (verify whether any `lenovo-tb-x304*` MR/aport exists)
   - `lenovo-devs/android_kernel_lenovo_msm8953` (`lineage-17.1-tbx304` / `lineage-16.0-tbx304` downstream panel/touch/regulator/DT bindings for reference only)
   - `SevenMaxs/android_device_lenovo_tb_x304l` and `HighwayStar/android_device_lenovo_TBX304-twrp` (check license status and partition notes)
3. **Verified stock `boot.img` metadata** (header version, page size, offsets, cmdline, DTB layout) from an authorized read-only acquisition or hash-verified stock firmware archive (e.g., Lenovo Rescue and Smart Assistant / matched official release).
4. **Local `twrp.img` verification:** `D:\tab\platform-tools-latest-windows\platform-tools\twrp.img` exists on disk, but its SHA-256 hash, origin, model compatibility, and boot header are `UNVERIFIED`.
5. **Physical hardware confirmation of LineageOS bootloop state and recovery path.**
