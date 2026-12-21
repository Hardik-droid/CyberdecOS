# CyberDeck OS: Lenovo TB-X304L Kernel Configuration Notes

Status: `BLOCKED` (offline preparation only; no kernel compiled, no commit pinned)

## Target Contract

- Target ID: `tablet-tbx304l` (`config/targets/tablet-tbx304l.toml`)
- Architecture: `arm64` / `aarch64` (`aarch64-linux-gnu`)
- SoC (reported, unverified on physical unit): Qualcomm `MSM8917` (Snapdragon 425)
- Candidate kernel origin: `msm89x7-mainline/linux`
  - Upstream origin: `https://codeberg.org/msm89x7-mainline/linux`
  - Read-only GitHub mirror: `https://github.com/msm89x7-mainline/linux`
  - Expected license: `GPL-2.0` (verify `COPYING` at the pinned commit before building)
  - Pinned commit SHA: `null` (`UNVERIFIED` in `device/lenovo-tbx304l/board/hardware.json`)

Do not substitute a generic VM kernel, generic distribution ARM64 EFI kernel, or another Lenovo model's kernel image for `tablet-tbx304l`.

## Mandatory Verification Before Compilation

`cyberdeck-diag.fragment.conf` is a **conservative offline draft only**. It must **not** be treated as a verified or bootable TB-X304L configuration.

Before compiling any kernel candidate on an authorized Linux builder:

1. Complete Phase 10 read-only device discovery and Phase 11 live Git pinning so `device/lenovo-tbx304l/board/hardware.json` has verified 40-character commit SHAs, verified license status, and verified stock boot-image metadata.
2. Start from the **actual platform defconfig** present inside the pinned `msm89x7-mainline/linux` tree (do not guess a defconfig filename offline).
3. Merge `cyberdeck-diag.fragment.conf` using the kernel tree's `scripts/kconfig/merge_config.sh` (into an out-of-tree `O=<build-dir>` directory) and run:
   ```sh
   make ARCH=arm64 CROSS_COMPILE=aarch64-linux-gnu- O=<build-dir> olddefconfig
   ```
4. Inspect the resulting `.config` against `cyberdeck-diag.fragment.conf` and verify that:
   - Every active standard Linux symbol actually exists and kept its intended value (no silent drops, renames, or unmet dependencies).
   - Every commented `# UNVERIFIED_MSM8917_SYMBOL` placeholder is resolved strictly from real Kconfig definitions in the pinned tree plus verified TB-X304L hardware evidence.
   - No unverified PMIC, regulator voltage, battery, or charger sequencing drivers are enabled during initial bring-up.
   - Requirements for the eventual Debian 13 (`trixie`) `arm64` / `systemd` userspace (Phase 14) are re-checked against the pinned kernel tree and Debian/systemd version docs.

## Scope Split

- **Phase 12/13 (RAM diagnostic bring-up):** compile raw `Image` and matching board `.dtb` paired with the read-only RAM initramfs (`distro/init/tablet-diag-init.sh`). Keep internal eMMC unmounted.
- **Phase 14 (Debian 13 `arm64` userspace):** revisit kernel options (modules, `ext4`, networking, DRM/KMS, input, audio) only after Phase 13 establishes a verified boot path and safe recovery route.

## Safety Rules

- Do not hardcode commit SHAs, regulator nodes, voltages, clock rates, panel timings, or partition offsets in this directory.
- Do not enable overclocking, undervolting, or thermal-limit overrides.
- Do not store firmware blobs or compiled binary images here.
- Keep `allow_flash = false` and `hardware_boot = "NOT_STARTED"` until separately verified and explicitly authorized.
