# CyberspaceOS Phase 16: Workspace + Touch Home candidate

Target: Lenovo TB-X304L, MSM8917 ARM64, 2 GiB RAM, 1280×800 Goodix touch. This is an original mobile-inspired Linux UI, not Apple iOS and does not contain Apple assets. Source baseline is Phase 15 commit c4d4a90. Physical rollback stays p14b-b07.

**Status: cloud-validated native shell candidate; no ARM64 image or device acceptance yet.** The dedicated CI workflow builds Debian 13 ARM64, Rust/Slint, Labwc, Waybar and Cage recovery firstboot, matching kernel modules and paired RAM-only boot. It gates packaging on hash checks, boot image safety verification and measured RAM budget. It also builds headless desktop screenshots. CI success is not device proof. Cloud x86_64 Rust compilation and native Slint software-rendered touch smoke now pass.

## Changes

Cloud usability update: large always-reachable Apps/Controls buttons; independent filtered library and Home model; stable search viewport; explicit Close and Clear; readable light-theme labels; pinned working native apps; feedback for launch failure; no fake secure Lock; unsupported hardware labels are N/A and unsafe/untested rotation/profile controls are disabled. The native fallback dock is rendered and tested; the external Waybar still requires real compositor validation.

- Responsive, scrollable app grid, large controls, rounded dock, live clock, real installed XDG application discovery and existing native CyberDeck modules. Persistent Waybar Home focuses the current launcher rather than spawning more. Poweroff/restart require a second tap.
- Correct Debian `imv-wayland` executable; include Cage firstboot, wlrctl, wlr-randr and session dispatcher. Install matching kernel modules and daemon unit. Root remains locked.
- Require one matched Phase 16 boot+rootfs artifact; the old p14-final-b03 image contains a different rootfs hash. Each candidate's initramfs pins its exact rootfs digest and conservative measured size budget; live MemAvailable check remains. No eMMC mount, no flash.

## Build

Push branch `phase16-touch-home` and open the GitHub Actions workflow `build-phase16-touch-home`. After both jobs succeed, download `cyberdeck-p16-arm64-<run_id>` and review `p16-screenshots-<run_id>`.

## Temporary-only test and rollback

Do not flash or format any partition. Only proceed after CI passes and the original rollback archive is present. Download and extract one matched artifact; do not mix files across builds. Compare SHA256SUMS and manifest.json, which must have allow_flash=false and emmc_writes_allowed=false. With Android platform-tools in PATH and pyserial installed, use PowerShell inside extracted folder:

```powershell
py -3 -m pip install pyserial
py -3 .\Phase15Final.py doctor
py -3 .\Phase15Final.py prepare --boot .\cyberdeck-p16-touch-home-tbx304l.img --rootfs .\rootfs-tablet-arm64-v2.tar.xz --out .\p16-ready
py -3 .\Phase15Final.py boot --image .\cyberdeck-p16-touch-home-tbx304l.img
py -3 .\Phase15Final.py transfer --rootfs .\rootfs-tablet-arm64-v2.tar.xz
```

The boot command uses `fastboot boot` only, and asks for explicit YES. Do not use `--allow-unverified`; stop at a failed checksum, insufficient RAM, unexpected model or missing serial device. Ensure reliable USB and battery reserve before boot. Firstboot remains touch-and-password based. RAM content is volatile.

If it fails, hold Power 10–15 seconds to clear volatile RAM and reboot, or enter fastboot with Power + Volume Down. Use untouched p14b-b07 known rollback: https://github.com/Hardik-droid/CyberdecOS/actions/runs/51441277991/artifacts/17710061171 (SHA256 1820a3788d7689b481cae46f2c0dd26e01d426b144797cb9f2d277cf542c9b49). Never flash anything.

## Physical acceptance still needed

Verify exact target/model, transfer checksum, MemAvailable after extraction, firstboot password on touch/OSK, desktop startup, all app launches/Home switching, portrait/landscape, real controls/permissions, Wi-Fi/Bluetooth/audio/graphics/rotation/camera/LTE/suspend, repeat boot and rollback. Unsupported hardware remains unverified; no claim of a fully functioning physical tablet OS until these checks succeed.

