# Phase 02 — Real Virtual Linux Root Filesystem

Status: PASS
Target: `virtual-x86_64` (`x86_64` / Debian 13 `trixie` `amd64`, `qemu-direct-linux` direct-boot bundle; NOT a standalone ISO and NOT a tablet image)
Source commit: `015e2858cca5` (tag `virtual-build-003` on `https://github.com/Hardik-droid/CyberdecOS.git`)
Environment: Windows 11 Home (PowerShell 5.1), Python 3.13.7 (`py -3`), Git Bash (`C:\Program Files\Git\bin\bash.exe`) for `bash -n` and `--skip-fs-checks` verifier tests only. WSL (`C:\Windows\system32\bash.exe`) was **not** invoked. Docker Desktop was **not** used. `shellcheck`, `mke2fs`, `e2fsck`, `file`, `debootstrap`, and `mmdebstrap` are unavailable on Windows.

## Wave 3 Updates — Dev Login, Phase 04/05 Smoke Units & Profile Split (2026-12-21)

Status: **Offline verified; live Linux build & QEMU Phase 04/05 guest runs PENDING CI push.** (Prior live Phase 02 `console` build `50717902840` evidence below is preserved unchanged.)

### Files Added / Updated
- `distro/init/cyberdeck-dev-login.{service,sh}` (new): cmdline-gated (`cyberdeck.dev_login=1`, `ConditionPathExists=/dev/disk/by-id/virtio-cddevauth`, ordered `Before=getty@tty1.service serial-getty@ttyS0.service cyberdeck-firstboot-password.service`). Reads strictly the first 4096 bytes read-only (zero mounts, zero writes), rejects embedded NULs/blank lines/extra lines/`root`/metacharacters/CR injection, validates `CYBERDECK_DEV_AUTH_V1` + `^cyber:\$(6|y)\$[A-Za-z0-9./$+=_-]+$` with explicit `20..256` length check (avoiding POSIX ERE `RE_DUP_MAX=255` `rc=2` caught by behavioral testing!), pipes line 2 directly into `chpasswd -e` without echoing or logging the hash, writes `/var/lib/cyberdeck/password-initialized`, and emits `CYBERDECK_DEV_LOGIN_CONFIGURED`.
- `distro/init/cyberdeck-phase04-smoke.{service,sh}` (new): cmdline-gated (`cyberdeck.phase04_smoke=1`). Verifies `cyberdeck-daemon.service` active as non-root `cyberdeck` via `/proc/<pid>/status` (works on minimal `console` without `procps`), `/run/cyberdeck` `750:cyberdeck:cyberdeck`, `/run/cyberdeck/control.sock` `660:cyberdeck:cyberdeck`, `nobody` denied, `cyber` runs `ping`/`version`/`apps list`/`status --json` (cross-checked vs `/proc/meminfo`, `/proc/uptime` ±15s, `battery_percent: null`), restart recovery, `systemd-analyze verify` (honestly logged if absent), and emits `CYBERDECK_PHASE04_OK:<build-id> ` or `CYBERDECK_PHASE04_FAIL:<reason> ` (trailing space).
- `distro/init/cyberdeck-phase05-smoke.{service,sh}` (new): cmdline-gated (`cyberdeck.phase05_smoke=1`). Sets up a CI-only non-root `cyber` graphical test session (NO production autologin), checks `XDG_RUNTIME_DIR`, DRM `modes`/`fb0` (`1280x800`), `ldd /usr/bin/cyberdeck-shell`, runs `cage -s` (`WLR_RENDERER=pixman`, `SLINT_BACKEND=winit-software`; prefers DRM `virtio-vga` with honest `headless` fallback if DRM master fails), checks `wayland-0` socket, `foot -- /bin/sleep 2` launch/exit, PipeWire null-sink stream (`pw-cli`/`pw-play`/`pw-cat` honestly reported), `cyberdeck-daemon.service` restart while `cyberdeck-shell` survives, logs real `/proc/uptime`, `/proc/meminfo`, `free -b`, `VmRSS`, `ps -eo pid,user,rss,pcpu,comm`, `systemd-analyze`, optional bounded `grim` PNG, emits `CYBERDECK_PHASE05_OK:<build-id> ` while shell is live, holds 5s for host QMP `screendump`, then tears down cleanly.
- `distro/overlay/etc/profile.d/cyberdeck-session.sh` & `distro/overlay/usr/local/bin/cyberdeck-session`: installed ONLY on `--profile desktop`. Triggers solely on interactive non-root `/dev/tty1` logins (`[ -t 0 ] && [ -t 1 ]`, `id -u != 0`, `tty == /dev/tty1`, `WAYLAND_DISPLAY`/`DISPLAY` unset, `cyberdeck.console=1`/smoke flags absent, `~/.cyberdeck-no-gui` absent, `PROFILE=desktop`). Caps crash restarts at `MAX_RESTARTS=2` (`2s` delay) before printing recovery instructions and dropping to `tty1` shell. Leaves `ttyS0` and `tty2`-`tty6` as plain recovery consoles.
- `scripts/linux/build-virtual.sh`: standardized `--telemetry-deb <path>` (optional on `console`, mandatory on `desktop`) and `--shell-bin <path>` (mandatory on `desktop`, `file` + `readelf -h` `X86-64` check); removed the two broken duplicate `DESKTOP_SPECS` `apt-get install` blocks so `desktop_packages` installs strictly once after `apt-get update` and before `restore_guest_resolv_conf`; installs `cyberdeck-dev-login` + `cyberdeck-smoke-test` on both profiles, `cyberdeck-phase04-smoke` + `cyberdeckd` validation whenever `--telemetry-deb` is passed, and `desktop_packages` + `cyberdeck-shell` + `cyberdeck-session{,.sh}` + `cyberdeck-phase05-smoke` ONLY on `desktop`. Preserves `passwd -l cyber`, `cd_cleanup`, `resolv.conf` restore, `git -c safe.directory`, `chmod 0755/0644`, `rm -f policy-rc.d`, `10#${IMAGE_SIZE_MB}`, and `e2fsck -n -f`. Left `distro/init/cyberdeck-smoke-test.sh` untouched.
- `scripts/linux/verify-artifacts.sh`: explicitly validates optional `manifest.json` `profile` as `"console"` or `"desktop"` without relaxing integrity/hash/size/target checks.
- `tests/vm/test_verify_artifacts.py`: added unit and Git Bash behavioral tests for `profile` validation, `dev-login` (incl. `$6$`, `$y$`, CRLF, `root`, magic, extra line, blank line with/without NUL padding, embedded NUL, extra colon, shell metacharacters, all-NUL), `phase04`/`phase05` smoke units and screendump hold ordering, `desktop` vs `console` isolation, and `SC2155` checks.

