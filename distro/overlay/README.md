# distro/overlay/ — Static Baseline Overlay Templates

These files are baseline configuration templates copied into the isolated
`virtual-x86_64` Debian 13 (`trixie`) staging rootfs by
`scripts/linux/build-virtual.sh`.

## Contents

- `etc/hostname`: default VM hostname (`cyberdeck-virtual`).
- `etc/hosts`: loopback-only hosts file (no private/home network addresses).
- `etc/fstab`: QEMU direct-boot raw ext4 `/dev/vda` root and bounded `/tmp` tmpfs.
  Do **not** reuse on `tablet-tbx304l`.
- `etc/issue`, `etc/issue.net`, `etc/motd`: minimal console identification banners.
- `etc/cyberdeck/build-metadata.template`: key-value template rendered to
  `/etc/cyberdeck-build` at build time with real build metadata (never shipped
  with unresolved `<...>` placeholders).
- `etc/systemd/journald.conf.d/10-cyberdeck-bounded.conf`: bounded journal limits
  for 2 GB RAM targets.
- `etc/initramfs-tools/modules`: requests `virtio_pci`, `virtio_blk`, and `ext4`
  in the generated initramfs (when built as modules).

## Invariants

- Zero passwords, SSH keys, device IDs, MAC addresses, or network credentials.
- Does **not** replace `/etc/os-release` (preserves Debian 13 `trixie` identity).
- Does **not** configure autologin or unauthenticated network services.
- All text files use LF line endings.
