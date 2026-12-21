# CyberDeck OS: Lenovo TB-X304L Device Tree (DTS) Policy

Status: `BLOCKED` (no board `.dts` or `.dtsi` authored yet; offline preparation only)

## Why No DTS File Exists Yet

No upstream `lenovo-tb-x304l` `.dts` file has been directly inspected in a pinned clone of `msm89x7-mainline/linux`, and physical TB-X304L discovery (Phase 10) has not yet executed. All board-specific hardware fields in `device/lenovo-tbx304l/board/hardware.json` remain `verified: false` / `null`.

## Strict Derivation Rules

Any future TB-X304L board DTS placed in this directory must be derived strictly from:

1. **Exact verified upstream SoC definitions:** start from the actual `msm8917.dtsi` (and its included `.dtsi` dependencies) at the pinned 40-character commit SHA of `msm89x7-mainline/linux`. First check whether the pinned upstream tree already contains a TB-X304L board DTS.
2. **Physical TB-X304L evidence (Phase 10):** confirm `model`, `compatible`, memory size/map, `/proc/cmdline`, panel IC, touch controller, PMIC, storage wiring, and bootloader handoff directly from the physical unit.
3. **Licensed downstream reference inspection:** verify repository licenses and commit SHAs before consulting any downstream Lenovo reference tree (`lenovo-devs/android_kernel_lenovo_msm8953`, `SevenMaxs/android_device_lenovo_tb_x304l`, `HighwayStar/android_device_lenovo_TBX304-twrp`).

## Explicitly Forbidden Shortcuts

- **Do not copy panel timings, DSI init sequences, or backlight nodes from another tablet or phone.**
- **Do not copy regulator trees, voltages, sequencing, or reserved-memory maps from another MSM8917 device** (for example Xiaomi `riva` or another sibling board).
- **Do not reuse `TB-X304F` (`APQ8017`, Wi-Fi-only) DTBs on `TB-X304L` (`MSM8917`, LTE)** without direct verification of every node and memory region.
- **Do not assume `MSM8953` hardware or DTBs**, even though the downstream community kernel repository is named `android_kernel_lenovo_msm8953`.
- **Do not assume `DWC3` USB**: MSM8916/MSM8917 upstream documentation describes the ChipIdea controller (`qcom,ci-hdrc`). Verify exact register base, IRQ, PHY, and VBUS/ID wiring in the pinned `msm8917.dtsi` and on the physical tablet.
- **Do not enable unverified charger, fuel-gauge, or regulator sequencing.**
- **Do not commit compiled `.dtb` binaries** to this directory.

## Required Validation Once Authored (Linux Builder Only)

1. Compile the board `.dts` against the pinned kernel tree (`make ARCH=arm64 CROSS_COMPILE=aarch64-linux-gnu- O=<build-dir> <vendor>/<board>.dtb`).
2. Run `dtc` and, where available in the pinned kernel tree, DT schema checks (`dtbs_check`). Treat warnings meaningfully and document every remaining warning.
3. Inspect the compiled `.dtb` (for example with `dtc -I dtb -O dts` or `fdtget`) to confirm `model`, `compatible`, `memory`, `reserved-memory`, and `chosen` match verified evidence.
4. Keep `hardware_boot = "NOT_STARTED"` until Phase 13 executes under explicit user authorization.
