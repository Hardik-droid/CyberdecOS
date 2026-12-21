# Phase 11 — Upstream Port Research and Boot Chain
Status: BLOCKED
Target: tablet-tbx304l
Source commit: null (uncommitted workspace; git has no commits yet)
Environment: Windows 11 Home, offline `search_web` research only (NO Git clone, NO Linux builder, NO tablet access)
What changed:
  - Performed read-only web research across the playbook baseline sources: `msm8916-mainline/lk2nd`, `msm8916-mainline/lk2nd/blob/main/Documentation/devices.md`, `msm89x7-mainline/linux` (and upstream Codeberg origin), `postmarketOS/pmaports`, `postmarketos.org/porting/`, `SevenMaxs/android_device_lenovo_tb_x304l`, `HighwayStar/android_device_lenovo_TBX304-twrp`, `lenovo-devs/android_device_lenovo_TBX304`, `lenovo-devs/android_kernel_lenovo_msm8953`, and Lenovo TB-X304L vs TB-X304F specifications.
  - Wrote boot chain analysis (`docs/BOOT_CHAIN.md`) documenting `lk2nd-msm8952` candidate role, `TB-X304x` listing, licensing mix, safety boundaries, unverified stock header fields, early console candidates, and zero flash commands.
  - Wrote hardware research matrix (`docs/HARDWARE_RESEARCH.md`) with exact URLs, verification tiers, TB-X304L vs TB-X304F differences, search-snippet corrections (1280x800 vs typo 1280x1280; ChipIdea `qcom,ci-hdrc` vs erroneous DWC3 snippet; `msm8953`-named kernel repo hosting `tbx304` branches; `nura.eco` secondary mirror flagged unverified), and missing hardware evidence checklist.
  - Wrote partition safety document (`docs/PARTITIONS.md`) classifying forbidden partitions, marking all physical sizes/offsets/types `null`/`UNVERIFIED`, noting unverified local `twrp.img`, and containing zero flash commands.
  - Created field-level machine-readable hardware manifest (`device/lenovo-tbx304l/board/hardware.json`) with `verified: false` and `null` for every unverified value/offset/page size/commit SHA/regulator/panel timing.
Files changed:
  - `docs/BOOT_CHAIN.md`
  - `docs/HARDWARE_RESEARCH.md`
  - `docs/PARTITIONS.md`
  - `device/lenovo-tbx304l/board/hardware.json`
  - `docs/phase-reports/phase-11.md`
Actual commands and results:
  - `search_web` queries covering all baseline URLs, MSM8917 subsystem drivers, TB-X304L vs TB-X304F specs, and `lk2nd` build docs | Windows host / web search tool | exit `0` | summarized in `docs/HARDWARE_RESEARCH.md` | PASS (research gathered; secondary/unverified items explicitly marked).
  - JSON syntax & safety check on `device/lenovo-tbx304l/board/hardware.json` + doc flash-command/PII scan | Windows PowerShell 5.1 | exit `0` | stdout | PASS (`schema_version=1`, `target_id=tablet-tbx304l`, `allow_flash=False`, `gpt_verified=False`, all 9 `upstream_sources` have `commit: null`; 0 flash commands, 0 emails, 0 IPv4s, 0 MACs, 0 tokens across all non-fixture owned files).
Negative/regression tests:
  - Caught and explicitly documented 3 misleading search-summary artifacts rather than copying them as fact: (1) `1280 x 1280` typo instead of `1280 x 800`; (2) `DWC3` USB claim instead of MSM8916/MSM8917 ChipIdea `qcom,ci-hdrc`; (3) `nura.eco` secondary mirror claims separated from primary `gitlab.postmarketos.org` evidence.
  - Confirmed zero fabricated commit hashes, zero fabricated partition sizes/offsets, zero fabricated page sizes, zero fabricated regulator/panel values, and zero flash commands in all Phase 11 deliverables.
Artifact names and verified digests:
  - None (Phase 11 is research and specification only; does not produce a kernel, DTB, or boot image).
Runtime evidence:
  - None. Research does NOT prove a boot image exists, does NOT prove `lk2nd` temporary boot works on this unit, and does NOT prove mainline Linux boots on TB-X304L.
Known limitations and untested claims:
  - All upstream commit SHAs remain `null` (`UNVERIFIED`) because raw Git repositories were not cloned or queried via API in this offline research task.
  - Exact `lk2nd` DTS filename for `TB-X304x` and whether `msm89x7-mainline/linux` contains a TB-X304L `.dts` remain `UNVERIFIED`.
  - License status of `SevenMaxs/android_device_lenovo_tb_x304l` (no root license file observed), `HighwayStar/android_device_lenovo_TBX304-twrp`, `lenovo-devs/android_device_lenovo_TBX304`, and `lenovo-devs/android_kernel_lenovo_msm8953` must be verified directly before reusing any board data.
  - Stock `boot.img` header version, page size, offsets, cmdline, DTB arrangement, `boot`/`recovery` partition capacities, `fastboot` `max-download-size`, temporary boot support, panel IC/timings, touch IC, PMIC/regulators, reserved-memory map, GPIOs/IRQs, Wi-Fi/BT IC/firmware, audio codec, and battery/charger IC are ALL `UNVERIFIED` (`null`).
Safety review:
  - Zero device operations executed.
  - Zero flash/erase/format/unlock/relock/`dd`/EDL write commands included in any Phase 11 file.
  - `allow_flash` remains `false` in `device/lenovo-tbx304l/board/hardware.json`.
  - External `pmaports` referenced for hardware research only; CyberDeck OS remains Debian 13 native.
Decisions and tradeoffs:
  - Marked Phase 11 `BLOCKED` (rather than `PASS`) because the playbook gate requires pinned source commits and reviewed boot-image parameters; offline search alone cannot supply live commit SHAs or physical stock `boot.img` metadata.
  - Refused to copy MSM8917 sibling-device (e.g., Xiaomi `riva`) or `TB-X304F` panel/regulator/offset values into `hardware.json`.
Next exact action:
  1. Complete Phase 10 read-only discovery on the physical TB-X304L (with explicit user approval) to obtain actual model/platform, partition layout, `cmdline`, `max-download-size`, and stock `boot.img` metadata.
  2. On an authorized Linux builder/host with Git access, inspect exact commits and licenses of `msm8916-mainline/lk2nd` (specifically the `TB-X304x` DTS and `Documentation/devices.md`), `codeberg.org/msm89x7-mainline/linux` (`msm8917.dtsi`), `gitlab.postmarketos.org/postmarketOS/pmaports`, and `lenovo-devs/android_kernel_lenovo_msm8953` (`lineage-17.1-tbx304`) to replace `null` pins in `device/lenovo-tbx304l/board/hardware.json` before starting Phase 12.
