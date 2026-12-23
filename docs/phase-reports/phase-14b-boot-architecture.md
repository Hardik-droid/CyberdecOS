# Phase 14B — Native Debian 13 Boot Architecture Evaluation (`TB-X304L`)

- **Target:** Lenovo Tab 4 10 LTE (`TB-X304L`, `MSM8917-PMI8937`, `arm64` / `aarch64-linux-gnu`)
- **Worktree / Branch:** `d:\tab\CyberDeckOS-phase14` (`phase14-native-debian`)
- **Baseline Kernel/DTB Reference (read-only):** `d:\tab\CyberDeckOS\artifacts\p13e-b02` (`msm89x7-mainline/linux` @ `ff52314fba7f37c54a1d859572ead3784be6e241`, `Linux 7.1.3-cyberdeck-tbx304l-p13e`)
- **Pinned Debian Snapshot:** `trixie` `arm64` (`config/arm64-sources.lock.json`)
  - Base `20261220T204557Z`: `Packages.xz` `9,614,816` B, SHA-256 `5b9a010e6730e4019e90fcb81c92ad59f061955890d691b7d111637d3f8d3dab` (verified match)
  - Security `20261220T231429Z`: `Packages.xz` `333,116` B, SHA-256 `0f0e93aad6be0493820b55af9b9cbc14993f9f17b11f38ba6208fc0bab4ca78c` (verified match)
- **Safety Policy:** `allow_flash = false` — zero flashing, formatting, eMMC writes, Android partition repurposing, or physical tablet operations
- **Active Rolling Rollback Preserved:** `p13d-b01` (commit `922359b2773c`, run `51368373543`, artifact `cyberdeck-tbx304l-p13d-51368373543`, id `17677742955`)
- **Scope Exclusions:** Zero AI, GNOME, KDE, or Electron; zero fabricated hardware measurements; no changes outside this report

---

## Executive Recommendation

**Recommended Primary Architecture: Option C — Removable microSD (`mmcblk1`) `ext4` Root Filesystem with Tiny MSM8917 Initramfs `switch_root`.**

1. **Mathematical impossibility of Option A for a desktop (or even standard console):** Using real dependency closures from the pinned Debian 13 `trixie` `arm64` snapshot, a minimal `systemd`+`udev`+`dbus`+`apt` console is **`37.90 MiB` compressed `.deb` (`174.63 MiB` `Installed-Size`)** — already exceeding the **`37.00 MiB`** (`38,797,312` B) `boot.img` ramdisk window (`0x83600000`–`0x85B00000`) by `0.90 MiB`. Adding `cage` + `foot` + `pipewire` + `wireplumber` brings the closure to **`105.50 MiB` compressed `.deb` (`461.87 MiB` `Installed-Size`)** — **2.85×** the `37.00 MiB` ramdisk window and **1.65×** even the entire `64.00 MiB` boot partition.
2. **Primary culprit proven directly in Debian metadata:** `cage` (`0.2.0-2`) depends on `libwlroots-0.18` → `libegl1` → `libegl-mesa0` → `mesa-libgallium` → **`libllvm19`** (`117.59 MiB` installed) → **`libz3-4`** (`25.67 MiB` installed). Those Mesa/LLVM packages alone total **`176.80 MiB` installed (`37.05 MiB` `.deb`)**.
3. **Why Option C wins right now with zero kernel rebuild needed for initial bring-up:** In `p13e-b02/reports/kernel.config`, **`CONFIG_EXT4_FS=y`**, **`CONFIG_MMC=y`**, **`CONFIG_MMC_BLOCK=y`**, **`CONFIG_MMC_SDHCI=y`**, **`CONFIG_MMC_SDHCI_MSM=y`**, and **`CONFIG_MMC_CQHCI=y`** are **all already built-in (`=y`)**, and `/soc@0/mmc@7864900` (`mmc1`, microSD slot with `cd-gpios`, `bus-width=4`, `pm8937_l11`/`l12` regulators) is `status = "okay"` in the verified DTB. By contrast, **`# CONFIG_SQUASHFS is not set`** and **`CONFIG_OVERLAY_FS=m`** block Option B without rebuilding the kernel.
4. **Non-destructive safety:** Option C keeps internal eMMC (`mmcblk0`) **100% untouched** (never mounted read-write during bring-up), keeps the `boot.img` payload tiny (`~9.5–12 MiB` total, well under `64 MiB` and leaving `~34–36 MiB` inside the ramdisk window), and supports APT upgrades, persistent logs, and real `2 GiB` DDR page-cache reclaim instead of locking hundreds of MiB inside `tmpfs`.
5. **Secondary optional path (post-14C/14D):** Option B (microSD-hosted SquashFS `xz`/`zstd` + `tmpfs` OverlayFS) is viable *only* as an immutable/rescue image mode **after** enabling `CONFIG_SQUASHFS=y` (with `CONFIG_SQUASHFS_XZ=y` / `CONFIG_SQUASHFS_ZSTD=y`) and changing `CONFIG_OVERLAY_FS=m` → `=y`.

---

## 1. Evidence Boundary

Every number in this report is classified explicitly:

- **MEASURED (artifact/metadata):** Byte counts from `p13e-b02/manifest.json`, `p13e-b02/reports/bootimg-verify.json`, `p13e-b02/reports/memory-map-audit.txt`, `p13e-b02/reports/kernel.config`, `p13e-b02/reports/msm8917-lenovo-tbx304l-cyberdeck.dts`, and exact `Size` / `Installed-Size` sums parsed directly from the SHA-256-verified Debian 13 `trixie` `arm64` `Packages.xz` snapshots.
- **ESTIMATED:** SquashFS compression ratios (`xz`/`zstd`), stripped-tree reductions, extra bootloader/TZ DDR carveouts above DTB nodes, and runtime RSS projections. Always labeled **`ESTIMATED`**.
- **UNVERIFIED (hardware pending):** Physical `/proc/meminfo` `MemTotal`, actual `mmcblk1` microSD card-detect/regulator/speed behavior under `Linux 7.1.3`, exact TB-X304L panel/touch runtime behavior, and physical `boot` partition size (nominal `64 MiB` = `67,108,864` B enforced by `android_bootimg.py`).

---

## 2. Measured `p13e-b02` Baseline & TB-X304L Memory Map