### Known Note
- `distro/init/cyberdeck-firstboot-password.service` (outside Wave 3 ownership) currently checks only `ConditionKernelCommandLine=!cyberdeck.smoke=1`. `cyberdeck-dev-login.service` orders `Before=cyberdeck-firstboot-password.service` so dev-login wins cleanly. During headless `cyberdeck.phase04_smoke=1` / `cyberdeck.phase05_smoke=1` runs it may still prompt on `/dev/tty1` in parallel (does not block `phase04`/`phase05` smoke units on serial).

## Live Build and Verification Evidence (2026-12-21)

- GitHub Actions run `50717902840` (`virtual-build-003`, commit `015e2858cca5`, `ubuntu-24.04`):
  - `Build virtual-x86_64 bundle`: **PASS** (`46s`; `mmdebstrap` Debian 13.8 `trixie` `amd64` minbase, `105` installed packages, `linux-image-amd64` `6.12.122-1` / kernel release `6.12.122+deb13-amd64`, `e2fsck -n -f` clean: `13180/65536 files`, `145295/262144 blocks`).
  - `Verify artifact bundle` (`scripts/linux/verify-artifacts.sh`): **PASS** (`1s`).
  - Fix recorded in `015e285`: `mmdebstrap` removes `/usr/sbin/policy-rc.d` at bootstrap end, so `build-virtual.sh` now (re-)installs it unconditionally before `chroot apt-get install` and removes it before `mke2fs`.
  - Future-build improvement added locally in `distro/init/cyberdeck-smoke-test.sh`: trailing space before `\n` on `CYBERDECK_BOOT_OK`/`CYBERDECK_BOOT_FAIL` markers to prevent `journal+console`/`printk` gluing (not yet rebuilt on CI).