### Expanded hardware gate and Windows verification

Before USB work, run `Get-Command fastboot`, `fastboot devices` (exactly one device), `fastboot getvar product` and `fastboot getvar unlocked` if supported. Confirm tablet identity against prior known device record; unsupported queries do not prove identity. Do not unlock, erase, wipe, repartition, mount internal eMMC, or substitute fastboot flash. Keep the original rollback in a separate directory. Check battery and cable stability.

Check all checksum entries in PowerShell 5.1, including nested CI reports. Do not regenerate the list if verification fails:

```powershell
$ErrorActionPreference = 'Stop'
$checked = @{}
foreach ($line in Get-Content .\SHA256SUMS) {
  if ($line -notmatch '^([A-Fa-f0-9]{64})\s+\*?([A-Za-z0-9_.-]+(?:/[A-Za-z0-9_.-]+)*)$') { throw 'Invalid SHA256SUMS entry' }
  $expected=$Matches[1].ToUpperInvariant(); $name=$Matches[2]
  if (($name -split '/') -contains '..' -or $checked.ContainsKey($name)) { throw 'Unsafe or duplicate filename' }
  if ((Get-FileHash -LiteralPath $name -Algorithm SHA256).Hash -ne $expected) { throw "Hash mismatch: $name" }
  $checked[$name]=$expected
}
$bootSha=$checked['cyberdeck-p16-touch-home-tbx304l.img']
$rootSha=$checked['rootfs-tablet-arm64-v2.tar.xz']
$m=Get-Content .\manifest.json -Raw | ConvertFrom-Json
if (!$bootSha -or !$rootSha -or !$checked['manifest.json'] -or !$checked['Phase15Final.py'] -or $m.allow_flash -ne $false -or $m.emmc_writes_allowed -ne $false -or $m.target -ne 'tablet-tbx304l' -or $m.arch -ne 'arm64' -or $m.boot_image_sha256 -ne $bootSha -or $m.sha256 -ne $rootSha) { throw 'Unexpected release manifest or incomplete checksum coverage' }
```

Use the previously shown launcher with `--expected-boot-sha256 $bootSha --expected-rootfs-sha256 $rootSha` on `prepare`, and `--expected-sha256 $bootSha`/`$rootSha` on `boot`/`transfer` respectively. Stop on any failure. The receiver sends 1K, 1M, 16M and ROOTFS staged frames; check all verified pass messages. They prove bytes transferred, not actual Debian boot. Optional `--port COM#` is only for independently verified CyberDeck RAM gadget. Watch for firstboot password screen and actual Debian shell. Do not record password, device serial or keys publicly.

Record PASS/FAIL/BLOCKED/NOT_RUN with UTC time, exact artifact run/commit, image and rootfs hashes; all statuses below begin NOT_RUN on device:

| Gate | Evidence required | Status |
|---|---|---|
| Native boot | `uname -m` aarch64; Debian `/etc/os-release`; RAM stage markers incl. hash, validation and switch_root; actual `/proc/mounts` shows no internal mmcblk0 mount | NOT_RUN |
| Onboarding | Touch password setup succeeds, `whoami` nonroot and root locked | NOT_RUN |
| Screen | All edges/corners, app grid, Home return, quick controls, portrait and landscape, no stuck overlays | NOT_RUN |
| Real apps | Terminal, Files, browser, calculator, image/PDF apps launch and can be closed; Home focuses existing launcher | NOT_RUN |
| Keyboard | Show, type, backspace, Enter, hide and reopen using touch only | NOT_RUN |
| RAM/thermal | `free -m`, extraction peak and idle after 5 min, open two normal apps, no OOM or overheating | NOT_RUN |
| Connectivity and audio | Real Wi-Fi and BT adapter status, authorized connection/disconnection, audio test; absent hardware remains unavailable | NOT_RUN |
| Display/power | Backlight/battery readings, rotation, lock; suspend only after baseline stable | NOT_RUN |
| Services/recovery | `systemctl --failed --no-pager`; no crash loop; matching previous RAM-only rollback still boots | NOT_RUN |

