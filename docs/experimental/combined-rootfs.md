# CyberspaceOS exact ARM64 + Waydroid experimental rootfs-only CI

**No flashing, no permanent installation, no Android or GApps binaries.** This is a verified integration recipe, not a completed rootfs. The full project uses Debian 13 trixie and Phase16/17's Rust/Slint desktop. Reuse `p14b-b07` as the physical rollback. Do not call the old `package-phase16-ramboot.sh`: its manifest hardcodes old kernel CI run 51611701615, which cannot describe the experimental kernel.

## Actual completed evidence

- Open-source Debian dependency cache: 478 signed-index authenticated ARM64/all packages, 190MB downloaded and extracted; 41 additional Waydroid package binary files are separately saved as Library `CyberspaceOS-Waydroid-ARM64-Binary-Checkpoint.zip` (SHA256 `5f6b128ff13fd4233ce5c1b4130fd237fa0def36ff6a00b932f84a8131521ae8`). Waydroid 1.6.3 exact package SHA256 `6557766c91acd5d22d8949da4828a8369b997a53ec08f145189b756595c0056f`.
- QEMU-user 10.0.13 executed actual ARM64 dpkg/LXC/dnsmasq, Python imported gbinder/dbus/gi on aarch64, Waydroid CLI version 1.6.3 exit0. nft usermode failed due unsupported Netlink socket, so only package presence is appropriate in CI; no firewall/network claim.
- Generic ARM64 Linux 6.12.117 booted in QEMU, Binder nodes and overlay loaded in an earlier genuine VM test. Offline rootfs installation attempt #1 stalled 9P import and was stopped. Attempt #2 failed ENOSPC because QEMU enumerated disk devices in reverse. Attempt #3 fixed exact sector counts, buffered input, confirmed both virtual disks read-only, imported all 182MiB package cache and full 785MiB bootstrap, then native dpkg actually began unpacking. After the 1200-second bound it had 90 unpack lines, zero setting-up lines, no hard `error processing` lines, exit124 on SIGTERM. No rootfs exported. This is transparent partial install, not a successful build. Full serial logs and guest recipes attached.
- PRoot 5.1.0 read-only test failed `ptrace(TRACEME): Operation not permitted` and `execve`: no sandbox workarounds applied. Direct host Phase16 builder impossible here (no sudo, no capabilities; needs mmdebstrap/alternate arch binfmt and mounts).
- Exact full experimental Lenovo kernel 7.1.3-cyberdeck-tbx304l-gapps-exp compiled by kernel specialist; our verifier genuinely passed all sealed kernel hashes, 306 ARM64 .ko modules each correct vermagic, 320 total regular module files. Kernel package itself not physical boot proof. The validator passed 10 synthetic regression tests and wrapper syntax/outside-CI refusal test. No combined rootfs was built by this wrapper yet.

## Supported existing-build CI step

1. Integrate reviewed Waydroid runtime patch (guard, service drop-in, opt-in rootfs builder), exact Phase17 desktop source, kernel recipe and the two files here into the intended source branch. Place `build-phase16-waydroid-rootfs-ci.sh` and `verify_combined_rootfs.py` together under `scripts/linux/`. Commit that exact source, keep existing Phase15/16 non-Waydroid builds unchanged. For tests copied separately to `tests/vm/`, set `PYTHONPATH=scripts/linux` or update test import.
2. Use a fresh **disposable Linux CI runner** with controlled sudo, never the physical tablet or a personal host. The existing `.github/workflows/build-phase16-touch-home.yml` installs ARM64 cross-compilers, mmdebstrap, qemu-user-static, binfmt support, enables `qemu-aarch64`, verifies `arch-test arm64`, creates a signed Debian Trixie sysroot with the pinned Debian archive keyring, and builds Rust/Slint with pinned Rust 1.97.1, `--locked`, target `aarch64-unknown-linux-gnu`. Reuse its cross-compile steps, but do not download the old p14 kernel or package an old-kernel boot image.
3. Feed the actual sealed experimental kernel directory containing `Image.gz`, exact target DTB, `Image.gz-dtb`, `modules-7.1.3-cyberdeck-tbx304l-gapps-exp.tar.xz`; source kernel `stable 7.1.3 ff52314` from kernel specialist. Hashes are pinned in the validator. Reject any drift rather than substituting a different build.
4. Cross-compile all five real ARM64 Rust binaries from the **same committed source** in CI (`cyberdeckd`, `cyberdeckctl`, `cyberdeck-shell`, `cyberdeck-firstboot`, `cyberdeck-desktop`). `binary-provenance.json` binds exact build output hashes to `git rev-parse HEAD`. Example from the repository root after exact cross-build and copying the binaries to `/tmp/p15-arm64-bins`:

