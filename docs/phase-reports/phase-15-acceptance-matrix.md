# Phase 15 Consolidated Acceptance Matrix & Physical Test Instructions

- **Physically verified rollback preserved:** `p14b-b07` (`fc41cf3`, run `51441277991`, artifact `17710061171`, `sha256:1820a3788d7689b481cae46f2c0dd26e01d426b144797cb9f2d277cf542c9b49`).
- **Safety:** `allow_flash=false`, zero eMMC writes/mounts, zero permanent flashing, zero AI integration.

## Honest Status Summary
| Area | Status | Notes |
| --- | --- | --- |
| Labwc WM + `themerc` + snapping + GTK3 theme | `IMPLEMENTED_CI` | `distro/labwc/{rc.xml,menu.xml,themerc,autostart,gtk-settings.ini}` |
| Waybar primary `wlr-layer-shell` taskbar + `wlr/taskbar` | `IN_CI (p15-b04)` | `waybar`, `mako-notifier`, `libnotify-bin` installed inside RootFS v2; `cyberdeck-desktop --external-taskbar` hides duplicate Slint bar. |
| Mako D-Bus notifications | `IN_CI (p15-b04)` | `distro/mako/config` + `mako` started in `autostart`. |
| Zorin wallpaper, 3 layouts, 24px SVG icons, 580×480 Start menu | `IMPLEMENTED_CI` | `p15-b02` (`51626762043`) passed 8 × `1280×800` screenshots (`952,987` B). |
| XDG `.desktop` discovery, `desktop_config.rs`, Open With, Recent, Favorites | `IMPLEMENTED_CI` | `47/47` shell lib tests passed. |
| Native apps (`foot`, `netsurf-gtk`, `nano`, `imv`, `zathura`, `galculator`, `htop`, `pamtester`) | `IN_CI (p15-b05)` | Installed in `build-tablet-rootfs-v2.sh` with apt/doc/man trim for 2 GiB RAM. |
| Real `openpty` TUI terminal & event-driven D-Bus tray listeners | `PARTIAL` | `pty_terminal.rs` uses shell pipeline + `Ctrl+C` kill handle; native `openpty` and live D-Bus subscriptions remain follow-up work. |
| Non-free firmware (`a300_*.fw`, `WCNSS_*`, `adsp.*`) | `BLOCKED` | `CYBERDECK_INCLUDE_NONFREE_FW=0`; proprietary blobs not bundled. |
| Physical TB-X304L testing of Phase 15 | `NOT_STARTED` | Requires user confirmation after inspecting `p15-b04`/`p15-b05` CI screenshots and RAM budget report. |

## Physical Test Steps (When Ready — Temporary RAM Boot Only)
1. Download the latest green `cyberdeck-p15-arm64-<run_id>` artifact and verify `SHA256SUMS`. Keep `p14b-b07` ZIP intact as rollback.
2. Run `python Phase14Final.py prepare --expected-rootfs-sha256 <sha256_from_manifest-v2.json>`.
3. Enter fastboot (`Power + Vol Down`) and confirm temporary `fastboot boot` with `YES`.
4. Transfer rootfs v2 with `python Phase14Final.py transfer`.
5. Recovery: hold Power 10–15 s to clear volatile RAM.