Authenticated per-boot read-only diagnostics, if available, use existing `scripts/windows/CyberDeck-Dev.ps1` with `status`, `health`, `diagnose`, `exec -Target free` and a securely supplied `-KeyFile`. If unavailable, do not disable auth or invent a pass: inspect local terminal or mark blocked. See `distro/init/tablet-ramboot-init.sh` and `docs/phase-reports/phase-15-acceptance-matrix.md`.

The rollback rootfs digest recorded for p14a-b01 is `410266f9c9320b6cedab1b189d8f99ff3cdf259789dae16f8b7db3d5b97320bb`; use its matching original boot image and original host script from the verified rollback, not the Phase16 rootfs. The exact p14b-b07 commit is `fc41cf3ef0145d9cae86987eb424f4f4b447b270`. An outer ZIP SHA differs from inner image SHA. Recovery is a documented manual procedure, not an assertion that Android is healthy.

## Local candidate evidence

Python 3.12 cloud test results: 4 Phase16 init binding/budget checks passed; 16 Phase14B static/shell and compiled native receiver protocol tests passed; 17 Android bootimg tests passed; 10 independent synthetic release validator tests passed. Python AST, Waybar JSON and Labwc XML parse, shell syntax and git diff whitespace checks passed. The final workspace/notch update compiles all three native Rust/Slint graphical binaries on Debian 13 x86_64 with Rust 1.97.1. The shell library reports 47/47 passed; console workspace reports 21 passed with two Unix socket tests blocked by cloud policy (initial run recorded EPERM and timeout, independently reproduced by an AF_UNIX socket diagnostic). Native software-rendered touch smoke passed: actual pointer taps open Apps and Controls, search returns a single real fixture without changing Home, tapping the app row spawns a harmless process that creates a verified marker, theme changes, Desktop → Dock → Tablet cycles, explicit Close works. Nine actual software framebuffers were rendered at 1280×800 and 800×1280, including the Slint fallback dock. These screenshots show cloud-installed app catalog, not actual tablet packages. Native Labwc startup was attempted but cloud Unix socket restrictions and missing system-installed Xwayland prevented the real Wayland session. No ARM64 cross-compiler, QEMU user binary, mmdebstrap, sudo, or mount-capable root user is available; ARM64 compilation, matched artifact build, Waybar, Mako and physical device tests remain unverified. No physical device operations. 118 individual Python and Rust tests passed in total plus the native touch smoke. GitHub source push requires repository write permission; the candidate is not an installable release until both dedicated CI jobs pass.

## Publish this source candidate from an authenticated Git client

The updated cumulative format-patch includes the source candidate, cloud-verified touch update, and polished Workspace/notch update; it is based on `phase15-zorin-desktop` commit `c4d4a90b8db99754f8a363d5de2496acd54904b7`. Use a fresh clone or a clean independent worktree rather than modifying an existing tablet-development checkout. In Windows PowerShell (replace the patch path with the actual downloaded file):

```powershell
git clone https://github.com/Hardik-droid/CyberdecOS.git CyberDeck-Phase16
cd CyberDeck-Phase16
git switch -c phase16-touch-home c4d4a90b8db99754f8a363d5de2496acd54904b7
git am C:\path\to\CyberspaceOS-Drift-Phase16.patch
git log -1 --oneline
git push -u origin phase16-touch-home
```

If the branch already exists remotely, stop and inspect; do not force-push or replace an existing branch. GitHub credentials need repository Contents write and permission to update workflows; the connected integration returned HTTP 403 when creating the tree. Visit the workflow run for that exact branch/commit and wait for successful ARM64 package validation + x86 preview; only then consider the documented RAM-only test. The source ZIP is a source snapshot, not a boot image.

### Three-step Windows quick start