```bash
python3 - /tmp/p15-arm64-bins "$(git rev-parse HEAD)" <<'PY'
from pathlib import Path
import hashlib,json,sys
p=Path(sys.argv[1]); names=['cyberdeckd','cyberdeckctl','cyberdeck-shell','cyberdeck-firstboot','cyberdeck-desktop']
sha={}
for n in names:
    with (p/n).open('rb') as f: sha[n]=hashlib.file_digest(f,'sha256').hexdigest()
(p/'binary-provenance.json').write_text(json.dumps({'source_commit':sys.argv[2],'arch':'arm64','sha256':sha},indent=2)+'\n')
PY
```

5. From the exact source repo, run the reviewed wrapper with a new dedicated output directory. CI must have `CI=true`, explicitly signal disposable build runner, and not have another `/tmp/p15-rootfs-v2` tree. Separate rootfs artifact name from normal releases:

```bash
CI=true CYBERSPACE_DISPOSABLE_CI=1 bash scripts/linux/build-phase16-waydroid-rootfs-ci.sh \
  "out-p16-waydroid-experiment-${GITHUB_RUN_ID}" /tmp/p15-arm64-bins /tmp/exact-experimental-kernel \
  "p16-waydroid-${GITHUB_RUN_ID}"
```

The wrapper verifies exact binary and kernel inputs, uses the existing rootfs v2 script with `CYBERSPACE_INCLUDE_WAYDROID=1`, `CYBERDECK_INCLUDE_NONFREE_FW=0`, explicit matching modules archive. It rejects uncommitted tracked source edits, no existing output/staging directories, missing privilege/tooling, wrong arm64 binfmt, mismatched binaries/commit, missing package guard or wrong module bytes. It requires empty `dpkg --audit`, successful actual ARM64 safe version/import probes, Waydroid service `disabled`, generic host guard `BLOCKED`, archive checksums exactly matching input binaries/modules/guards, no images and locked root. Uses existing `prepare-phase16-init.py` only for the existing RAM budget and hash gate, not boot packaging. Any oversized compressed or estimated peak RAM above existing Phase16 gate is a **hard CI failure**. Output `experimental-rootfs-manifest.json` and SHA sums, `physical_boot=NOT_TESTED`, `android_boot=NOT_TESTED`, `allow_flash=false` and `emmc_writes_allowed=false`; no boot image. Upload only after exit0. Do not weaken conditions to fit 2GB hardware.

## Future tests and boot binding

Actual Linux on Lenovo must be evaluated separately, not inferred from QEMU-user/CI. A future matched temporary RAM boot package must use exact kernel+DTB SHA, exact module SHA, rootfs SHA in init, truthful kernel commit/release and artifact IDs, distinct experimental manifest and boot image name, no permanent flashing. Confirm physical boot, touch, compositor, power/radio/graphics evidence and rollback. Waydroid guard still requires authorized system/vendor pair, three distinct external mounts, >=1280MiB available RAM and sufficient free storage. Existing 2GB physical tablet and ~928MiB RAM filesystem probably cannot satisfy that guard; no GApps runtime claim. Never download proprietary Google images or bypass account/certification.

## Alternative generic VM, only after capacity is available

Debian's release announcement confirms official arm64 GenericCloud and NoCloud images. Debian Cloud documentation recommends generic images for widest compatibility; use a versioned official source, verify trusted checksum/signature before downloading/executing. The official image directory listing was not accessible to the web query, so exact current image size/hash not verified. A prepared signed cloud image may save base package bootstrap time for a **generic compatibility experiment**, not yield the exact project minbase rootfs; cloud-init/kernel/bootloader and packages differ. Prefer the existing mmdebstrap CI for matched rootfs. Do not duplicate heavy builds while desktop crosscompile is active. If a generic VM is later warranted, budget 2–4 TCG vCPUs, 3–4GiB guest RAM, 3.5–5GiB isolated working disk (verify before starting), 30–90 minutes estimated depending on package count and contention. Use no NIC, read-only trusted input disk and an explicitly isolated output/scratch file, never host devices. Require actual installed package audits before reporting success. No proprietary Android or GApps download.

Official sources: [Debian 13 release](https://www.debian.org/News/2025/20250809), [Debian Cloud image FAQ](https://wiki.debian.org/Cloud/), [Debian image verification](https://www.debian.org/CD/verify), [Waydroid docs](https://docs.waydro.id/).