### 2.1 Verified Boot Image & Kernel Sizes (`p13e-b02`)

| Component | Exact Bytes | MiB | Notes |
| --- | ---: | ---: | --- |
| Boot partition limit (`android_bootimg.py`) | `67,108,864` | `64.00` | Nominal; confirm via fastboot `getvar` before any persistent write |
| Boot image header + padding (v0, page `2048`) | `2,048` | `0.002` | `header_version = 0`, `page_size = 2048` |
| `Image.gz` (compressed ARM64 kernel) | `8,464,434` | `8.07` | Gzip-compressed `Linux 7.1.3-cyberdeck-tbx304l-p13e` |
| `msm8917-lenovo-tbx304l-cyberdeck.dtb` | `50,758` | `0.048` | `49.57 KiB`, appended at offset `8,464,434` |
| `Image.gz-dtb` (combined kernel+DTB) | `8,515,192` | `8.12` | `8.52 MB` decimal (`8.12 MiB` binary) |
| Uncompressed ARM64 `Image` (`raw_image_bytes`) | `20,387,848` | `19.44` | `text_offset = 0x0`, `flags = 0xa` |
| ARM64 header `image_size` (`effective_image_size_bytes`) | `20,840,448` | `19.88` | Required contiguous runtime footprint |
| `diag-initramfs.cpio.gz` (`busybox-static` diag) | `1,028,258` | `0.98` | Current RAM-only diagnostic payload |
| Total `cyberdeck-diag-tbx304l-p13e.img` | `9,547,776` | `9.11` | `within_64mib_limit = true` (`54.89 MiB` unused in 64 MiB partition) |

### 2.2 Physical Placement, Ramdisk Window & Reserved-Memory Map

Verified from `p13e-b02/reports/bootimg-verify.json`, `p13e-b02/reports/memory-map-audit.txt`, `scripts/linux/android_bootimg.py`, and `docs/phase-reports/phase-13c-boot-compatibility.md`:

| Region | Start | End (excl.) | Size (Bytes) | Size (MiB) | Source / Status |
| --- | --- | --- | ---: | ---: | --- |
| Kernel (`Image`, `lk2nd` aligned) | `0x80000000` | `0x813E0000` | `20,840,448` | `19.88` | Effective `image_size` (`text_offset=0`) |
| Kernel (stock `aboot` `+512 KiB` shift) | `0x80080000` | `0x81460000` | `20,840,448` | `19.88` | Worst-case shift; `31.62 MiB` clear to `tags_addr` |
| Gap: kernel end → `tags_addr` | `0x813E0000` | `0x83400000` | `33,685,504` | `32.12` | Safe decompression / BSS clearance |
| `tags_addr` / DTB (`lk2nd` forced) | `0x83400000` | `0x83500000` | `1,048,576` | `1.00` | Holds `50,758` B DTB |
| **Max Ramdisk Window (`ramdisk_addr` → `qseecom`)** | **`0x83600000`** | **`0x85B00000`** | **`38,797,312`** | **`37.00`** | **Hard upper bound before `qseecom_mem`!** |
| `p13e-b02` diag ramdisk | `0x83600000` | `0x836FB0A2` | `1,028,258` | `0.98` | Remaining headroom: **`37,769,054` B (`36.02 MiB`)** |
| `qseecom@85b00000` (`no-map`) | `0x85B00000` | `0x86300000` | `8,388,608` | `8.00` | Fixed DT reserved |
| `smem@86300000` (`no-map`) | `0x86300000` | `0x86400000` | `1,048,576` | `1.00` | Fixed DT reserved (`qcom,smem`) |
| `reserved@86400000` (`no-map`) | `0x86400000` | `0x86800000` | `4,194,304` | `4.00` | Fixed DT reserved |
| `subsystem_alloc_pool` (dynamic range) | `0x86800000` | `0x8E800000` | `134,217,728` | `128.00` | Alloc window; enabled sub-nodes below |
| ↳ `adsp` (`status = "okay"`, `no-map`) | dynamic | — | `17,825,792` | `17.00` | Allocated inside `0x86800000..0x8E800000` |
| ↳ `wcnss` (`status = "okay"`, `no-map`) | dynamic | — | `7,340,032` | `7.00` | Allocated inside `0x86800000..0x8E800000` |
| ↳ `gps` (`disabled`) | dynamic | — | `2,097,152` | `2.00` | Disabled in current DTB |
| ↳ `mba` (`disabled`) | dynamic | — | `1,048,576` | `1.00` | Disabled in current DTB |
| ↳ `venus` (`disabled`) | dynamic | — | `4,194,304` | `4.00` | Disabled in current DTB |
| `ramoops@8ee00000` (`no-map`) | `0x8EE00000` | `0x8EE80000` | `524,288` | `0.50` | Persistent pstore (`0x74000` buffers used) |
| `lk2nd_mem` | `0x8F600000` | `0x8F900000` | `3,145,728` | `3.00` | Guarded in `android_bootimg.py` (overlaps Android `venus_region` `0x8F800000..0x90000000` — harmless while Venus disabled) |
| `framebuffer@90001000` (`no-map`) | `0x90001000` | `0x902EF000` | `3,072,000` | `2.93` | Exact `800 × 1280 × 3` bytes (`r8g8b8`) |
| `android_splash_region` | `0x90000000` | `0x91400000` | `20,971,520` | `20.00` | Guarded in `android_bootimg.py` (covers `framebuffer@90001000`) |
| `rmtfs@92100000` (`no-map`) | `0x92100000` | `0x92280000` | `1,572,864` | `1.50` | Fixed DT reserved (`qcom,rmtfs-mem`) |

**Key DTB reserved-memory totals (MEASURED from compiled `p13e-b02` DTB):**
- Fixed `no-map` regions (`qseecom` + `smem` + `reserved` + `ramoops` + `framebuffer` + `rmtfs`): **`18,800,640` B (`17.93 MiB`)**
- Enabled dynamic `no-map` allocations (`adsp` + `wcnss`): **`25,165,824` B (`24.00 MiB`)**
- **Combined active DTB `no-map` reservations:** **`43,966,464` B (`41.93 MiB`)** (disabled dynamic nodes add `7.00 MiB` if later enabled)
- *Note:* `lk2nd_mem` (`3.00 MiB`) and Android firmware carveouts (`TZ`, `modem`, `splash` region difference) may further reduce usable DRAM; `docs/phase-reports/phase-13c-boot-compatibility.md` notes stock Android reserved `modem` (`0x86800000..0x8B800000`), `adsp_fw`, `wcnss_fw`, `venus`, and `splash`.