1. **Source only:** from a fresh Git checkout apply the provided updated cumulative patch and push `phase16-touch-home` with an authenticated GitHub account that has Contents and workflow write access. It is not a flashable ROM.
2. **Wait for build:** GitHub Actions must succeed for both ARM64 matched release and x86 native preview. Download the single matching ARM64 artifact; verify the exact hashes and preserve p14b-b07 rollback.
3. **Try safely:** use the three documented `Phase15Final.py doctor/boot/transfer` commands, with `prepare` and expected hashes before boot. Temporary RAM only, no flash. On firstboot set a private password; Home returns to the launcher, Apps searches installed software, Controls opens settings, Keyboard shows typing. Only real installed/supported functions can operate. No permanent device install until the physical checklist passes.

For development proof, the same compiled `cyberdeck-desktop --layout tablet --theme dark --headless-smoke <directory>` was executed against a harmless `phase16-smoke.desktop` fixture with `Name=AAA Smoke App` and an `Exec=/usr/bin/touch <private-marker>` command. This uses Slint's own software renderer and actual UI pointer events; CI repeats it. It is a developer smoke path, not the user's startup command. The renderer emits PPM files, converted losslessly to PNG for preview.

## Workspace + status notch (latest cloud-tested revision)

The tablet session now starts in an original Zorin-inspired desktop workspace instead of an all-screen app grid. The optional Touch Home layout remains in Controls → Layout. Dark and light original vector wallpapers fill both orientations. Six compact available favorites are derived from the actual installation; the Applications menu is anchored above the panel. The centered software notch shows the current system clock and battery percentage if genuinely known, otherwise Status. Tap it to open or close Controls. It does not claim the tablet has a physical notch or working camera. Large native dock controls and the real Waybar layer-shell panel retain Home, Apps, Keyboard, and real running-window switching. Waybar's Home/Apps/Controls buttons use fixed same-user mailbox tokens and focus the existing launcher rather than starting duplicates. No arbitrary commands are accepted by this mailbox. The native fallback panel shows favorites and last launched status, **not** a fabricated active window list.

The Debian session now correctly toggles wvkbd using SIGRTMIN (SIGUSR1 hid it), starts in desktop layout, checks the owned PAM/logind runtime directory, uses a user session bus and attempts user media services. Waybar startup is checked before choosing external bar; a failed initial launch uses the native fallback. Terminal launches actual `foot` instead of an invalid `cyberdeck-shell --view terminal`; system overview uses the valid overview view. Network connection setup launches real `nmtui-connect` in foot when installed, with standard polkitd authorization and no permissive rules. Xwayland is explicitly in the ARM rootfs package audit; matched release memory gate remains fail closed. Native Labwc titlebar buttons are 44 px. The fake normal-window Lock shortcut was removed. Global theme applies to Slint; system/GTK theme remains dark in this candidate.

**Latest verification:** all three Rust GUI binaries compiled with Rust 1.97.1 on Debian x86_64, 47 shell unit tests passed, 21 prior console tests passed, and 47 earlier Python tests plus 3 new workspace integration tests passed (118 total). Two daemon socket tests were independently blocked by cloud AF_UNIX policy. Actual native software renderer smoke passed: bottom Apps tap, search filtering separate from Home, harmless installed fixture row tap and process marker, atomic fixed-command mailbox consumed once and invalid token rejected, dark/light + desktop/dock/tablet layout cycling, both landscape and portrait notch taps opening and closing Controls. Nine actual frames include 1280×800 workspace, menu, notch Controls, optional tablet grid, and 800×1280 workspace/notch. Native screenshots use cloud-installed apps and native fallback bar; they are not proof of the tablet's hardware or full rootfs.

The updated CI also requires real Waybar/Mako liveness, actual foreign-toplevel terminal focus and Home dispatch, plus visible keyboard toggle before it accepts full compositor screenshots. This CI gate has not run here because the cloud denies Unix sockets, and GitHub writes remain blocked by integration permissions. ARM64 cross build, matched boot artifact, actual physical Goodix touch, OSK typing, Wi-Fi, audio, graphics and all device-side acceptance remain NOT_RUN. Do not use a source ZIP or unverified CI artifact in fastboot.

