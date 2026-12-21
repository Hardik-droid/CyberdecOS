# Debian Packaging Recipe Draft (`cyberdeck-telemetry`)

**Status:** `UNTESTED_ON_LINUX` (created on Windows 11 Home; no `.deb` build, `lintian`, `dpkg-deb`, `readelf`, `ldd`, or `systemd-analyze verify` run has executed yet).

## Scope

Packages the Phase 04 Rust workspace binaries for Debian 13 (`trixie`) `glibc` targets:

- `/usr/bin/cyberdeckd` (from `crates/daemon`, statically linking `cyberdeck-core` and `cyberdeck-protocol`)
- `/usr/bin/cyberdeckctl` (from `crates/ctl`, statically linking `cyberdeck-core` and `cyberdeck-protocol`)
- `/usr/lib/systemd/system/cyberdeck-daemon.service` (copied from `distro/packages/cyberdeck-daemon.service`; Debian 13 `trixie` uses merged-`/usr` paths)

`cyberdeck-core` and `cyberdeck-protocol` are Rust library crates compiled into `cyberdeckd` and `cyberdeckctl`; no separate shared library package is produced.

## Files

- `control` — Source and binary package metadata (`Architecture: any`, `${shlibs:Depends}`, `${misc:Depends}`, `passwd`, `Recommends: systemd`). Zero hardcoded passwords or personal email addresses.
- `rules` — Draft `debhelper` makefile mapping `DEB_HOST_ARCH` strictly (`amd64` -> `x86_64-unknown-linux-gnu`, `arm64` -> `aarch64-unknown-linux-gnu`) and building with `--release --locked --offline`.
- `postinst` — Creates unprivileged system account `cyberdeck:cyberdeck` (`--no-create-home`, `/nonexistent`, `/usr/sbin/nologin` or `/bin/false`, zero login password). Leaves `/run/cyberdeck` creation (`0750`) and socket permissions (`0660` via `UMask=0117`) to systemd `RuntimeDirectory=cyberdeck`.
- `prerm` — Standard Debian Policy action guard plus `#DEBHELPER#` hook for `dh_installsystemd`.
- `postrm` — Standard Debian Policy action guard plus safe symlink-checked `rmdir /run/cyberdeck` on `purge`. Retains system user/group per Debian Policy.

## Required Pre-Build Steps on Linux

Before running `dpkg-buildpackage` inside an isolated native Linux staging checkout (never on an NTFS mount):

1. Pin Debian 13 `trixie` packages (`debhelper`, `dpkg-dev`, `cargo`, `rustc`) and verify `Cargo.lock` + vendored crate sources (for `--offline`) in Phase 01/02. Note `rust-toolchain.toml` pins `rustc 1.97.1`; confirm Debian `trixie`'s packaged `rustc` version satisfies crate requirements or provide a verified pinned toolchain in the builder.
2. Copy `distro/packages/debian/` to `debian/` in the staging checkout and create:
   - `debian/source/format` containing `3.0 (native)`
   - `debian/changelog` using `dch --create` with the authorized release version and maintainer identity (do not commit personal emails)
3. Update `Maintainer:` and set the verified `Standards-Version:` in `debian/control`.
4. Set executable bits on Linux (Windows checkouts do not preserve POSIX mode bits):
   ```bash
   chmod 0755 debian/rules debian/postinst debian/prerm debian/postrm
   ```

## Linux Verification Commands (Separate Per Architecture)

### Virtual target (`amd64`)

```bash
dpkg-buildpackage -us -uc -b -aamd64
dpkg-deb --info ../cyberdeck-telemetry_*_amd64.deb
dpkg-deb --contents ../cyberdeck-telemetry_*_amd64.deb
readelf -h target/x86_64-unknown-linux-gnu/release/cyberdeckd
readelf -d target/x86_64-unknown-linux-gnu/release/cyberdeckd
ldd target/x86_64-unknown-linux-gnu/release/cyberdeckd
lintian ../cyberdeck-telemetry_*_amd64.deb
systemd-analyze verify distro/packages/cyberdeck-daemon.service
```

### Tablet target (`arm64` — independent build only after Phases 10-12)

```bash
# Requires verified aarch64-linux-gnu cross-linker and arm64 sysroot/debhelper setup.
dpkg-buildpackage -us -uc -b -aarm64
dpkg-deb --info ../cyberdeck-telemetry_*_arm64.deb
readelf -h target/aarch64-unknown-linux-gnu/release/cyberdeckd
readelf -d target/aarch64-unknown-linux-gnu/release/cyberdeckd
```

### Guest runtime verification (Debian 13 VM)

```bash
sudo dpkg -i cyberdeck-telemetry_*_amd64.deb
sudo systemctl status cyberdeck-daemon.service
ls -ld /run/cyberdeck
ls -l /run/cyberdeck/control.sock
# Confirm non-group user is denied access, then test authorized cyberdeck group member:
cyberdeckctl ping
cyberdeckctl status --json
sudo systemctl restart cyberdeck-daemon.service
cyberdeckctl status --json
# Compare memory_total_bytes and uptime_seconds against /proc/meminfo and /proc/uptime.
```

Authorized non-root session users (for example `cyber`) must be added explicitly to group `cyberdeck` (`usermod -aG cyberdeck cyber`) during image assembly or administration; the package does not grant world access to `/run/cyberdeck/control.sock`.