---

## 3. Actual Debian 13 `trixie` `arm64` Package Sizes (MEASURED)

All figures below were parsed directly from the pinned `Packages.xz` files (`68,195` base + `2,661` security = `68,407` merged unique packages, `2,449` security overrides) with SHA-256 matching `config/arm64-sources.lock.json`.

### 3.1 Individual Package Sizes

| Package | Version | `.deb` `Size` (B) | `.deb` (MiB) | `Installed-Size` (KiB) | `Installed-Size` (MiB) |
| --- | --- | ---: | ---: | ---: | ---: |
| `systemd` | `257.13-1~deb13u1` | `2,921,364` | `2.79` | `13,327` | `13.01` |
| `systemd-sysv` | `257.13-1~deb13u1` | `64,880` | `0.06` | `97` | `0.09` |
| `udev` | `257.13-1~deb13u1` | `1,397,196` | `1.33` | `10,669` | `10.42` |
| `dbus` | `1.16.6-0+deb13u1` | `73,368` | `0.07` | `171` | `0.17` |
| `dbus-user-session` | `1.16.6-0+deb13u1` | `54,984` | `0.05` | `87` | `0.08` |
| `cage` | `0.2.0-2` | `19,892` | `0.02` | `80` | `0.08` |
| `libwlroots-0.18` | `0.18.2-3` | `346,976` | `0.33` | `1,245` | `1.22` |
| `xwayland` | `2:24.1.6-1` | `823,116` | `0.78` | `2,512` | `2.45` |
| `foot` | `1.21.0-2` | `283,912` | `0.27` | `766` | `0.75` |
| `libinput10` | `1.28.1-1+deb13u1` | `129,616` | `0.12` | `427` | `0.42` |
| `libdrm2` | `2.4.124-2` | `38,304` | `0.04` | `168` | `0.16` |
| `libpixman-1-0` | `0.44.0-3` | `168,440` | `0.16` | `667` | `0.65` |
| `libseat1` | `0.9.1-1` | `26,500` | `0.03` | `83` | `0.08` |
| `seatd` | `0.9.1-1` | `26,340` | `0.03` | `172` | `0.17` |
| `libwayland-client0` | `1.23.1-3` | `26,140` | `0.02` | `86` | `0.08` |
| `libwayland-server0` | `1.23.1-3` | `33,656` | `0.03` | `152` | `0.15` |
| `libxkbcommon0` | `1.7.0-2` | `106,024` | `0.10` | `345` | `0.34` |
| `libegl-mesa0` | `25.0.7-2+deb13u1` | `120,960` | `0.12` | `438` | `0.43` |
| `libgbm1` | `25.0.7-2+deb13u1` | `44,144` | `0.04` | `184` | `0.18` |
| `libgles2` | `1.7.0-1+b2` | `18,036` | `0.02` | `230` | `0.22` |
| `libgl1-mesa-dri` | `25.0.7-2+deb13u1` | `45,852` | `0.04` | `307` | `0.30` |
| **`mesa-libgallium`** | `25.0.7-2+deb13u1` | **`8,032,536`** | **`7.66`** | **`34,238`** | **`33.44`** |
| **`libllvm19`** | `1:19.1.7-3+b1` | **`23,285,344`** | **`22.21`** | **`120,416`** | **`117.59`** |
| **`libz3-4`** | `4.13.3-1` | **`7,506,868`** | **`7.16`** | **`26,286`** | **`25.67`** |
| `mesa-vulkan-drivers` | `25.0.7-2+deb13u1` | `11,373,712` | `10.85` | `71,444` | `69.77` |
| `libvulkan1` | `1.4.309.0-1` | `126,808` | `0.12` | `611` | `0.60` |
| `fonts-dejavu-core` | `2.37-8` | `840,460` | `0.80` | `2,292` | `2.24` |
| `pipewire` | `1.4.2-1` | `117,876` | `0.11` | `136` | `0.13` |
| `wireplumber` | `0.5.8-2` | `105,900` | `0.10` | `730` | `0.71` |
| `libc6` | `2.41-12+deb13u6` | `2,480,848` | `2.37` | `23,836` | `23.28` |
| `coreutils` | `9.7-3` | `2,948,764` | `2.81` | `21,046` | `20.55` |
| `util-linux` | `2.41.5-0+deb13u1` | `1,199,468` | `1.14` | `7,402` | `7.23` |
| `apt` | `3.0.4` | `1,362,704` | `1.30` | `4,913` | `4.80` |
| `dpkg` | `1.22.22` | `1,521,436` | `1.45` | `6,906` | `6.74` |
| `kmod` | `34.2-2` | `90,272` | `0.09` | `279` | `0.27` |
| `e2fsprogs` | `1.47.2-3+b12` | `565,128` | `0.54` | `2,125` | `2.08` |
| `busybox-static` | `1:1.37.0-6+b9` | `847,552` | `0.81` | `2,018` | `1.97` |
| `squashfs-tools` | `1:4.6.1-1+b1` | `182,892` | `0.17` | `578` | `0.56` |
| `iproute2` | `6.15.0-1` | `1,049,804` | `1.00` | `4,208` | `4.11` |
| `wpasupplicant` | `2:2.10-24+deb13u2` | `1,312,480` | `1.25` | `3,915` | `3.82` |
| `iw` | `6.9-1+b1` | `102,332` | `0.10` | `353` | `0.34` |
| `bluez` | `5.82-1.1` | `1,279,600` | `1.22` | `5,566` | `5.44` |
| `alsa-utils` | `1.2.14-1` | `1,120,348` | `1.07` | `3,473` | `3.39` |
| `network-manager` | `1.52.1-1` | `2,049,960` | `1.95` | `8,584` | `8.38` |
| `openssh-client` | `1:10.0p1-7+deb13u2` | `926,384` | `0.88` | `5,322` | `5.20` |
| `dropbear` | `2025.89-1~deb13u2` | `45,432` | `0.04` | `79` | `0.08` |