## CyberspaceOS rebrand and practical operating-system functionality

The new official display name is **CyberspaceOS**. The official minimalist Drift mark is built into the actual Slint workspace, Apps/dock icon, About dialog, shell top bar, firstboot welcome and packaged rootfs icon metadata. Boot branding is the user-facing firstboot and console/OS metadata, not replacement of device bootloader firmware. Debian ID/versions, existing cyberdeck executable/service names, artifact names, USB transfer product/protocol and repository stay stable. Old rollback remains intact. The current rootfs firstboot binary is copied into the matched boot overlay and new branded validation compares its digest with rootfs; no older branding can silently replace it. Runtime `/run/cyberdeck-ramboot-info` is preserved across the switch-root mount move.

The rebrand adds a real About/diagnostics route, actual safe screenshot-to-home action where Wayland/grim is available, Mako actual DND mode and honest fallback, wl-clipboard packaging, and safer file manager Open/copy/delete confirmation. The native compiled source proves the file commands and same-user safety assertions, not actual physical application windows. See [current Android/iOS/iPadOS/macOS practical capability comparison](cyberspaceos-feature-parity.md) and the historical detailed audit for missing features and priorities. The matched modules are included by the current workflow, nonfree firmware remains off; wireless/audio/GPU/camera/GNSS/LTE/suspend remain not physically certified.

**New cloud proof:** all three Rust GUI binaries compiled with pinned 1.97.1; latest shell tests including safe file command, identity and copy assertions pass 47/47. Actual native workspace and firstboot software previews use the same original mark, About uses genuine architecture/kernel/session data, actual pointer notch and Apps interactions and harmless fixture process launch passed. Eleven genuine frames (including firstboot welcome with no provisioning). New release validator regression rejects stale firstboot bytes even with valid outer bundle hashes. Current total: 51 Python tests, 47 Rust shell tests, 21 console tests (119 passed, including six compiled USB receiver protocol tests). Two Unix-socket tests were filtered because cloud creation of AF_UNIX sockets returns EPERM. The actual Windows host launcher help/recovery entrypoints display CyberspaceOS while retaining legacy script names. Cloud cannot run the real Wayland session due its Unix socket restriction; no ARM64 image has been built or device-flashed. See `cyberspaceos-feature-parity.md` before claiming hardware/OS feature parity.

## Official Drift logo revision (current candidate)

Hardik selected 01 · Drift. The source contains only the selected production brand (26 byte-identical, contrast-aware assets, with matching hashes in `crates/shell/ui/assets/DRIFT-SHA256SUMS`). The retired folded-C and alternate concepts are not present. Dark Workspace, Start, About, shell header and firstboot show the white mark; light Workspace and About show the black mark. The fixed blue Start control and dark Waybar use white. README uses the responsive outlined wordmark. The actual matching rootfs/initramfs firstboot mechanism, system identifiers, protocol, legacy installer names and RAM-only safety are unchanged.

Clean cloud revalidation: all 3 native GUI binaries compiled using pinned Rust 1.97.1; 47 Rust shell, 21 console and 54 Python tests (122 total) passed, including 3 new selected-brand regressions; 2 previously blocked AF_UNIX tests were again filtered. The actual pointer-driven Slint smoke produced 12 desktop frames including the new light landscape Workspace and About, checked the app fixture launch marker, notch, home, search and layout actions, and the firstboot entrypoint produced 1 additional frame without provisioning. All 13 actual screenshots have expected dimensions and were rendered by the compiled program, not mockups. Windows launcher's help/recover, project config validation and rootfs-builder shell syntax also passed. Real compositor, ARM64 bundle, actual touch hardware and physical boot remain NOT_RUN; cloud GitHub CLI is not authenticated and earlier connector write returned HTTP 403. Use the cumulative Drift patch and a separately verified successful ARM64 CI artifact, not the source ZIP in fastboot.