- Downloaded artifact ZIP (`cyberdeck-virtual-x86_64-console-50717902840.zip`):
  - Size: `321,247,107` bytes
  - SHA-256: `9e80a0f0d9044253dbe1e026645e2b2fcb9af93e88ce931dda3bff5c332b4f68` (exact match to GitHub digest)
  - Extracted to: `artifacts/virtual-x86_64/virtual-x86_64-20261221T025947Z-015e2858cca5/`
  - Local `py -3 scripts/ci/qemu_smoke.py --verify-only` (`2026-12-21T04:37:58Z`): **PASS** (exit `0`).
- Finalized payload sizes and SHA-256 digests (`manifest.json` + `SHA256SUMS`):
  - `kernel`: `12,199,872` B, `13ded5fca1b02fa7d147024193ada49840330bbd75383be2559ad0d68a49a04b`
  - `initramfs`: `36,699,326` B, `7c905e636a10adeb236add15cc6ac59a498489fd03d43c9bc9f9a29f4c342281`
  - `rootfs.ext4`: `1,073,741,824` B, `e51178e4395c98695efd2deb27b1f49e91beab98ba7604bbd46c98a410991002`
  - `package-manifest.txt`: `3,952` B, `033873716f31635075478c304a95071208439545ffec11337c3bea2c0c8a37bb`
  - `build.log`: `19,999` B, `728df3d4a848a2c7062c7f385e6139001a9ca3d972df0eacaf1e33511c3821d3`
  - `boot-instructions.md`: `1,435` B, `49c84c8cc30cdf077586104a05d4c72055a643278e136fa7d925756a1534ec31`
  - `manifest.json`: `1,610` B, `a414d2e621f6429e87dd1c7501126ee23695e735a6f75588fad41edb2d4e036b`
  - `SHA256SUMS`: `557` B, `f2db2d0e1cb8f3363ab548598dfe14b1939ca2587df20d107cc157f46ed76bb7`
- Note: the extracted bundle's immutable `manifest.json` keeps `verification.vm_boot = "NOT_STARTED"` as written during Phase 02 build; actual Phase 03 boot results are recorded in `STATE.json` and `docs/phase-reports/phase-03.md`.

## Blocker Summary (superseded by live build above)

Linux rootfs build execution is **BLOCKED** pending:
1. An authorized native Linux builder environment (GitHub Actions `ubuntu-24.04` runner or remote Linux host) executing `scripts/linux/build-virtual.sh` with `mmdebstrap`/`debootstrap`, `e2fsprogs` (`mke2fs`, `e2fsck`), `file`, and the snapshot-pinned Debian 13 keyring.
2. As of `2026-12-21T02:35:51Z`, `config/sources.lock.json` is cryptographically `VERIFIED` (`lock_ready_for_build = true`, `trixie` snapshot `20261220T204557Z` / `debian-security` `20261220T231429Z`, `components = ["main"]`, including `ca-certificates`). Both `common.sh`'s `cb_require_verified_source_lock` and `build-virtual.sh`'s lock validator accept the live verified lock and fail closed with `LOCK_NOT_VERIFIED` on an unverified synthetic copy. However, no Linux rootfs build has executed on GitHub Actions yet.

No rootfs image, kernel, initramfs, `manifest.json`, or `SHA256SUMS` artifact was produced or fabricated. Target states remain `build = NOT_STARTED` (awaiting real Linux build), `vm_boot = NOT_STARTED` (Phase 03 gate), and `hardware_boot = NOT_APPLICABLE`.