*Note on `swrast` / software rendering in Debian 13 `trixie`:* Classic standalone `swrast` is shipped inside `mesa-libgallium` (`llvmpipe`/`softpipe`), which hard-depends on `libllvm19` (`117.59 MiB` installed). `pixman` (`libpixman-1-0`, `0.65 MiB`) is tiny, **but** Debian's packaged `libwlroots-0.18` hard-depends on `libegl1` + `libgbm1` + `libgles2` + `libvulkan1`, and `cage` hard-depends on `xwayland`, unconditionally pulling in `mesa-libgallium` + `libllvm19` + `libz3-4`.

### 3.2 Transitive Dependency Closures (`Pre-Depends` + `Depends`, Zero Recommends)

Providers selected for virtual packages: `debconf-2.0→debconf`, `default-dbus-session-bus/dbus-session-bus→dbus-user-session`, `default-dbus-system-bus/dbus-system-bus→dbus`, `default-logind→systemd-sysv`, `logind→libpam-systemd`, `awk→mawk`, `init→systemd-sysv`.

| Profile Set | Packages | `.deb` Total (Bytes) | `.deb` (MiB) | `Installed-Size` (KiB) | `Installed-Size` (MiB) | Fits `37.00 MiB` Ramdisk? | Fits `64.00 MiB` Boot Part? |
| --- | ---: | ---: | ---: | ---: | ---: | :---: | :---: |
| `A0` Essential-only (no `systemd`/`udev`/`dbus`/`apt`) | `59` | `24,521,740` | `23.39` | `117,009` | `114.27` | Yes (compressed), **NO** desktop/init | Yes (bare Essential only) |
| `Priority: required` only | `78` | `31,494,100` | `30.04` | `141,549` | `138.23` | Marginal (no `udev`/`dbus`/`apt`) | Yes |
| `A1` Minimal Console (`required`+`systemd-sysv`+`udev`+`dbus`+`kmod`+`e2fsprogs`+`apt`+`dpkg`) | `98` | `39,739,972` | **`37.90`** | `178,818` | **`174.63`** | **NO (`+0.90 MiB` over)** | Yes (raw `.deb` only; unpacked 175 MiB) |
| `A2` Console + `iproute2` + `kbd` + `ca-certificates` | `114` | `43,850,528` | `41.82` | `193,719` | `189.18` | **NO (`+4.82 MiB` over)** | Yes (`.deb` only) |
| `B1` `systemd`+`systemd-sysv`+`udev`+`dbus`+`libpam-systemd` (isolated) | `57` | `19,080,780` | `18.20` | `89,986` | `87.88` | Only without base/GUI | — |
| `cage` alone (transitive closure) | `124` | `63,475,940` | **`60.54`** | `276,436` | **`269.96`** | **NO (`1.64×`)** | **NO** (with `8.12 MiB` kernel = `68.66 MiB`) |
| `foot` alone (transitive closure) | `34` | `10,984,736` | `10.48` | `55,657` | `54.35` | Alone yes | — |
| `A3` Desktop (`A1` + `cage` + `foot` + `dbus-user-session` + `fonts-dejavu-core` + `libinput10` + `libdrm2` + `libgl1-mesa-dri` + `libpixman-1-0` + `libpam-systemd`) | `208` | `97,800,924` | **`93.27`** | `424,399` | **`414.45`** | **NO (`2.52×`)** | **NO (`1.46×`)** |
| `A4` Desktop + `pipewire` + `wireplumber` | `256` | `110,626,148` | **`105.50`** | `472,957` | **`461.87`** | **NO (`2.85×`)** | **NO (`1.65×`)** |
| `A5` Desktop + `pipewire` + `wireplumber` + `wpasupplicant` + `iw` + `bluez` + `alsa-utils` + `network-manager` | `292` | `123,045,792` | **`117.35`** | `517,356` | **`505.23`** | **NO (`3.17×`)** | **NO (`1.83×`)** |
| `A4` *hypothetical* minus `libllvm19`/`libz3-4`/`mesa-libgallium`/`libdrm-amdgpu1` (requires custom non-Mesa wlroots!) | `252` | `71,779,572` | **`68.45`** | `291,916` | **`285.07`** | **NO (`1.85×`)** | **NO (`1.07×`)** |

**Delta breakdown (MEASURED):**
- GUI delta (`A3 - A1`): `+110` packages, **`+55.37 MiB`** `.deb`, **`+239.83 MiB`** installed.
- PipeWire + WirePlumber delta (`A4 - A3`): `+48` packages, **`+12.23 MiB`** `.deb`, **`+47.42 MiB`** installed.
- Removing `libgl1-mesa-dri` from the seed list saves **0 bytes** in `A3` because `libwlroots-0.18` → `libegl1` → `libegl-mesa0` → `mesa-libgallium` → `libllvm19` → `libz3-4` pulls the exact same stack regardless (`208` pkgs, `93.27 MiB` `.deb`, `414.45 MiB` installed).
- *Additional items NOT included above (ESTIMATED extra disk):* `cyberdeck-daemon`/`cyberdeck-ctl`/`cyberdeck-shell` binaries (`~5–15 MiB` ESTIMATED), kernel modules for `wcn36xx`/`btqcomsmd`/`snd_soc_*` (`~15–40 MiB` ESTIMATED), proprietary device firmware blobs for Wi-Fi/BT/ADSP/GPU (`~10–30 MiB` ESTIMATED), APT index cache (`~30–60 MiB` if retained), systemd journal & logs (`~10–50 MiB` bounded).

---

## 4. Formal Proof: Why a Debian Desktop Cannot Fit Inside `boot.img`

1. **Physical ramdisk ceiling:** `lk2nd` forces `ramdisk_addr = 0x83600000`, and `qseecom@85b00000` (`no-map`) begins at `0x85B00000`:
   $$0\text{x}85\text{B}00000 - 0\text{x}83600000 = 0\text{x}02500000 = 38{,}797{,}312\text{ B} = \mathbf{37.00\text{ MiB}}.$$
   Writing any ramdisk larger than `37.00 MiB` at `0x83600000` directly collides with TrustZone/QSEECOM `no-map` memory (guaranteed boot crash or bootloader rejection).
