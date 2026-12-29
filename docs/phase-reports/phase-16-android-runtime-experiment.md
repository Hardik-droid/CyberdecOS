# CyberspaceOS Phase16: optional Waydroid runtime experiment (no GApps bundled)

This is a separate, unmerged source extension to a6a100fab5008043b10c1f7de478a65fcdd460ac; no installable paired ARM64 boot artifact or physical validation is implied.

The stock kernel/rootfs and p14b-b07 rollback must remain unchanged. The optional rootfs build can be attempted only with the exact separately audited experimental Lenovo kernel and modules. Use its dedicated build and packaging plan; the existing phase16 initramfs archive digest, memory peak and device-live memory gates are unchanged. On an authorized Linux CI builder, the opt-in is:

```sh
CYBERSPACE_INCLUDE_WAYDROID=1 bash scripts/linux/build-tablet-rootfs-v2.sh <new-out-dir> <matching-arm64-bin-dir> <experimental-modules.tar.xz>
```

The default value 0 leaves Android runtime packages out. Version 1.6.3+ds-3~bpo13+1 is pinned, its exact .deb SHA-256 verified after signed Debian Trixie backports APT resolution. No system or vendor images or user account are acquired. Dependencies are installed from authenticated repositories and all versions recorded in existing packages-v2.txt; scope is experimental because backports dependencies are resolved from a live signed index rather than a complete frozen dependency snapshot. Service autostart is disabled; a systemd drop-in refuses startup without per-boot explicit administrator marker, three real external mountpoints and live preflight. The shipped graphical package init/market entries are hidden to avoid auto-download. This is an opt-in runtime implementation, not a Play certification solution.

## Storage and image authorization

The current TB-X304L root filesystem is volatile RAM (~928 MiB measured baseline before runtime package additions). Android system+vendor images and mutable app data are much larger than can responsibly fit in the existing RAM budget. No internal eMMC writes, flash, partition changes, mount or reformat commands are performed by this code. Do not loosen existing archive/peak checks, do not add swap to eMMC, and do not mount internal Android partitions. Device owner currently has no confirmed external OTG/storage path. Without verified storage and adequate live memory the software must remain BLOCKED.

A separate approved external block storage setup would need ext4 or XFS, an independently verified USB or removable SD device, and three distinct nonoverlapping subdirectories bind-mounted at these exact paths, with the modes indicated:

- `/etc/waydroid-extra/images`: **read-only**, root-owned, contains exactly the authorized system.img, vendor.img and manifest.json (expected trusted digests/byte sizes). Do not use sparse/archive images.
- `/var/lib/waydroid`: read/write, root-owned, initial state empty.
- `/home/cyber/.local/share/waydroid`: read/write, owned by the already provisioned cyber user.

These must be real separate mountpoints on the same verified external filesystem (not tmpfs, internal eMMC, root or network mounts). No automatic mounting, formatting, eMMC or remote NFS/USB gadget implementation is included. Host/remote disk exports and USB NCM/ACM transfer would need a separately designed, authenticated block-storage solution; an ACM stream transfer to /run is not persistent block storage and cannot safely hold the images. The current tool intentionally rejects unverified alternative media.

Image manifest example (placeholders deliberately invalid until an authorized matching pair is supplied):

```json
{
  "arch": "arm64",
  "system_type": "VANILLA",
  "authorized": false,
  "provenance": "Trusted authorized producer and exact matching build identifiers",
  "images": {
    "system.img": {"bytes": 0, "sha256": "independently verified expected SHA"},
    "vendor.img": {"bytes": 0, "sha256": "independently verified expected SHA"}
  }
}
```

Use VANILLA initially. GAPPS is accepted only when the owner has a lawfully authorized compatible pair from a trusted supplier and independently verified hash/size metadata. The manifest flag is an explicit administrator declaration, not proof of Google licensing or image system/vendor compatibility. This script verifies hashes and raw ext4/EROFS magic, not filesystem integrity, internal ABI or APK identity. Never self-generate trusted expected hashes from questionable data merely to bypass a mismatch. No proprietary Google image/app bytes are bundled or downloaded by us.

