# Phase 15 Release Validation & Physical Testing Preparation

- **Feature Freeze:** Active on `phase15-zorin-desktop`. No new feature builds initiated.
- **Safety:** `allow_flash=false`, zero eMMC writes/mounts, zero permanent flashing, zero AI integration.
- **Physically Verified Rollback Preserved:** `p14b-b07` (`fc41cf3ef0145d9cae86987eb424f4f4b447b270`, run `51441277991`, artifact `17710061171`, `sha256:1820a3788d7689b481cae46f2c0dd26e01d426b144797cb9f2d277cf542c9b49`).

## CI Build Selection (at 2026-12-24T18:05Z)
- **Latest COMPLETE GREEN Compatible Build (Ready Now):** **`p15-b03`** (`3a730dc`, run [`51637174950`](https://github.com/Hardik-droid/CyberdecOS/actions/runs/51637174950))
  - `cyberdeck-p15-arm64-51637174950` (`id=17788914796`, `221,926,774` B, `sha256:d77c6e856841fd3432d3ca282eabe32596cdeeaa5b468a331e33622001d0d7c4`)
  - `p15-screenshots-51637174950` (`id=17789496641`, `1,117,202` B, `sha256:faf9d0b65543f87ecfabce598b376ef402e9aca10bce6436a7683d2a3f9c361b` — 8 × `1280×800` + 2 × `800×1280` PNGs)
- **Compatible Boot Image (reusable with RootFS v2):** **`p14-final-b03`** (`4eb3f49`, run [`51611701615`](https://github.com/Hardik-droid/CyberdecOS/actions/runs/51611701615))
  - `cyberdeck-p14-final-tbx304l-51611701615` (`id=17780086357`, `51,935,089` B, `sha256:55831d58fc0ae26da868d9fa50a65da8524adaafb678cebfa1574009773dd4de`)
  - Kernel + matching modules: `p14-final-kernel-51611701615` (`id=17780150291`, `18,774,236` B, `sha256:b74d9477d9934984227fbb13d72542e1a691710004e023a41c0530e114f25259`)
- **In-Progress Runs (do NOT cancel; check before selecting final):**
  - `p15-b04` (`38139b8`, run [`51637953080`](https://github.com/Hardik-droid/CyberdecOS/actions/runs/51637953080)) — Waybar + Mako + zero duplicate taskbar + RootFS v2 binary audit.
  - `p15-b05` (`086b2f8`, run [`51639997357`](https://github.com/Hardik-droid/CyberdecOS/actions/runs/51639997357)) — `galculator` + `htop` + apt/doc/man trim + `measure-p15-ram.sh`.

## Measured vs Estimated Sizes & 2 GiB RAM Requirements
| Metric | Value | Classification |
| --- | --- | --- |
| `p14a-b01` RootFS v1 compressed (`tar.xz`) | `136.59 MiB` (`143,225,252` B) | **MEASURED** (CI) |
| `p14a-b01` RootFS v1 extracted | `638.29 MiB` | **MEASURED** (CI) |
| `cyberdeck-p15-arm64-51637174950` ZIP (`p15-b03`) | `211.65 MiB` (`221,926,774` B) | **MEASURED** (CI; includes `Image.gz-dtb` + `rootfs-tablet-arm64-v2.tar.xz` + `bin-overlay`) |
| `rootfs-tablet-arm64-v2.tar.xz` extracted size | `~850–1,050 MiB` (prior to `p15-b05` trim; `~750–900 MiB` after trim) | **ESTIMATE** (unverified until `manifest-v2.json` inside `p15-b04`/`p15-b05` ZIP is inspected) |
| Peak decompression RAM (`tar.xz` held in tmpfs + extracted + `xz` dict) | `~1,150–1,400 MiB` peak before `rm -f rootfs.tar.xz` | **ESTIMATE** — check `MemAvailable` on physical 2 GiB TB-X304L! |
| Available RAM after extraction + Labwc + Waybar + Slint | `~450–700 MiB` (+ `512 MiB` LZ4 ZRAM when `zram0` active) | **ESTIMATE** (not physically measured yet) |

## Exact Windows Commands (`Phase15Final.py` — Zero WSL, Docker, OTG, or Keyboard)
1. Install `pyserial` once and ensure Android `fastboot` is on `PATH`:
   ```powershell
   py -3 -m pip install pyserial
   ```
2. Place `Phase15Final.py`, the downloaded `cyberdeck-p14-final-tbx304l-51611701615.zip`, and `cyberdeck-p15-arm64-<run_id>.zip` (plus `p14b-b07` ZIP as rollback) in the same folder, then run:
   ```powershell
   py -3 Phase15Final.py doctor
   py -3 Phase15Final.py prepare
   ```
3. Boot tablet into Fastboot (`Power + Volume Down`) and execute **temporary RAM boot only** (requires typing `YES`):
   ```powershell
   py -3 Phase15Final.py boot --image .\p15-ready\cyberdeck-p14-final-tbx304l.img
   ```
4. Send `rootfs-tablet-arm64-v2.tar.xz` over USB (`CYBERDECK-RAMBOOT` auto-detected; Bluetooth COM ports ignored):
   ```powershell
   py -3 Phase15Final.py transfer --rootfs .\p15-ready\rootfs-tablet-arm64-v2.tar.xz
   ```
5. **Recovery:** Run `py -3 Phase15Final.py recover` or hold Power 10–15 seconds to clear volatile RAM and return to Android / `lk2nd`.

## Incomplete Features Deferred to Next Development Session
1. Full `openpty`/`portable-pty` backend in `pty_terminal.rs` for interactive TUIs (`nano`, `vi`, `top`, `ssh`).
2. Event-driven D-Bus subscriptions in `cyberdeck-desktop` (NetworkManager, BlueZ, PipeWire, UPower) replacing CLI invocations.
3. Native `org.freedesktop.Notifications` integration inside the Slint Notification Centre drawer (Mako handles popups once `p15-b04` completes).
4. Automated host handoff UX for ephemeral `/run/cyberdeck-dev/dev.key` (`0600`).
5. Stub-`systemctl` automated test for `cyberdeck_devd.c` `OP_DEPLOY_COMMIT` auto-rollback.
6. Non-free firmware (`CYBERDECK_INCLUDE_NONFREE_FW=0`: `a300_*.fw`, `WCNSS_*`, `adsp.*`) with verified provenance.
7. Physical TB-X304L testing of Phase 15 (`p15-b03`/`b04`/`b05`), actual RAM extraction peak measurement, Wi-Fi/BT/audio runtime, Adreno 308 rendering, camera, LTE modem, DT `gpio-keys`/volume/power buttons, and suspend/resume.
8. Merging `phase15-zorin-desktop` into `phase14-native-debian` (only after physical acceptance + screenshot inspection).