2. **Even the compressed Debian desktop exceeds both ceilings:**
   - `A3` (minimal desktop, no PipeWire, no CyberDeck shell, no firmware): `93.27 MiB` `.deb` compressed = **`2.52×`** the `37.00 MiB` ramdisk window (`+56.27 MiB` over).
   - `A4` (desktop + PipeWire + WirePlumber): `105.50 MiB` `.deb` compressed = **`2.85×`** the `37.00 MiB` ramdisk window (`+68.50 MiB` over).
   - Even **without** `libllvm19`/`libz3-4`/`mesa-libgallium` (impossible with stock Debian `cage`), `A4` is still `68.45 MiB` `.deb` (`1.85×` the ramdisk window).
   - Even **ignoring** `qseecom_mem` completely, the `64.00 MiB` boot partition minus `2,048` B header minus `8,515,192` B `Image.gz-dtb` leaves only **`58.59 MB` (`55.88 MiB`)** — still smaller than `cage` alone (`60.54 MiB` `.deb`), `A3` (`93.27 MiB`), or `A4` (`105.50 MiB`).
3. **Aggressive `cpio.xz` compression cannot save it:** Even assuming an optimistic `ESTIMATED` `~28–32%` compression ratio over `Installed-Size` (better than `.deb` `xz` because of cross-file deduplication in a single archive), `A4` (`461.87 MiB` installed) would still be **`~129–148 MiB` (`ESTIMATED`)** — **`3.5×–4.0×`** the `37.00 MiB` window.
4. **Decompression double-buffer penalty:** Linux unpacks an initramfs `cpio.*` from `ramdisk_addr` into `rootfs` (`tmpfs`) **before** freeing the compressed initrd pages. For `A4`, peak boot RAM would be `~105.5–148 MiB` (compressed archive) + `~461.9 MiB` (unpacked files) = **`~567–610 MiB`** just to hold the static filesystem in RAM — consuming ~30% of the entire `2 GiB` DDR *before* `systemd`, `cage`, `cyberdeck-shell`, or any user application starts!

---

## 5. Kernel / DTB Compatibility Audit (`p13e-b02/reports/kernel.config`)

Audited directly from `d:\tab\CyberDeckOS\artifacts\p13e-b02\reports\kernel.config` (`7,156` lines) and `p13e-b02/reports/msm8917-lenovo-tbx304l-cyberdeck.dts`:

| Subsystem / Symbol | `p13e-b02` State | Needed For | Finding / Action |
| --- | --- | --- | --- |
| `CONFIG_EXT4_FS` (+ `POSIX_ACL`, `SECURITY`) | **`=y`** | Option C (`mmcblk1` rootfs) | **Ready.** `JBD2=y`, `CRC32=y` also built-in. |
| `CONFIG_MMC`, `CONFIG_MMC_BLOCK`, `CONFIG_MMC_SDHCI`, `CONFIG_MMC_SDHCI_MSM`, `CONFIG_MMC_CQHCI` | **`=y`** | Option C (`mmc1` microSD) | **Ready.** DT `mmc@7864900` (`mmc1`) is `status="okay"`, `bus-width=4`, `cd-gpios=<0x38 0x43 0x00>`, `vmmc=pm8937_l11` (`2.95V`), `vqmmc=pm8937_l12` (`2.95V`). Note: check whether UHS-I voltage switch (`1.8V`) works cleanly on hardware. |
| `CONFIG_VFAT_FS`, `CONFIG_FAT_FS` | **`=y`** | Optional `/boot` FAT read | Ready (not required for raw `ext4` microSD). |
| `CONFIG_TMPFS` (+ `POSIX_ACL`, `XATTR`), `CONFIG_DEVTMPFS`, `CONFIG_DEVTMPFS_MOUNT` | **`=y`** | All options | Ready (`systemd` + initramfs). |
| `CONFIG_BLK_DEV_LOOP` (`MIN_COUNT=8`) | **`=y`** | Option B (SquashFS image file) | Ready. |
| **`CONFIG_SQUASHFS`** | **`# not set`** | **Option B** | **MISSING.** Must enable `CONFIG_SQUASHFS=y`, `CONFIG_SQUASHFS_XZ=y` and/or `CONFIG_SQUASHFS_ZSTD=y` (and `CONFIG_SQUASHFS_FILE_DIRECT` or cache tuned) to use SquashFS. |
| **`CONFIG_OVERLAY_FS`** | **`=m`** | **Option B** | **MODULE (not `=y`).** Initramfs cannot mount `overlay` without either switching to `=y` or shipping `overlay.ko` in the initramfs. |
| `CONFIG_BLK_DEV_INITRD`, `CONFIG_RD_GZIP/BZIP2/LZMA/XZ/LZO/LZ4/ZSTD` | **`=y`** | All options | Ready. `XZ_DEC=y`, `XZ_DEC_ARM64=y`, `XZ_DEC_BCJ=y`, `ZSTD_DECOMPRESS=y`, `LZ4_DECOMPRESS=y`, `ZLIB_INFLATE=y`. |
| `CONFIG_CGROUPS`, `MEMCG`, `CGROUP_SCHED`, `CGROUP_PIDS`, `CGROUP_DEVICE`, `CGROUP_BPF`, `NAMESPACES`, `PID_NS`, `NET_NS`, `IPC_NS`, `UTS_NS`, `USER_NS`, `SECCOMP`, `FHANDLE`, `EPOLL`, `SIGNALFD`, `TIMERFD`, `INOTIFY_USER`, `FANOTIFY`, `AUTOFS_FS`, `BINFMT_ELF`, `BINFMT_SCRIPT`, `UNIX`, `INET`, `IPV6` | **`=y`** | `systemd` PID 1 | **Ready.** |
| **`CONFIG_PSI`** | **`# not set`** | Optional `systemd-oomd` | Missing (non-blocking for boot; nice-to-have in 14G). |
| `CONFIG_DRM_MSM`, `DRM_MSM_MDP5`, `DRM_MSM_DSI`, `DRM_MSM_DSI_28NM_PHY`, `DRM_SIMPLEDRM`, `DRM_FBDEV_EMULATION` | **`=y`** | Phase 14D Display | **Ready.** All 3 `TB-X304x` panel drivers `=y` (`NT35521S_BOE` matches DT). |
| `CONFIG_BACKLIGHT_QCOM_WLED` | **`=y`** | Phase 14D Backlight | **Ready.** DT `pmi8950-wled` `status="okay"`. |
| `CONFIG_TOUCHSCREEN_GOODIX`, `CONFIG_INPUT_EVDEV` | **`=y`** | Phase 14C Touch | **Ready.** DT `goodix,gt911` @ `i2c@78b7000/touchscreen@5d`, **`800×1280` portrait with `touchscreen-inverted-x` & `touchscreen-inverted-y`!** |
| `CONFIG_WCN36XX`, `CONFIG_QCOM_WCNSS_PIL`, `CONFIG_QCOM_WCNSS_CTRL`, `CONFIG_BT_QCOMSMD` | **`=m`** | Phase 14F Wi-Fi/BT | Modules (need matching `.ko` tree on rootfs + local firmware blobs). `CFG80211=y`, `MAC80211=y`, `BT=y`, `RFKILL=y`. |
| **`CONFIG_QCOM_Q6V5_ADSP`** / `CONFIG_QCOM_Q6V5_PAS` | **`# not set`** | **Phase 14F Audio** | **MISSING.** DT defines `qcom,msm8916-qdsp6-sndcard` and `adsp` reserved-memory (`17 MiB`, `status="okay"`), while `SND_SOC_QDSP6*`, `QCOM_APR`, `SND_SOC_MSM8916_WCD_*`, `SND_SOC_AW8738` are `=m`. Must audit whether `QCOM_Q6V5_ADSP`/`PAS` is required for `q6dsp` audio on MSM8917 in 14F. |
| **`CONFIG_BATTERY_PMI8994_FG`** | **`# not set`** | **Phase 14G Battery** | **MISSING.** `CONFIG_CHARGER_QCOM_SMBCHG=y` covers charger/VBUS, not fuel-gauge SoC% readout. |
| **`CONFIG_ZRAM`** | **`# not set`** | **Phase 14G RAM opt.** | **MISSING.** `CONFIG_SWAP=y` is set; enabling `CONFIG_ZRAM=y` (+ `ZSMALLOC`) is strongly recommended on `2 GiB` DDR for desktop headroom. |
| **`CONFIG_SUSPEND` / `CONFIG_HIBERNATION`** | **`# not set`** | **Phase 14G Power** | **MISSING.** Suspend-to-RAM unavailable until enabled and validated on hardware. |
| `CONFIG_QCOM_TSENS`, `CONFIG_QCOM_SPMI_TEMP_ALARM`, `CONFIG_CPU_FREQ`, `CONFIG_ARM_QCOM_CPUFREQ_NVMEM`, `CONFIG_CPU_FREQ_DEFAULT_GOV_SCHEDUTIL` | **`=y`** | Phase 14G Thermal/Perf | **Ready.** |
| **`CONFIG_NF_TABLES`** | **`# not set`** | Optional firewall | Legacy `xtables=m` present; enable only if `nftables` firewalling is added later. |
| `CONFIG_EXFAT_FS` | **`# not set`** | Optional SD compat | Not needed for `ext4` rootfs. |

