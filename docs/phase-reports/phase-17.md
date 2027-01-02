# CyberspaceOS Phase 17 unified experimental source candidate

**Source-only, not an installable or bootable OS. No flash or internal eMMC writes/mounts.** Original p14b-b07 physically validated RAM rollback remains unchanged. These independently verified component results are not equivalent to a booted combined OS.

- Exact Drift Phase16 baseline, source tree e79fe7b273c2529536a05364e70831c7d274f29a from published c4d4a90b8db99754f8a363d5de2496acd54904b7.
- Kinetic Glass/Screens Studio native Rust/Slint personalization: original SVG palettes, opt-in bounded kinetic effects, unmodified Inter 4.1 fonts with SIL OFL/provenance. 50 shell tests and 21 actual x86 software-rendered frames passed in original overlay before integration. Decorative lock/standby is not secure authentication. See [personalization](phase-17-personalization.md).
- Experimental Linux 7.1.3 exact pinned public source ff52314fba7f37c54a1d859572ead3784be6e241: independently completed actual ARM64 kernel and all 306 modules, exact board DTB bit-identical to earlier physical proof; 49 Android/LXC and 55 hardware config checks, 41 regression checks passed (1 old fixture skipped). Includes exact new config and source recipe, not compiled kernel files. Baseline omitted Binder and nftables; new kernel links Binder/BinderFS and builds separate nftables, EROFS, overlay, bridge/VETH. See [provenance](../experimental/source-provenance.json).
- Waydroid opt-in from official Debian Trixie backports pinned 1.6.3+ds-3~bpo13+1: default remains Linux without Android. Requires external persistent storage, verified authorized read-only image pair, conservative live 1280 MiB available RAM gate, actual Binder/render nodes. Internal eMMC prohibited. 15 runtime guard and 10 combined rootfs verifier tests passed. Generic ARM64 VM proved Binder nodes and overlay only, not actual target hardware. Signed ARM64 package resolution and QEMU-user Waydroid CLI/gbinder imports passed; full guest rootfs configuration timed out during previous attempt. See [Android runtime](phase-16-android-runtime-experiment.md) and [combined rootfs](../experimental/combined-rootfs.md).
- Optional [65 Hz panel experiment](../experimental/panel65/README.md) is docs-only source patch, not applied to any default or GApps kernel. Original preferred 60 Hz retained. Separate panel object did compile; six source checks passed, actual 65 Hz capability unverified, no 70Hz mode or voltage/porch changes.
- Unified local source integration prior checks: 108 tests passed, 1 historical missing fixture skipped; YAML and Bash syntax, source-only workflow refusal, exact sealed kernel validator (306 modules/320 files) passed. The recovered checkout independently reran the same 108 PASS / 1 historical skip and sealed kernel verification successfully.

Manual-only build-phase17-experimental-rootfs workflow requires separate already-existing same-repository sealed kernel artifact and five actual ARM64 binaries+binary-provenance.json built from the exact committed source. It refuses mismatching hashes, architecture or source commit, then invokes the audited rootfs wrapper on a disposable CI host. No matched boot packaging, Android download, device or permanent storage action takes place. Do not re-label earlier overlay/crossbuild or x86 binaries as this commit.

Any subsequent matched RAM-only release must use exact new modules and rebuilt rootfs/hash, physical memory gate, truthful build provenance and previous safe rollback. The old Phase16 packaging script pins prior kernel provenance; do not use it for this experiment. Waydroid cannot be assumed viable on 2GB RAM-only hardware; if storage or memory gate fails, remain blocked. Google apps require legitimate compatible licensed image, Google compatibility/certification, actual signer identity, real Play Store sign-in/install and physical tests. No proprietary Google material provided, no attestation bypass, no credentials, no source archive boot.

**Status:** x86 native UI verified separately; ARM64 kernel/modules verified separately; exact integrated five ARM binaries, combined rootfs, matched boot, physical tablet and GApps runtime NOT_TESTED. No GitHub publish verified. See [Windows patch publication guide](phase-17-publish-windows.md).


## Subsequent Linux candidate and first-demo verification (2027-01-02T09:04:27Z)

The original test branch at commit `885c6aea247a203547aba08ab3b3de625a0bbb17`
successfully completed [RAM candidate CI run 52587215064](https://github.com/Hardik-droid/CyberdecOS/actions/runs/52587215064);
the ARM64 job and artifact upload completed. Artifact `18172833858`
(CyberspaceOS17-RAM-52587215064, 214499576 bytes) was reported by GitHub
with SHA256 `0923e6d08269b94fb9d1816c62a42bf764b6eaa28c2d14afe6cbfd607b178b3f`.
The run and artifact metadata were verified; no fresh device boot was performed.

The new [first demo](../../demos/phase17-first-demo/README.md) is an isolated
native GTK3/Cairo renderer and input prototype from the later Phase 17
motion update, with an original code-drawn teal globe tile for Browser.
It leaves the integrated Rust shell, Drift assets, kernel and existing boot
files unchanged. No device-specific launchers, host
companions, prebuilt executable, deployment tool or Android package/image
was added.

| Check | Environment / command | Result |
|---|---|---|
| Source integration guards on original test branch | Linux x86-64, `python -B -m unittest discover -s tests/vm -p test_phase17_source_integration.py -v` | exit 0, 5 tests passed |
| Native demo layout and input | Linux x86-64 GCC 14.2.0 + GTK3/Cairo runtime, `bash run-tests` in demo directory | exit 0, 16 viewport/panel combinations and 184 simulated GDK sequence checks passed |
| Native rendered desktop area | Same environment, `bash build` in demo directory | exit 0, 5 PNG previews generated |
| Captured synthetic animation timeline | Same environment, `bash preview-video`, then ffprobe | exit 0, 585 frames at 800×1232 and 60 samples/second verified |

The fixture harness records app launches; preview readings are illustrative.
The animation sampling rate is not a measured display frame rate.
Neither these checks nor the older CI artifact proves the new demo works
on the physical tablet. No display-rate change, device boot, partition write
or Android runtime acceptance is implied. Phase 17 remains BLOCKED on
physical and combined-system acceptance.