## What Changed

Implemented the Phase 02 builder script, artifact bundle verifier, baseline guest overlay templates, cmdline-gated smoke-test init templates, and stdlib unit test suite covering the verifier and static contracts:

- `scripts/linux/build-virtual.sh`:
  - Supports `--profile console --out <explicit-output-directory>` plus `--lock`, `--workspace`, `--build-id`, `--image-size-mb`, and `--dry-run`.
  - Strict Bash (`set -euo pipefail`, `IFS=$'\n\t'`, LF endings), sources `scripts/linux/common.sh` when present with self-contained cleanup/logging/mount-tracking guards.
  - Fails closed on non-Linux hosts, unsafe output/workspace paths (never targets host `/` or system directories), non-empty `--out` directories, non-native Linux staging filesystems (`ntfs`/`fuseblk`/`vfat`/`cifs`/`9p`), missing/malformed/unverified `config/sources.lock.json`, keyring SHA-256 mismatch, and unresolved Git `HEAD`.
  - Bootstraps minimal Debian 13 (`trixie`) `amd64` via `mmdebstrap` (preferred) or `debootstrap` (`--variant=minbase`, verified keyring, never `--no-check-gpg` or `--allow-unauthenticated`).
  - Prevents guest service starts during staging via `/usr/sbin/policy-rc.d` (`exit 101`), installs pinned `systemd-sysv`, `udev`, `dbus`, `linux-image-amd64`, and `initramfs-tools` with `--no-install-recommends`, verifies `libc6`/`coreutils`/`apt`/`dpkg`, guest `dpkg --print-architecture == amd64`, and `/sbin/init` -> systemd symlink target.
  - Resolves exactly one installed kernel release from `/lib/modules`, verifies `CONFIG_VIRTIO_PCI`, `CONFIG_VIRTIO_BLK`, and `CONFIG_EXT4_FS` (built-in `=y` or module `=m` with `.ko*` present), regenerates initramfs for that exact kernel release, and checks loadable modules with `lsinitramfs` when available.
  - Applies `distro/overlay/` templates while preserving `/etc/os-release` Debian 13 identity, renders `/etc/cyberdeck-build` with zero remaining placeholders, enables `multi-user.target` and `serial-getty@ttyS0.service`, creates an empty `/etc/machine-id` (fresh instance identity), removes `/var/lib/dbus/machine-id`, creates non-root user `cyber` with a locked password (`passwd -l cyber`; zero hardcoded passwords, zero autologin), installs cmdline-gated `cyberdeck-smoke-test.service`, writes `package-manifest.txt`, unmounts tracked staging virtual filesystems, removes `policy-rc.d` and APT cache before packaging, and asserts `policy-rc.d` is absent.
  - Creates `rootfs.ext4` as a regular file using `truncate` + `mke2fs -t ext4 -L cyberdeck-root -d` (no block devices, no loop mount), runs `e2fsck -n -f` and `file`, writes `boot-instructions.md` (explicitly NOT a standalone bootable ISO), generates real `manifest.json` (`verification.vm_boot = "NOT_STARTED"`, `hardware_boot = "NOT_APPLICABLE"`) and `SHA256SUMS` after finalizing `build.log`, and self-verifies via `scripts/linux/verify-artifacts.sh`.