---

## 6. Quantitative Comparison of All 3 Native Boot Architectures

| Criterion | Option A: RAM-Resident `cpio.gz`/`cpio.xz` | Option B: SquashFS (`xz`/`zstd`) + `tmpfs` OverlayFS | Option C: microSD (`mmcblk1`) `ext4` + Tiny `switch_root` Initramfs (**RECOMMENDED**) |
| --- | --- | --- | --- |
| **Initramfs / `boot.img` size** | Console `A1`: `~37.9 MiB` `.deb` (**exceeds `37 MiB`!**)<br>Desktop `A4`: `~105.5 MiB` `.deb` (**2.85× over!**) | Tiny `~1–3 MiB` initramfs (if SquashFS on microSD). **Fails** if SquashFS inside `boot.img` (`A4` est. `139–208 MiB` SquashFS!) | Tiny `~1–3 MiB` initramfs (`busybox-static` + optional `e2fsck`); total `boot.img` **`~9.5–12 MiB`** (`~34–35 MiB` ramdisk headroom left!) |
| **Decompression / Copy Buffers in RAM** | Double-buffered at boot: compressed archive + full unpacked `tmpfs` (`A4`: **`~567 MiB`** peak static RAM!) | Kernel block decompression cache only (`xz` dict typically `128 KiB–1 MiB`, `zstd` window `~128 KiB–1 MiB`); page cache reclaimable under pressure | **Zero** rootfs decompression buffer! Only `Image.gz` (`8.07 MiB` → `19.88 MiB`) + tiny `~1–3 MiB` initramfs (freed after `switch_root`). |
| **On-media Rootfs Footprint (`A4` + PW)** | N/A (RAM only) | `xz`: **`~139–162 MiB`** (`ESTIMATED`, 30–35% of `461.87 MiB`)<br>`zstd`: **`~176–208 MiB`** (`ESTIMATED`, 38–45% of `461.87 MiB`) | **`461.87 MiB`** packages (`MEASURED`) + modules/fw/shell/overhead ≈ **`~650–800 MiB`** (`ESTIMATED`); trivial on `8–64 GiB` microSD |
| **Persistence & `apt upgrade`** | **None** — wiped every reboot | Ephemeral `tmpfs` upperdir (RAM-limited; lost on reboot unless separate writable ext4 partition added) | **Full native persistence**, working `apt`/`dpkg`, persistent logs & user data |
| **Internal eMMC (`mmcblk0`) Risk** | Zero | Zero (when loaded from microSD) | **Zero** — initramfs mounts only UUID/LABEL-matched `mmcblk1p*`, never touches `mmcblk0` |
| **Kernel Config Changes Required** | None (fails size constraint instead) | **Blocked:** requires `CONFIG_SQUASHFS=y` (+ `XZ`/`ZSTD`) and `CONFIG_OVERLAY_FS=y` (currently `=m`) | **None** — `EXT4_FS=y`, `MMC_SDHCI_MSM=y`, `MMC_BLOCK=y` already built-in in `p13e-b02`! |
| **Physical Hardware Dependencies** | None beyond `boot.img` | microSD slot (`mmc1`) + kernel rebuild | microSD slot (`mmc1`) — already `status="okay"` in DTB |
| **Best Role** | **Diagnostic bring-up only** (`p13e-b02` @ `0.98 MiB`) | Optional future immutable/rescue fallback | **Primary Phase 14 native Debian 13 OS boot path** |