## Manual test entry points (only on verified experimental tablet and separately approved external media)

```sh
# Read-only pair check (works on an ordinary host directory; no runtime claim)
python3 scripts/linux/cyberspace-waydroid.py pair --directory <authorized-image-directory>
# Run the following as the authorized administrator on verified target only;
# ordinary user does not receive sudo privileges from this extension.
/usr/local/sbin/cyberspace-waydroid preflight
/usr/local/sbin/cyberspace-waydroid initialize --confirm-experimental
/usr/local/sbin/cyberspace-waydroid start --confirm-experimental
```

Initialization must be first-time with the exact preinstalled image pair and known package release; no force, reset, OTA, or network download. It executes in a new network namespace, with loopback-only invalid OTA endpoints as defense-in-depth, and verifies `system_ota=None`, `vendor_ota=None`, arm64 and image path afterward. A reviewed upstream service-check revalidates the actual kernel/target, binder, loop/overlay/cgroup, external storage, exact image SHA, available RAM, prerequisites and no preexisting conflicting LXC firewall table or bridge. Minimum **1280 MiB** live MemAvailable after Linux boot and 2 GiB free on external filesystem beyond pre-existing images are conservative experimental estimates, not official minimums. On the present 2 GiB native OS this may be impossible; do not lower the threshold to force a pass. If a module is unavailable, investigate exact measured kernel/modules before starting; the script does not load modules or alter host networking before successful explicit initialization/start.

Only once root service start and actual Android session are verified, as unprivileged cyber user in the existing Wayland session, run `waydroid session start` and `waydroid show-full-ui`; never invoke generic first-run GUI, init, upgrade or image download. No personal account, credential, Play Integrity or certification bypass. Confirm actual Android completed boot, app launch, physical input, memory/thermal load, audio, network, stop, and original recovery. Stop user session before `/usr/local/sbin/cyberspace-waydroid stop`. Only after service and container stopped can owner safely detach external storage. Preserve fallback. The upstream container setup may change host iptables/nft networking once explicitly started; require dedicated experiment without existing LXC table/bridge, verify exact clean teardown.

## Proven and remaining

- Signed ARM64 Debian APT resolution actually succeeded: Waydroid 1.6.3+ds-3~bpo13+1, python3-gbinder 1.3.1+ds-2~bpo13+1, libgbinder1 and LXC.
- Signed runtime package downloaded/extracted and inspected only; SHA-256 6557766c91acd5d22d8949da4828a8369b997a53ec08f145189b756595c0056f. It ships systemd + DBus service, auto-enable postinst, graphical init and market launchers; guard/disable and hiding are deliberate. dnsmasq-base, nftables, iproute2 and PipeWire Pulse path required by upstream networking/media.
- Simulated package closure current signed stable+backports 417 base → 458 opt-in; +41 package entries, additional declared installed size 48,952 KiB and package downloads 11,965,328 B. This is not measured rootfs/archive peak, and the empty-status solver overcounts essential packages; do not infer physical capacity.
- 15 synthetic guard cases PASS; actual cloud preflight blocked as designed. Cloud host x86_64 kernel has CONFIG_ANDROID_BINDER_IPC unset, no binderfs/KVM device and user namespace creation denied. No Android or GApps boot/installation has been tested.
- QEMU and virtual hardware proof, when available, is separate from the Lenovo kernel/device, not acceptance of Android GApps or touch/audio/GPU.
- Full rootfs package build and boot artifact require matching new kernel, CI, external storage proof, and device testing; source extension alone is not flashable.
- Google Play functionality requires actual authorized system APK signer identity, real Google app launch and supported Play environment; no account sign-in or spoofing by the agent. Do not claim compatibility based on package names, hash, initial preflight or service liveness.

Official sources: https://packages.debian.org/trixie-backports/waydroid ; https://docs.waydro.id/faq/using-custom-waydroid-images ; https://docs.waydro.id/usage/waydroid-command-line-options ; https://github.com/waydroid/waydroid/blob/1.6.3/tools/actions/initializer.py ; https://github.com/waydroid/waydroid/blob/1.6.3/tools/config/__init__.py ; https://support.google.com/googleplay/answer/7165974 .
