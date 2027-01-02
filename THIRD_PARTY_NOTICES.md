# Third-party notices

CyberspaceOS is a Debian-based system assembled from independently licensed
components. The project license covers only the original material identified
in [LICENSE_SCOPE.md](LICENSE_SCOPE.md); it does not replace upstream terms.
This is a component inventory, not a comprehensive audit of every transitive
dependency or downloadable image. Paths below referring to Phase 17 apply to
that development branch, not necessarily to main.

## Rust and Slint userspace

The native shell depends on Slint and Slint Build 1.19.0, using the
GPL-3.0-only option declared in `crates/shell/Cargo.toml`.
See [Slint GPLv3](https://www.slint.dev/legal/gpl/) and the
[Slint source](https://github.com/slint-ui/slint).
The distributed linked shell must comply with GPLv3, including complete
corresponding source. Other Rust dependencies retain the licenses of their
respective pinned versions in the Cargo.lock files; preserve their notices
and audit the actual dependency closure before binary distribution.

## Linux kernel and board port

The upstream Linux source is pinned to
[ff52314fba7f37c54a1d859572ead3784be6e241](https://github.com/msm89x7-mainline/linux/tree/ff52314fba7f37c54a1d859572ead3784be6e241).
The kernel is GPL-2.0-only with the Linux syscall note as described by
[upstream COPYING](LICENSES/UPSTREAM-LINUX-COPYING.txt) and
[Linux-syscall-note](LICENSES/Linux-syscall-note.txt); other file-specific
licenses may also apply. See [GPL-2.0-only](LICENSES/GPL-2.0-only.txt).
The board DTS override
`device/lenovo-tbx304l/dts/msm8917-lenovo-tbx304l-cyberdeck.dts`
carries its existing GPL-2.0 SPDX marker.
The optional `docs/experimental/panel65/panel65-opt-in.patch` modifies a
GPL-2.0-only upstream driver; it is not relicensed under GPLv3.
Preserve upstream copyrights and file-level SPDX terms.

The Phase 17 branch contains compiled kernel, DTB and module binaries under
[`kernel17/`](https://github.com/Hardik-droid/CyberdecOS/tree/phase17-liquid-ram-test01/kernel17).
The pinned source commit, configuration, and build recipe are identified in
[`config/arm64-sources.lock.json`](https://github.com/Hardik-droid/CyberdecOS/blob/phase17-liquid-ram-test01/config/arm64-sources.lock.json),
[`device/lenovo-tbx304l/kernel/`](https://github.com/Hardik-droid/CyberdecOS/tree/phase17-liquid-ram-test01/device/lenovo-tbx304l/kernel),
and [`scripts/linux/build-phase17-gapps-kernel.sh`](https://github.com/Hardik-droid/CyberdecOS/blob/phase17-liquid-ram-test01/scripts/linux/build-phase17-gapps-kernel.sh).
The [successful Phase 17 RAM-candidate CI run](https://github.com/Hardik-droid/CyberdecOS/actions/runs/52587215064)
used these compiled kernel artifacts and produced a matched experimental
build. No physical Phase 17 acceptance is established by that run.
Ensure complete corresponding source, including the relevant local
modifications, configs, and build scripts, is made available as required by
GPLv2 when distributing binaries. Provenance links alone are not a
certification of complete compliance. The original userspace license does
not extend through the Linux syscall interface.

## Fonts and artwork

Phase 17 bundles unmodified Inter 4.1 static TTFs (The Inter Project Authors)
under SIL Open Font License 1.1.
[OFL.txt](https://github.com/Hardik-droid/CyberdecOS/blob/phase17-liquid-ram-test01/crates/shell/ui/assets/fonts/inter-4.1/OFL.txt)
and [PROVENANCE.txt](https://github.com/Hardik-droid/CyberdecOS/blob/phase17-liquid-ram-test01/crates/shell/ui/assets/fonts/inter-4.1/PROVENANCE.txt)
preserve the license and upstream hashes.
See [Inter 4.1](https://github.com/rsms/inter/releases/tag/v4.1).
Drift artwork provenance is documented in
[BRAND.md](https://github.com/Hardik-droid/CyberdecOS/blob/phase17-liquid-ram-test01/crates/shell/ui/assets/BRAND.md).
Preserve asset-specific notices.

## Debian, boot tooling, and Android experiments

Debian 13 packages retain package-specific licenses (see
[Debian redistribution guidance](https://www.debian.org/CD/vendors/legal)).
Preserve package copyright records and fulfill corresponding-source
obligations for distributed images.

The lk2nd build recipe references
[de1b35f4bf19b2ea47339fa30e2fd54ca4d0cfca](https://github.com/msm8916-mainline/lk2nd/tree/de1b35f4bf19b2ea47339fa30e2fd54ca4d0cfca);
the [upstream LICENSE](https://github.com/msm8916-mainline/lk2nd/blob/de1b35f4bf19b2ea47339fa30e2fd54ca4d0cfca/LICENSE)
retains MIT-origin Little Kernel and other component notices.

Optional Waydroid integration references Waydroid 1.6.3, with its
[upstream GPLv3 license file](https://github.com/waydroid/waydroid/blob/1.6.3/LICENSE),
and Debian packaging. Actual dependency and image licenses must be reviewed
separately. No proprietary Google apps or Android images are bundled in the
Phase 17 build. Do not redistribute proprietary firmware or third-party
material without authorization and redistribution rights.

Before binary image or release publication, confirm the exact dependency
and asset inventory, applicable notices and corresponding source. No
representation of full legal compliance is made by this inventory.