---

## 7. Runtime RAM Budget Inside `2 GiB` DDR

> **Honesty notice:** Actual `MemTotal` on the physical `TB-X304L` is **`UNVERIFIED`** until read from `/proc/meminfo` on hardware. Below is the exact known-region subtraction plus clearly marked **`ESTIMATED`** runtime allocations.

| Budget Item | Size (MiB) | Basis |
| --- | ---: | --- |
| Nominal LPDDR3 | `2,048.00` | Reported hardware spec (`0x80000000`+`0x40000000`, `0xC0000000`+`0x40000000`) |
| Active DTB `no-map` reserved (`fixed` + `adsp` + `wcnss`) | `-41.93` | **MEASURED** from compiled `p13e-b02` DTB (`43,966,464` B) |
| Kernel ARM64 `image_size` | `-19.88` | **MEASURED** from `p13e-b02` ARM64 header (`20,840,448` B) |
| Extra firmware/TZ/LK/slab/page-tables carveout | `-64` to `-128` | **`ESTIMATED`** (must confirm via `/proc/meminfo` on hardware) |
| **Usable RAM before userspace** | **`~1,858` to `1,922`** | **`ESTIMATED`** upper bound (before `MemTotal` verification) |
| `systemd` + `journald` + `udev` + `dbus` + `logind` | `~45–70` | **`ESTIMATED`** RSS (lean Debian 13 console) |
| `cage` (`wlroots-0.18`, software/DRM) + `Xwayland` (on-demand) + seat | `~40–90` | **`ESTIMATED`** RSS |
| `cyberdeck-shell` (Rust + Slint, software renderer) + `cyberdeck-daemon` | `~40–80` | **`ESTIMATED`** (matches playbook optimization goal, unmeasured on ARM64) |
| `pipewire` + `wireplumber` (idle) | `~15–30` | **`ESTIMATED`** RSS |
| `foot` terminal (1 open window) | `~15–30` | **`ESTIMATED`** RSS |
| **Option C total active desktop RSS** | **`~155–300`** | **`ESTIMATED`** → **`~1,558–1,767 MiB`** free for apps & reclaimable page cache! |
| **Option A (if it could fit!) static `tmpfs` penalty** | **`+461.87`** (or **`+567`** peak) | **MEASURED** `A4` `Installed-Size` — cuts free RAM by ~30% permanently! |
| **Option B `tmpfs` OverlayFS upperdir** | **`+64–256`** cap | **`ESTIMATED`** (must cap via `size=` mount option to prevent OOM on upgrades/logs) |

*Note:* The `CYBERDECK_PLAYBOOK.md` Phase 09 optimization goals (console idle `< 200 MiB`, desktop idle `< 350 MiB`, shell RSS `< 80 MiB`) are realistic targets **only** under Option C (or Option B with bounded `tmpfs` upperdir), **not** Option A. Enabling `CONFIG_ZRAM=y` (e.g., `512 MiB` zstd-compressed swap) in Phase 14G will further protect `2 GiB` DDR under browser/dev/emulator bursts.

---

## 8. Recommended Safe Non-Destructive Boot Path (Option C)

```text
Existing stock aboot / optional lk2nd (NEVER modified; allow_flash = false)
    └─> boot.img (≤ 12 MiB total; ramdisk ≤ 3 MiB << 37 MiB limit)
          ├─ Image.gz-dtb (p13e-b02 compatible, 8.12 MiB)
          └─ tiny initramfs.cpio.gz (~1–3 MiB, busybox-static + switch_root)
                1. Mount /proc, /sys, /dev, /run (NO writes to mmcblk0!)
                2. Wait bounded timeout (e.g. 10s) for /dev/mmcblk1p1 (or UUID=cyberdeck-root)
                3. NEVER scan/mount internal eMMC (/dev/mmcblk0*) read-write
                4. Verify rootfs marker file (/etc/cyberdeck-target == tablet-tbx304l)
                5. Mount /dev/mmcblk1p1 ro (or rw after optional e2fsck -p) at /newroot
                6. exec switch_root /newroot /sbin/init  (Debian 13 systemd PID 1)
                7. On missing/bad SD card: stay in RAM-only console / emit error & halt safely
```

**Fail-safe properties:**
- **Zero internal eMMC writes:** Internal Android/LineageOS partitions remain byte-for-byte untouched; removing the microSD card immediately returns the tablet to its prior state.
- **Zero boot partition bloat:** Initramfs stays `~1–3 MiB` (identical memory footprint class to `p13e-b02`).
- **Rolling rollback preserved:** `p13d-b01` remains the sole verified rolling rollback generation until Phase 14 achieves end-to-end hardware verification.
- **Tethered boot only until separately approved:** `allow_flash = false`.

---

## 9. Concrete Test Gates & Acceptance Criteria (Phases 14C–14H)

No phase passes without real hardware logs/artifacts recorded with exact UTC timestamp, build ID, SHA-256, and exit code. Simulated/VM passes do **not** satisfy tablet gates.

