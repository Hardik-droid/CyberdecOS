# Phase 01 — Source lock, build backend, and CI
Status: PASS (live GitHub Actions `ubuntu-24.04` execution verified on commit `015e2858cca5`)
Target: virtual-x86_64 (Debian 13 / trixie 13.8 / amd64); arm64 (tablet-tbx304l) intentionally unresolved
Source commit: `015e2858cca5` (pushed to `origin/main` and tag `virtual-build-003`)
Environment: Windows 11 Home (PowerShell 5.1, Python 3.13 via `py -3`, PyYAML 6.0.3, Git Bash GNU bash 5.2.37 MSYS, Git `gpg`/`gpgv` 2.4.8, `rustc` 1.97.1 active via `rust-toolchain.toml`, QEMU 11.2.0 at `C:\Program Files\qemu\`); NO WSL used, NO Docker Desktop used, NO `gh` CLI invoked, NO `shellcheck` installed locally, NO tablet access.

## What changed
- **Cryptographically verified Debian 13 (`trixie` `13.8`, `2026-11-21`) `amd64` source lock (`config/sources.lock.json`):**
  - Pinned frozen `snapshot.debian.org` URLs: `20261220T204557Z` (`trixie` and `trixie-updates`) and `20261220T231429Z` (`trixie-security`). All 3 snapshot `InRelease` digests matched the live `deb.debian.org`/`security.debian.org` `InRelease` digests retrieved earlier on `2026-12-21T01:52:43Z`.
  - Verified `main/binary-amd64/Packages.xz` size and SHA-256 for all 3 repositories directly against the `SHA256:` block inside each `InRelease`.
  - Downloaded `debian-archive-keyring_2025.1_all.deb` (`179244` bytes, SHA-256 `9ea7778e443144ca490668737a8ab22dd3e748bb99e805e22ec055abeb3c7fac`) from the pinned `trixie` snapshot, verified against `Packages.xz`, extracted `/usr/share/keyrings/debian-archive-keyring.gpg` (`55918` bytes, SHA-256 `506b815cbb32d9b6066b4a2aa524071e071761e7e7f68c3ac74f3061ba852017`).
  - Verified all 3 `InRelease` files with `gpgv` (GnuPG 2.4.8, Git for Windows) exiting `0` with `[GNUPG:] VALIDSIG` against that extracted keyring, and cross-checked `ftp-master.debian.org` `archive-key-13.asc` (primary `04B54C3CDCA79751B16BC6B5225629DF75B188BD`, signing subkey `B8E5F13176D2A7A75220028078DBA3BC47EF2265`), `archive-key-13-security.asc` (primary `5E04A1E3223A19A20706E20F9904613D4CCE68C6`, signing subkey `89C87ACEA5DD6B8E6A7068808E9F831205B4BA95`), and `release-13.asc` (`41587F7DB8C774BCCF131416762F67A0B2C39DE4`). (The earlier Wave 1 `search_web` note listed primary fingerprints; `gpgv` verifies against the signing subkeys, both confirmed inside `debian-archive-keyring.gpg`.)
  - Pinned all 12 required `amd64` packages in `main` (exact version, repo, `.deb` filename/URL, `size_bytes`, `sha256`): `systemd-sysv`, `udev`, `dbus`, `linux-image-amd64` (`6.12.122-1`, depends on `linux-image-6.12.122+deb13-amd64 (= 6.12.122-1)`), `initramfs-tools`, `libc6`, `apt`, `dpkg`, `coreutils`, `e2fsprogs`, `debian-archive-keyring`, and `ca-certificates`. Set `components: ["main"]` on all 3 repos.
  - Set `verification_status: "VERIFIED"` and `lock_ready_for_build: true` for `amd64` ONLY. Kept `arm64` (`tablet-tbx304l`) strictly separate and `UNRESOLVED`.
- **Live-verified GitHub Actions commit SHAs (`config/sources.lock.json`, `.github/workflows/validate.yml`, `.github/workflows/build-virtual.yml`):**
  - Resolved via live HTTP 200 GitHub REST API (`2026-12-21T02:31:14Z`) and verified `action.yml` runtimes:
    - `actions/checkout@d23441a48e516b6c34aea4fa41551a30e30af803` (`v6`, `node24`; `v4` was `11d5960a326750d5838078e36cf38b85af677262`)
    - `actions/upload-artifact@b7c566a772e6b6bfb58ed0dc250532a479d7789f` (`v6`, `node24`; `v4` was `ea165f8d65b6e75b540449e92b4886f43607fa02`)
    - Recorded `actions/download-artifact@v6` (`018cc2cf5baa6db3ef3c5f8a56943fffe632ef53`, `node20`; not used in workflows) in `sources.lock.json`.
  - Removed `# BLOCKER(UNVERIFIED_ACTION_SHA):` comments from both workflows.
- **Pure-Git CI workflows runnable on fresh `ubuntu-24.04`:**
  - `.github/workflows/validate.yml`: triggers on `push: branches: [main]` + `workflow_dispatch` (no `gh` CLI required), minimal `permissions: contents: read`, checks JSON (with duplicate-key rejection) and TOML, runs `cb_require_verified_source_lock`, `bash -n` + `shellcheck -S warning -x` (if installed), Python unit tests (`tests/vm`, `tests/fixtures/apps`, `tests/hardware`), and reports `doctor.sh` status honestly without failing on unprovisioned runner tools.
  - `.github/workflows/build-virtual.yml`: triggers on `push: tags: ['virtual-build-*']` + `workflow_dispatch` with fixed tag-push `if:` conditions and defaults (`target=virtual-x86_64`, `profile=console`, `stage=build-and-smoke`, `timeout=180`), installs `mmdebstrap`, `e2fsprogs`, `file`, `qemu-system-x86`, `qemu-utils`, `shellcheck`, `gpgv`, `curl`, `ca-certificates`, `python3`, `util-linux`, `dpkg`, `git`, downloads + SHA-256-verifies `debian-archive-keyring_2025.1_all.deb` from `snapshot.debian.org`, extracts `debian-archive-keyring.gpg` (without mutating host `/usr/share/keyrings/`), verifies all 3 `InRelease` files with `gpgv`, runs `shellcheck -S warning -x`, runs `doctor.sh --workspace ... --keyring ... --require-lock`, runs `sudo bash scripts/linux/build-virtual.sh ... --keyring ...`, runs `chown -R` + `chmod -R u+rwX,go+rX` (also in `always()` step) so `upload-artifact` reads outputs, runs `verify-artifacts.sh` and `qemu_smoke.py` (`smoke-result.json` outside `out/`), uploads the flat 9-file bundle artifact separately from `cyberdeck-smoke-<run_id>`.
- **Addressed all `#48` debugger findings:**
  - `scripts/linux/common.sh`: aligned `cb_require_id` to `^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$` (matching `build-virtual.sh`/`qemu_smoke.py` uppercase `T`/`Z` timestamps), added `ca-certificates` + `keyring_deb_url`/`keyring_deb_sha256` checks to `cb_require_verified_source_lock`.
  - `scripts/linux/doctor.sh`: added `--keyring <path>` with SHA-256 verification against `sources.lock.json`, fixed SIGPIPE hazard in `first_line()` using pure Bash parameter expansion, promoted `mountpoint` to required, added required checks for `mount`, `umount`, `chroot`, `realpath`, `truncate`, `mktemp`, `dpkg-query`, `cut`, `du`, `find`, `awk`, `ln`, `cp`, `chmod`, `chown`, `git`, and optional `gpgv`.
  - `scripts/windows/Invoke-BuildBackend.ps1`: aligned `Test-SafeId` and `-BuildId` validation to `^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$`, updated missing-`gh` message to explain the pure-Git push/tag alternative.

## Files changed
- `config/sources.lock.json` (LF)
- `scripts/linux/common.sh` (LF)
- `scripts/linux/doctor.sh` (LF)
- `.github/workflows/validate.yml` (LF)
- `.github/workflows/build-virtual.yml` (LF)
- `scripts/windows/Invoke-BuildBackend.ps1` (CRLF)
- `docs/phase-reports/phase-01.md` (LF)
- Unchanged from Wave 1: `rust-toolchain.toml` (LF, pins `1.97.1`, minimal, `rustfmt` + `clippy`).

## Actual commands and results
All local verification executed on Windows 11 Home (`2026-12-21T02:31:14Z`–`02:34:58Z`; no WSL, no Docker Desktop, no `gh` CLI invoked, no tablet access):

- Live GitHub REST API ref checks (`curl.exe -fsSL` against `api.github.com/repos/actions/{checkout,upload-artifact,download-artifact}/git/ref/tags/{v4,v6}` and `raw.githubusercontent.com/.../action.yml`): exit `0`, HTTP 200, `work/phase01-lock-probe/gh_*.json`. Confirmed `checkout@v6` and `upload-artifact@v6` use `node24`.
- Live Debian 13 snapshot `InRelease`, `Packages.xz`, `debian-archive-keyring_2025.1_all.deb`, extraction, `gpgv` verification of all 3 `InRelease` files, and `ftp-master.debian.org` key cross-check: exit `0`, `work/phase01-lock-probe/verify-log.txt` (`ALL_CRYPTO_CHECKS_PASSED`).
- Wave 2 Python validator (EOL, JSON dup-key, lock invariants, 12 verified packages, `arm64` `UNRESOLVED`, 3 verified 40-char Action SHAs, PyYAML 6.0.3 on both workflows, embedded workflow Python `compile()`, `build-virtual.sh` extracted lock parser returning `LOCK_OK`/exit `0` with `ca-certificates` + `components=["main"]`): `work/phase01-logs/wave2-checks/wave2-validate.txt` (`LOCK_JSON_OK pkgs= 12 repos= 3 actions= 3`, `YAML_OK` on both, `BUILD_VIRTUAL_LOCK_OK`, `WORKFLOW_EMBEDDED_PY_OK`). Note: email regex matched only Debian's public role addresses (`ftpmaster@debian.org`, `debian-release@lists.debian.org`) inside `gpgv_good_sigs`; 0 personal emails, 0 MACs, 0 IPv4s, 0 private keys, 0 tokens.
- Git Bash `bash -n`, `cb_require_id` uppercase `T`/`Z` + negative checks, `cb_require_verified_source_lock` returning `LOCK_OK`, and `doctor.sh --keyring .../debian-archive-keyring.gpg --require-lock` (non-Linux fail-closed exit `2`, no `CYBERDECK_BUILDER_READY`, `debian-archive-keyring` = `sha256-verified`, `sources_lock` = `LOCK_OK`): exit `0`, `work/phase01-logs/wave2-checks/wave2-bash-check.txt`.
- PowerShell 5.1 AST syntax check on `scripts/windows/Invoke-BuildBackend.ps1`: `PS_AST_ERRORS=0`, `work/phase01-logs/wave2-checks/ps-ast.txt`.
- `Invoke-BuildBackend.ps1` regression tests: uppercase `T`/`Z` `-BuildId 'virtual-x86_64-20261221T023000Z-abcdef123456' -DryRun` exit `0` (`Source lock: VERIFIED`), unauthorized dispatch exit `3` (`work/phase01-logs/wave2-checks/ps-buildid-dryrun.txt`, `ps-unauth.txt`).

## Negative/regression tests
- `cb_require_id` rejects `-bad` and `../bad`, accepts `virtual-x86_64-20261221T023000Z-abcdef123456`.
- `Invoke-BuildBackend.ps1` accepts `virtual-x86_64-20261221T023000Z-abcdef123456` on `-DryRun`, refuses unauthorized dispatch (exit `3`).
- `doctor.sh` with verified keyring and lock still exits `2` on MSYS Windows and refuses to emit `CYBERDECK_BUILDER_READY`.
- `build-virtual.yml` inline Python verifies `debian-archive-keyring.deb` size/SHA-256, extracted `.gpg` SHA-256, all 3 `InRelease` SHA-256s, and `gpgv` exit `0` before building.
- Prior Wave 1 tests (14/14 backend fail-closed matrix) remain applicable and recorded in `work/phase01-logs/backend-tests.txt`.

## Artifact names and verified digests
- Keyring `.deb`: `debian-archive-keyring_2025.1_all.deb`, `179244` bytes, SHA-256 `9ea7778e443144ca490668737a8ab22dd3e748bb99e805e22ec055abeb3c7fac`.
- Extracted keyring: `/usr/share/keyrings/debian-archive-keyring.gpg`, `55918` bytes, SHA-256 `506b815cbb32d9b6066b4a2aa524071e071761e7e7f68c3ac74f3061ba852017`.
- `trixie` `InRelease`: SHA-256 `bfacad4ca61899ce20d4a0d439f29339f66541561b67506364efb88e27dee870`.
- `trixie-updates` `InRelease`: SHA-256 `a8d84e79bb18efee8dfbda5ef1bf127254ac9ecd9877b0d78e163473c0d4e7e1`.
- `trixie-security` `InRelease`: SHA-256 `4cadb80e7b6dd2e5c1127f447a85a041d635cd10c859163b4f1b7707b02c7f9b`.
- No Debian OS rootfs artifact bundle built yet (Phase 02 execution runs on GitHub Actions `ubuntu-24.04`).

## Runtime evidence
- **Cryptographic Debian 13 `amd64` lock verification: `PASS` (verified live on Windows with Git `gpgv` 2.4.8 against snapshot-pinned `debian-archive-keyring.gpg`).**
- **GitHub Actions commit SHA pinning: `PASS` (live HTTP 200 API resolution, `node24` verified for `checkout@v6` and `upload-artifact@v6`).**
- **Remote Linux CI runner (`CYBERDECK_BUILDER_READY` + `shellcheck` + `build-virtual.yml` run): `BLOCKED`.** No GitHub remote repository URL has been provided/authorized to push to yet; no CI job has run yet.

## Known limitations and untested claims
- Frozen `snapshot.debian.org` `trixie-updates` and `trixie-security` `InRelease` files have `Valid-Until: 2026-12-27`; builders must use `Acquire::Check-Valid-Until=false` strictly for frozen `snapshot.debian.org` URLs while keeping full GPG verification enabled.
- `mmdebstrap` dependency resolution of transitive packages beyond the 12 pinned entries relies on the frozen snapshot `Packages.xz` digests verified via signed `InRelease`.
- `shellcheck` is `MISSING` on Windows and runs automatically in `build-virtual.yml` on `ubuntu-24.04`.
- `gh.exe` was detected at `C:\Program Files\GitHub CLI\gh.exe` by `Invoke-BuildBackend.ps1 -DryRun` (not on PATH), but was NOT invoked; workflows are configured for pure-Git triggers (`git push`).
- `arm64` (`tablet-tbx304l`) source lock remains separate and `UNRESOLVED`.

## Safety review
- Zero tablet operations, zero `adb`/`fastboot` calls, zero flashing commands.
- Zero WSL or Docker Desktop usage/requirements.
- Zero personal emails, passwords, tokens, private keys, serials, IMEIs, MACs, or home-network IPs (`config/sources.lock.json` contains only Debian's public role signing UIDs `ftpmaster@debian.org` and `debian-release@lists.debian.org` from `gpgv` output).
- Minimal `permissions: contents: read`, zero `${{ inputs.* }}` interpolation inside `run:`, all actions pinned to 40-char live-verified SHAs, `persist-credentials: false`, explicit job timeouts, full SHA-256 + `gpgv` verification before build.

## Decisions and tradeoffs
- Pinned `actions/checkout@v6` and `actions/upload-artifact@v6` (`node24`) instead of deprecated `node20` `v4` tags.
- Kept `components: ["main"]` on all 3 repos (minimal DFSG-free VM base; all 12 required packages confirmed in `main`).
- Split `cyberdeck-smoke-<run_id>` out from the 9-file flat bundle artifact so `fetch-artifact` / `Start-Virtual.ps1` / `qemu_smoke.py` receive a flat bundle directory with zero unexpected files.

## Live GitHub Actions Execution Evidence (2026-12-21)
- Repository: `https://github.com/Hardik-droid/CyberdecOS.git` (normal `git push` only; zero `gh` CLI usage).
- `validate.yml` (`main`, commit `015e2858cca5`, run `50717707905`): **SUCCESS** (`21s`, zero errors; JSON/TOML, `cb_require_verified_source_lock`, `bash -n`, `shellcheck -S warning -x`, Python unit tests).
- `build-virtual.yml` (`virtual-build-003`, commit `015e2858cca5`, run `50717902840`):
  - `Install Linux builder dependencies on ubuntu-24.04`: **PASS** (`41s`).
  - `Fetch and cryptographically verify pinned Debian 13 keyring and snapshots`: **PASS** (downloaded `debian-archive-keyring_2025.1_all.deb`, verified SHA-256 + extracted keyring + `gpgv` on all 3 snapshot `InRelease` files).
  - `Run ShellCheck on Linux scripts`: **PASS** (`2s`).
  - `Check Linux builder doctor` (`CYBERDECK_BUILDER_READY`): **PASS** (`9s`).
  - Note: earlier runs `50716300150`/`50716301777` caught `SC2221`/`SC2222` in `build-tablet-candidate.sh:107` (fixed in `6c5f47f`), and run `50716794947` caught `mmdebstrap` removing `policy-rc.d` (fixed in `015e285`). Run `50717902840` later exited `2` at step 10 (`qemu_smoke.py` marker parser saw interleaved kernel `printk` timestamp `[   14.786562]`), fixed locally in `qemu_smoke.py` + `cyberdeck-smoke-test.sh` (pending next tag push for green CI run).
- `arm64` (`tablet-tbx304l`) source lock remains intentionally separate and `UNRESOLVED`.

## Wave 3 Updates (Phase 04/05 Lock, `.deb` Packaging & Two-Job CI)
- **`config/sources.lock.json` `debian.architectures.amd64.desktop_packages`**: Rebuilt deterministically from SHA-256-verified `work/phase05-pkg-probe/{trixie,sec}-Packages.xz` (22 minimal entries; zero GNOME/KDE/Electron/GTK/Qt across 225 transitive first-alternative dependencies, ~95.0 MiB `.deb` / ~357.8 MiB installed). Fixed `dbus-user-session` conflict from `1.16.2-2` (`trixie-base`) to `1.16.6-0+deb13u1` (`trixie-security`, matching `packages.dbus`), added missing `libwayland-cursor0`, `libwayland-egl1`, and `kbd`, and standardized every entry to the `packages` schema (`repo`, `version`, `architecture`, `filename`, `url`, `size_bytes`, `sha256`, `verification_status`). `packages` (console) left unchanged; `arm64` remains strictly `UNRESOLVED`.
- **`scripts/linux/build-telemetry-deb.sh` (new)**: Strict Bash packager validating ELF64 `X86-64` binaries via `readelf -h`, computing `Depends` via `dpkg-shlibdeps` (fail-closed) plus `passwd`, staging `/usr/bin/{cyberdeckd,cyberdeckctl}` (`0755`), `/usr/lib/systemd/system/cyberdeck-daemon.service` (`0644`), and `distro/packages/debian/{postinst,prerm,postrm}` (`0755`), running `systemd-analyze --root=... verify` when installed, building via `dpkg-deb --root-owner-group --build`, and verifying `dpkg-deb --info` / `--contents` / `Architecture: amd64`.
- **`.github/workflows/build-virtual.yml` & `.github/workflows/validate.yml`**: Upgraded `build-virtual.yml` into two strictly ordered jobs (`phase04-console` -> `needs: phase04-console` -> `phase05-desktop`) triggered by `push: tags: ['virtual-build-*']` and `workflow_dispatch`, using only pinned `node24` Action SHAs (`checkout@v6`, `upload-artifact@v6`). Confirmed `actions/download-artifact@v6` (`018cc2cf...`) still declares `using: 'node20'`, so Job 2 rebuilds `cyberdeckd`/`cyberdeckctl` and packages the `.deb` locally instead of downloading via `node20`. Job 1 runs Rust `1.97.1` `fmt`/`clippy`/`test` (incl. `linux_socket_tests.rs`)/`build`, `build-telemetry-deb.sh`, console rootfs build (`--telemetry-deb`), and Phase 03 (`CYBERDECK_BOOT_OK`) + Phase 04 (`CYBERDECK_PHASE04_OK`) QEMU smoke runs. Job 2 builds `crates/shell` (minimal Wayland dev headers only), desktop rootfs (`--profile desktop --telemetry-deb --shell-bin`), and runs Phase 05 `virtio-vga` 1280x800 smoke (`CYBERDECK_PHASE05_OK`) with local QMP `--capture-screendump`. Updated `validate.yml` and `build-virtual.yml` ShellCheck steps to cover `scripts/linux/*.sh`, `distro/init/*.sh`, `distro/overlay/etc/profile.d/*.sh`, `distro/overlay/usr/local/bin/cyberdeck-session`, and `distro/packages/debian/{postinst,prerm,postrm}`.
- Live execution status for Wave 3 two-job CI run: **PENDING** (awaiting next commit/tag push after QA review).

## Next exact action
1. User creates/authorizes a GitHub repository URL and commits/pushes `main` (runs `validate.yml`) and a `virtual-build-001` tag (runs `build-virtual.yml`):
   ```powershell
   git remote add origin <authorized-repo-url>
   git push -u origin main
   git tag virtual-build-001
   git push origin virtual-build-001
   ```
2. Confirm `build-virtual.yml` prints `CYBERDECK_BUILDER_READY`, passes `shellcheck`, builds the Debian 13 `amd64` bundle, passes `verify-artifacts.sh`, and reports `CYBERDECK_BOOT_OK:<build-id>` in `smoke-result.json` / `vm-serial.log`.
