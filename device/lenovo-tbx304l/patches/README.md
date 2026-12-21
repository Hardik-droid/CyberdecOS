# CyberDeck OS: Lenovo TB-X304L Patch Policy

Status: Empty (no patches staged; all upstream commit SHAs remain `null` / `UNVERIFIED`)

## Rules for Any Patch Added to This Directory

1. **Pinned source commit required:** every patch must state the exact upstream repository URL, branch, and full 40-character commit SHA it applies to, matching `device/lenovo-tbx304l/board/hardware.json`. No patches against moving branch heads (`main`, `master`, `latest`).
2. **License attribution and provenance:** preserve original SPDX license identifiers, copyright notices, author attribution, and origin URLs. Verify compatibility before adding code:
   - Linux kernel (`msm89x7-mainline/linux`): `GPL-2.0` (verify `COPYING` at the pinned commit).
   - `msm8916-mainline/lk2nd`: mixed (`MIT`, `BSD-3-Clause`, `GPL-2.0-only`); verify exact file headers.
   - Downstream repositories with missing root license files must not have code copied into CyberDeck OS until licensing is confirmed.
3. **Minimal and atomic:** one logical change per numbered patch (`0001-short-description.patch`, `0002-...`). Use clean unified diff or `git format-patch` format with LF line endings (enforced by `.gitattributes`).
4. **No binary blobs:** never commit proprietary vendor blobs, firmware binaries, compiled `.dtb`/`.img`/`.ko` files, or base64-encoded binaries. Any firmware whose license restricts redistribution may only be handled locally from an authorized device.
5. **No unverified hardware hacks:** do not submit patches with guessed regulator voltages, guessed panel timings, unverified charger sequencing, overclocking, or disabled thermal protections.
6. **Clean applicability and tracking:** maintain an ordered `series` file once patches exist, document the reason and test evidence for each patch, and verify clean `git apply --check` against the exact pinned commit on the Linux builder.
7. **Debian-native policy:** external distribution trees (such as `postmarketOS/pmaports`) are inspected for hardware/driver evidence only. Keep CyberDeck OS packages Debian 13 (`trixie`) native.