- `scripts/linux/verify-artifacts.sh`:
  - Validates required direct-boot bundle files (`kernel`, `initramfs`, `rootfs.ext4`, `manifest.json`, `SHA256SUMS`, `boot-instructions.md`, `build.log`, `package-manifest.txt`) and optional post-VM `vm-serial.log`.
  - Embedded Python 3.10+ validator (delimited by `BEGIN`/`END` markers so `tests/vm/test_verify_artifacts.py` tests the exact code) enforces: no symlinks/subdirectories/extra unexpected boot payloads, valid UTF-8 JSON with duplicate-key rejection, no forbidden executable command fields, exact `virtual-x86_64` / `x86_64` / `amd64` / Debian 13 `trixie` / `qemu-direct-linux` / `standalone_iso: false` metadata, non-placeholder `build_id`/`source_commit`/`source_lock_sha256`/`kernel_version`, valid verification enums (`hardware_boot == NOT_APPLICABLE`), no path traversal/absolute paths/duplicates/self-entries, exact disk sizes and SHA-256 digests, strict LF-only `SHA256SUMS` cross-checked against `manifest.json`, and heuristic guard against advertising a raw ext4 bundle as a standalone bootable ISO.
  - Aligned with `scripts/ci/qemu_smoke.py`: optional `vm-serial.log` is permitted on disk post-build without mutating immutable Phase 02 `manifest.json` or `SHA256SUMS`.
  - Runs `file` type checks and read-only `e2fsck -n -f` on Linux; prints honest `SKIP:` when `--skip-fs-checks` is passed or when executed on non-Linux hosts.
- `distro/overlay/`: static baseline templates (`etc/hostname`, `etc/hosts`, `etc/fstab`, `etc/issue`, `etc/issue.net`, `etc/motd`, `etc/cyberdeck/build-metadata.template`, `etc/systemd/journald.conf.d/10-cyberdeck-bounded.conf`, `etc/initramfs-tools/modules`, `README.md`). Zero passwords, keys, or private network addresses; preserves `/etc/os-release`.
- `distro/init/`: `cyberdeck-smoke-test.service` (oneshot, gated on `ConditionKernelCommandLine=cyberdeck.smoke=1`, ordered after `local-fs.target`, `dbus.service`, `systemd-udevd.service`, `PrivateNetwork=yes`, `NoNewPrivileges=yes`), `cyberdeck-smoke-test.sh` (parses metadata without `source`, checks PID 1, `/proc`, `/sys`, D-Bus, udev, Debian 13 `trixie`, `dpkg` arch, kernel release, root mount `ext4`/`/dev/vda`, writable `/run` and `/tmp`, emits `CYBERDECK_BOOT_OK:<build-id>` only after all checks pass), and `README.md`.
- `tests/vm/test_verify_artifacts.py`: stdlib `unittest` suite testing the exact embedded verifier extracted from `scripts/linux/verify-artifacts.sh`, cross-checking compatibility with `scripts/ci/qemu_smoke.py`, checking static contracts/LF endings/security invariants across all owned Linux files, exercising `verify-artifacts.sh` CLI behavior and `bash -n` via Git Bash, and (Wave 2) verifying cross-repo offline pipeline contracts across `config/sources.lock.json`, `scripts/linux/common.sh`, `scripts/linux/build-virtual.sh`, `scripts/linux/verify-artifacts.sh`, `scripts/ci/qemu_smoke.py`, `distro/init/cyberdeck-smoke-test.{service,sh}`, `distro/overlay/etc/fstab`, and `distro/packages/cyberdeck-daemon.service`.

## Files Changed

- `scripts/linux/build-virtual.sh`
- `scripts/linux/verify-artifacts.sh`
- `distro/overlay/README.md`
- `distro/overlay/etc/hostname`
- `distro/overlay/etc/hosts`
- `distro/overlay/etc/fstab`
- `distro/overlay/etc/issue`
- `distro/overlay/etc/issue.net`
- `distro/overlay/etc/motd`
- `distro/overlay/etc/cyberdeck/build-metadata.template`
- `distro/overlay/etc/systemd/journald.conf.d/10-cyberdeck-bounded.conf`
- `distro/overlay/etc/initramfs-tools/modules`
- `distro/init/README.md`
- `distro/init/cyberdeck-smoke-test.service`
- `distro/init/cyberdeck-smoke-test.sh`
- `tests/vm/test_verify_artifacts.py`
- `docs/phase-reports/phase-02.md`

## Actual Commands and Results