| Phase | Scope | Mandatory Test Gates & Concrete Acceptance Criteria |
| --- | --- | --- |
| **14C** | **Goodix GT911 / GT9xx Touch** | • `goodix,gt911` binds at `i2c@78b7000/touchscreen@5d` with zero `-EPROBE_DEFER`/regulator errors in `dmesg`.<br>• `/dev/input/event*` exposes `INPUT_PROP_DIRECT` multitouch (`ABS_MT_POSITION_X/Y`, range matching `800×1280` DT).<br>• Verify physical corner mapping (4 corners + center tap) via `evtest`/`libinput debug-events` confirms `touchscreen-inverted-x` & `touchscreen-inverted-y` match panel orientation (no mirrored/swapped axes!).<br>• Multi-touch (≥2 simultaneous contacts) and idle wake/no-ghost-touch test for 60s. |
| **14D** | **DRM/KMS, DSI, Backlight, Wayland/Cage (Software-First)** | • `msm_drm` binds `lenovo,tbx304x-nt35521s-boe` with `/dev/dri/card0` active and preferred mode `800×1280` (portrait) — confirm rotation transform (`90°`/`270°` for `1280×800` landscape) in `cage`/wlroots config.<br>• `qcom,pmi8950-wled` exposes `/sys/class/backlight/*` with verified dimming (e.g., 10% / 50% / 100%, no flicker or blank cutoff).<br>• Unprivileged `cyber` user starts `cage` with software rendering (`WLR_RENDERER=pixman` first; `llvmpipe` fallback documented) via `systemd-logind` or `seatd` — zero root GUI.<br>• `foot` opens under `cage`, renders crisp text (`fonts-dejavu-core`), accepts touch/USB-keyboard input, and returns focus cleanly on exit. Capture real framebuffer photo/screenshot + `dmesg` + RSS measurement. |
| **14E** | **Rust + Slint Desktop (`cyber` User)** | • `cyberdeck-daemon`, `cyberdeck-ctl`, `cyberdeck-shell` built for `aarch64-linux-gnu` (`readelf -h` confirms `AArch64`, linked against Debian 13 `glibc`).<br>• Runs under `cage` strictly as non-root `cyber` user; `/run/cyberdeck/control.sock` enforces restricted permissions.<br>• Shell renders live real `/proc` telemetry (`MemTotal` matches `cat /proc/meminfo`, CPU, uptime; honest `null`/unavailable for unprobed sensors).<br>• Touch hit targets ≥44 px work accurately on rotated `1280×800` layout; launching `foot` and returning to shell succeeds 3× consecutively.<br>• Killing/restarting `cyberdeck-daemon` recovers gracefully without shell crash. Record actual `VmRSS` (compare vs `< 80 MiB` goal without fabricating). |
| **14F** | **Wi-Fi, Bluetooth & Audio** | • **Modules/Firmware:** Matching `7.1.3` `.ko` tree installed in `/lib/modules/$(uname -r)/`; locally-extracted/licensed firmware blobs verified present without redistributing proprietary blobs in Git.<br>• **Wi-Fi (`wcn36xx`):** `wcnss` remoteproc boots cleanly, `wlan0` appears in `ip link`, scans networks, connects via `wpasupplicant`/authorized lab AP, passes ICMP/HTTP check.<br>• **BT (`btqcomsmd`):** `hci0` registers (`hciconfig`/`bluetoothctl show`), scans nearby LE/classic devices cleanly.<br>• **Audio (`qdsp6-sndcard`/`wcd`/`aw8738`):** First resolve missing `CONFIG_QCOM_Q6V5_ADSP` / `PAS` check in kernel config! Verify `aplay -l` lists real sound card, PipeWire + WirePlumber run in `cyber` session, play test tone to speakers and/or 3.5 mm jack (record audible confirmation separately from PipeWire test-sink check). |
| **14G** | **Battery, Thermal, Memory & Performance** | • **Fuel Gauge:** Enable & verify `CONFIG_BATTERY_PMI8994_FG=y` (or exact verified TB-X304L FG driver) so `/sys/class/power_supply/*` reports real voltage, current, status, and SoC%. Verify `smbchg` charging state transitions cleanly on USB plug/unplug.<br>• **Thermal:** `qcom-tsens` + `spmi-temp-alarm` zones populate `/sys/class/thermal/thermal_zone*` with sane °C readings; no thermal runaway under bounded 5-min load.<br>• **CPUFreq:** `schedutil` governor scales across verified OPPs (`scaling_available_frequencies`).<br>• **Memory:** Enable/evaluate `CONFIG_ZRAM=y`; record real idle console RAM, idle desktop RAM, shell RSS, and peak memory under `foot` + shell + PipeWire.<br>• **Power/Suspend:** Evaluate enabling `CONFIG_SUSPEND=y` separately; verify clean `systemctl poweroff` and reboot with zero filesystem corruption (`e2fsck -n`). |
| **14H** | **Full Hardware Integration & Soak** | • Cold boot from microSD directly to `cyber` Wayland/Cage/Slint session (zero serial intervention) across **3 consecutive** reboots.<br>• Clean `e2fsck -fn` after shutdown; zero internal `mmcblk0` writes confirmed via untouched partition timestamps/hashes or RO audit.<br>• Complete hardware matrix (`WORKING` / `PARTIAL` / `BROKEN` / `UNTESTED` / `NOT_SUPPORTED`) with real evidence IDs, logs, `SHA256SUMS`, and updated rolling rollback recommendation.<br>• Zero critical oops/panics/D-state hangs over **30-minute** interactive soak with display, touch, Wi-Fi, PipeWire, and battery telemetry active.<br>• `allow_flash = false` preserved until separate Phase 15 explicit user approval. |

---

## 10. Open Items / Blockers Before Phase 14C Execution

1. **Physical `MemTotal` & `mmcblk1` check:** Confirm real `/proc/meminfo` and microSD card detection (`mmc@7864900`, `vmmc`/`vqmmc` `2.95V`, `cd-gpios`) during Phase 14C/first Option C boot.
2. **Phase 13E closure dependency:** Per `phase-13e-runtime-usb.md`, confirm the `hw_snapshot=BUSY_OR_DSTATE pid=142` probe identification in `p13e-b03` before declaring Phase 13 formally closed.
3. **Kernel config additions for later sub-phases (NOT needed for Option C initial boot):**
   - Optional Option B (SquashFS+OverlayFS rescue): `CONFIG_SQUASHFS=y`, `CONFIG_SQUASHFS_XZ=y`/`CONFIG_SQUASHFS_ZSTD=y`, `CONFIG_OVERLAY_FS=y` (currently `=m`).
   - Phase 14F audio: verify `CONFIG_QCOM_Q6V5_ADSP` / `CONFIG_QCOM_Q6V5_PAS` requirement for `qcom,msm8916-qdsp6-sndcard`.
   - Phase 14G power/memory: `CONFIG_BATTERY_PMI8994_FG=y`, `CONFIG_ZRAM=y`, `CONFIG_PSI=y`, and evaluate `CONFIG_SUSPEND=y`.
4. **Display rotation:** DT panel & touchscreen are native portrait (`800×1280`); configure `cage`/wlroots output transform and touch coordinate mapping to match `1280×800` landscape layout.
