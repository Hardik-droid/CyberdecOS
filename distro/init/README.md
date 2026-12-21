# distro/init/ — Guest Init & Smoke-Test Templates

Contains the noninteractive one-shot boot verification service used during
automated QEMU direct-boot smoke testing (Phase 03).

## Files

- `cyberdeck-smoke-test.service`: systemd oneshot unit installed to
  `/etc/systemd/system/cyberdeck-smoke-test.service`.
  - Gated on `ConditionKernelCommandLine=cyberdeck.smoke=1`.
  - On normal boots without `cyberdeck.smoke=1`, systemd skips this unit.
  - Ordered after `local-fs.target`, `dbus.service`, and `systemd-udevd.service`.
  - Outputs to `journal+console` so QEMU serial capture receives the result.
- `cyberdeck-smoke-test.sh`: installed to
  `/usr/local/lib/cyberdeck/smoke-test.sh` (mode `0755`).
  - Parses `/etc/cyberdeck-build` and `/etc/os-release` as plain `KEY=VALUE`
    data (never `source`s untrusted files).
  - Verifies PID 1 is `systemd`, `/proc` and `/sys` are mounted, `dbus.service`
    and its system socket are active, `systemd-udevd.service` and `/run/udev`
    are active, OS is Debian 13 (`trixie`), `dpkg --print-architecture` matches
    metadata, `uname -r` matches `KERNEL_VERSION` when present, root mount is
    `ext4` (and `/dev/vda` for `virtual-x86_64`), `/run` is writable, and `/tmp`
    scratch write/read succeeds.
  - Emits `CYBERDECK_BOOT_OK:<build-id>` on stdout/console **only** after every
    check passes. Emits `CYBERDECK_BOOT_FAIL:<reason>` and exits nonzero on
    any failure.

## Security Notes

- No autologin, no default password, no root network access, no arbitrary
  command execution.
- Runs with `PrivateNetwork=yes` and `NoNewPrivileges=yes`.
- Phase 09 release builds must keep test-only units disabled on normal boots.