Timestamp (UTC): `2026-12-21T02:35:51Z` (Phase 02 CI-readiness & debugger `#49` fixes; prior Wave 2 `2026-12-21T01:52:54Z`, Wave 1 `2026-12-21T01:31:16Z`)

- `py -3 -m py_compile D:\tab\CyberDeckOS\tests\vm\test_verify_artifacts.py`
  - Environment: Windows 11 Home / PowerShell 5.1 / Python 3.13.7
  - Exit code: `0`
  - Evidence path: console output (no separate file persisted)
  - Outcome: `PASS`
- `py -3 -m unittest discover -s D:\tab\CyberDeckOS\tests\vm -p "test_verify_artifacts.py" -v`
  - Environment: Windows 11 Home / PowerShell 5.1 / Python 3.13.7 + Git Bash (`C:\Program Files\Git\bin\bash.exe`)
  - Exit code: `0`
  - Evidence path: console output
  - Outcome: `PASS` — `Ran 33 tests in 2.835s`, `OK (skipped=1)` (symlink test skipped due to Windows unprivileged symlink restriction; includes live verified `sources.lock.json` acceptance + synthetic `UNVERIFIED` fail-closed rejection across both `common.sh` and `build-virtual.sh`, false-ISO mixed-text regression test, and `cd_cleanup` busy-mount refusal test)
- `& 'C:\Program Files\Git\bin\bash.exe' -n` on `scripts/linux/build-virtual.sh`, `scripts/linux/verify-artifacts.sh`, and `distro/init/cyberdeck-smoke-test.sh`
  - Environment: Windows 11 Home / Git Bash
  - Exit code: `0` (all 3)
  - Outcome: `PASS` (syntax check only; not Linux execution)
- `& 'C:\Program Files\Git\bin\bash.exe' -n D:\tab\CyberDeckOS\scripts\linux\build-virtual.sh`
  - Environment: Windows 11 Home / Git Bash
  - Exit code: `0`
  - Evidence path: console output
  - Outcome: `PASS` (syntax check only; not Linux execution)
- `& 'C:\Program Files\Git\bin\bash.exe' -n D:\tab\CyberDeckOS\scripts\linux\verify-artifacts.sh`
  - Environment: Windows 11 Home / Git Bash
  - Exit code: `0`
  - Evidence path: console output
  - Outcome: `PASS` (syntax check only)
- `& 'C:\Program Files\Git\bin\bash.exe' -n D:\tab\CyberDeckOS\distro\init\cyberdeck-smoke-test.sh`
  - Environment: Windows 11 Home / Git Bash
  - Exit code: `0`
  - Evidence path: console output
  - Outcome: `PASS` (syntax check only)
- `shellcheck` on `scripts/linux/*.sh` and `distro/init/cyberdeck-smoke-test.sh`
  - Environment: Windows 11 Home
  - Exit code: not run (`MISSING`)
  - Outcome: `SKIPPED` — `shellcheck` is not installed on this Windows host
- `bash scripts/linux/build-virtual.sh --profile console --out <dir>`
  - Environment: Linux builder required
  - Exit code: not run
  - Outcome: `BLOCKED` — requires verified Phase 01 `config/sources.lock.json` and authorized Linux builder
- `file` and `e2fsck -n -f` on a built `virtual-x86_64` bundle
  - Environment: Linux builder required
  - Exit code: not run
  - Outcome: `BLOCKED` — no built artifact exists yet

## Negative / Regression Tests

Covered in `tests/vm/test_verify_artifacts.py` using synthetic temp-directory fixtures only (no fake OS artifacts persisted):
- Phase 02 CI-readiness & debugger `#49` fixes (`2026-12-21T02:35:51Z`):
  - `scripts/linux/build-virtual.sh`: added `--keyring <file>` (SHA-256 verified against `debian.keyring_sha256`), required `ca-certificates` + `--include=ca-certificates` + `components` derived strictly from the `suite=="trixie"` repository entry (failing if absent/duplicate), enforced `lock_ready_for_build: true`, `signature_verified: true`, `inrelease_sha256`, and HTTPS URLs, enabled scoped `Acquire::Check-Valid-Until=false` **only** when all repos are frozen `https://snapshot.debian.org/` URLs (GPG stays enforced), passed `git -c safe.directory="${REPO_ROOT}"` (and added `git` to required host tools), installed/restored dereferenced temporary `/etc/resolv.conf` around `chroot apt-get` calls (avoiding `ubuntu-24.04` dangling stub symlink), added `cd_chroot` (`env PATH=/usr/sbin:/usr/bin:/sbin:/bin`), moved `lsinitramfs` check inside guest chroot (fail-closed if missing), verified guest `id`/`useradd`/`passwd`/`bash`/smoke tools, guarded empty `APT_VALID_UNTIL_OPTS` array under `set -u`, used `nullglob` loops for cache cleanup, fixed `10#${IMAGE_SIZE_MB}` octal parsing, validated `BUILD_ID` against `^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$`, and `chmod 0755 "${OUT_DIR}"` + `chmod 0644` on all 8 output files for non-root CI `upload-artifact`.
  - `scripts/linux/verify-artifacts.sh`: aligned `BUILD_ID_RE` to `^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$` and tightened ISO-claim check per occurrence (preventing `"not a standalone"` elsewhere in the doc from masking a positive `"standalone bootable ISO"` claim, stripping Markdown emphasis/backticks).
  - `tests/vm/test_verify_artifacts.py`: added `ca-certificates` and CI-readiness invariants, updated lock contract test to verify both live verified `config/sources.lock.json` acceptance AND synthetic `UNVERIFIED` fail-closed rejection, and added mixed-text false-ISO regression test.
- Wave 2 cross-repo contract suite (`TestCrossRepoPipelineContracts`) added 8 tests verifying LF endings across all 9 pipeline files, `cyberdeck.smoke=1` and `CYBERDECK_BOOT_OK:` alignment, `/dev/vda` + `ext4` alignment, artifact contract constant parity with `scripts/ci/qemu_smoke.py`, required Debian 13 `amd64` packages + separate `arm64` lock flag, both `common.sh` and `build-virtual.sh` Python lock validators plus `cb_`/`cd_` prefix isolation, `cyberdeck-daemon.service` non-root + socket + systemd hardening, and zero forbidden flash/standalone-ISO claims.
- Review fix (`#23`): hardened `cd_cleanup` in `scripts/linux/build-virtual.sh` so that if `mountpoint` is unavailable, a tracked mount escapes `${STAGING_ROOT}`, or a tracked mount remains active after `umount`, cleanup logs an error, returns nonzero, and **refuses** to delete `${STAGING_ROOT}` (and uses `rm -rf --one-file-system --` when safe). Added `mount`, `umount`, and `mountpoint` to required tools and added `test_cleanup_refuses_delete_when_mounts_active_or_unverified` (static + Git Bash behavioral simulation).
- Initial test run caught a false positive where a comment mentioning `--allow-unauthenticated` tripped the raw substring check; fixed the static test to strip `#` comment lines before scanning executable code lines.
- Verified rejection of: each missing required file, extra unexpected payloads (`cyberdeck.iso`, `board.dtb`, `extra.img`, `notes.txt`, `.hidden`), unexpected subdirectory, malformed JSON / non-object / duplicate JSON keys, wrong `schema_version` (`2`, `True`), wrong target/arch/debian_arch/distribution/release/suite/boot_method, `standalone_iso: true`, `hardware_boot: "PASS"`, placeholder `build_id`/`source_commit`/`source_lock_sha256`/`kernel_version`, forbidden executable manifest keys (`flash_command`, `command`, `exec`, `shell`), path traversal and absolute/hidden/whitespace names, duplicate manifest entries, self-referential `manifest.json`/`SHA256SUMS` entries, tampered payload digest/size, `manifest.json`/`SHA256SUMS` disagreement, CRLF line endings in `SHA256SUMS`, missing `manifest.json` line in `SHA256SUMS`, and false standalone-ISO claim in `boot-instructions.md`.
- Verified Git Bash CLI exits: valid bundle `--skip-fs-checks` (`0`, prints honest `SKIP:`), tampered payload (`1`), missing arg (`2`), unknown flag (`2`), nonexistent dir (`1`).
- Note: `test_symlink_rejected_when_supported` was skipped because unprivileged Windows prohibits creating symlinks.

## Artifact Names and Verified Digests

None. No Debian 13 rootfs, kernel, initramfs, `rootfs.ext4`, `manifest.json`, or `SHA256SUMS` bundle has been built.

## Runtime Evidence

None. `vm_boot` is `NOT_STARTED` (Phase 03). `hardware_boot` is `NOT_APPLICABLE`.

## Known Limitations and Untested Claims

- `scripts/linux/build-virtual.sh` lock parser was verified offline (`2026-12-21T02:35:51Z`) to accept the live cryptographically verified `config/sources.lock.json` AND fail closed with `LOCK_NOT_VERIFIED` on an `UNVERIFIED` copy (matching `scripts/linux/common.sh`'s `cb_require_verified_source_lock`).
- `scripts/linux/build-virtual.sh` has not yet been executed on Linux (`mmdebstrap`/`debootstrap`, `chroot`, `update-initramfs`, `mke2fs -t ext4 -d`, `e2fsck -n -f`, `file`, `lsinitramfs`).
- `distro/init/cyberdeck-smoke-test.sh` and `.service` have not yet booted inside systemd on QEMU.
- `shellcheck` has not been run locally.

## Safety Review

- No tablet access, no `adb`/`fastboot` invocation, no flashing or block-device operations.
- No WSL or Docker Desktop usage; no host `/` targeting.
- Zero hardcoded passwords, SSH keys, tokens, emails, MACs, serials, IMEIs, or real network addresses in any overlay, init template, script, or test.
- `build-virtual.sh` enforces signed APT verification (never `--no-check-gpg` or `--allow-unauthenticated`), fails closed on unverified lock files, guards service starts with `policy-rc.d` and removes it before packaging, and explicitly warns that `virtual-x86_64` bundles are raw ext4 QEMU direct-boot artifacts (NOT standalone ISOs and NOT tablet images).
- `cyberdeck-smoke-test.service` is gated on `ConditionKernelCommandLine=cyberdeck.smoke=1` and runs with `PrivateNetwork=yes` and `NoNewPrivileges=yes`.

## Decisions and Tradeoffs

- Embedded the Python 3.10+ validator directly inside `scripts/linux/verify-artifacts.sh` (between `BEGIN`/`END` markers) to stay strictly inside owned file paths without adding sibling modules, while allowing `tests/vm/test_verify_artifacts.py` to execute the exact verifier logic directly.
- Treated `vm-serial.log` as an optional post-build file excluded from immutable Phase 02 `manifest.json` and `SHA256SUMS` entries to match `scripts/ci/qemu_smoke.py` and keep Phase 02 digests immutable across Phase 03 smoke runs.
- Used `mke2fs -t ext4 -d` on a regular file created with `truncate` to avoid privileged loop mounts and reduce host-device risk.
- Kept `source_commit` derived strictly from `git rev-parse` (failing closed if HEAD does not exist) rather than fabricating a commit string.

## Next Exact Action

1. Complete and verify Phase 01 (`config/sources.lock.json` pinned & `VERIFIED` for Debian 13 `trixie` `amd64`, plus `scripts/linux/common.sh` and a ready Linux builder printing `CYBERDECK_BUILDER_READY`).
2. Align `build-virtual.sh`'s lock parser if Phase 01 introduces any field name differences, run `shellcheck` on all `.sh` files, then execute on the Linux builder:
   ```bash
   bash scripts/linux/build-virtual.sh --profile console --out <explicit-output-directory>
   bash scripts/linux/verify-artifacts.sh <explicit-output-directory>
   ```
3. Only after Phase 02 Linux verification passes, proceed to Phase 03 (`qemu_smoke.py` boot gate).
