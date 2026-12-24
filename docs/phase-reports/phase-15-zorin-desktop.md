# Phase 15 — Zorin-Inspired Desktop Release & Honest Acceptance Matrix

- **Branch / Worktree:** `phase15-zorin-desktop` at `d:\tab\CyberDeckOS-phase15`.
- **Physically Verified Rollback Preserved:** `p14b-b07` (`fc41cf3`, run `51441277991`, artifact `17710061171`).
- **Safety:** `allow_flash=false`, zero eMMC writes/mounts, zero permanent flashing, zero AI integration.

## Verified Green Phase 15 Builds
- **`p15-b01`** (`2174dae`, run [`51617629553`](https://github.com/Hardik-droid/CyberdecOS/actions/runs/51617629553)): `cyberdeck-p15-arm64-51617629553` (`17783092865`, `199,086,481` B, `sha256:32d5a9414e57da98df04539fc8e6afe74a84720ca2987d0a3fa0326e3a1c75c0`), `p15-screenshots-51617629553` (`17780808784`, `356,676` B).
- **`p15-b02`** (`005aaf2`, run [`51626762043`](https://github.com/Hardik-droid/CyberdecOS/actions/runs/51626762043)): `cyberdeck-p15-arm64-51626762043` (`17785479897`, `198,870,831` B, `sha256:b152f005f5c7617cca0dc9bf40721e2d6165591426510f28300f03a047c324a6`), `p15-screenshots-51626762043` (`17785177229`, `952,987` B — 8 verified `1280×800` PNGs).

## Honest Feature Acceptance Matrix (`p15-b03`)
| Requirement | Status | Evidence / Remaining Gap |
| --- | --- | --- |
| Labwc native WM, decorations, snapping, theme | `IMPLEMENTED_CI` | `distro/labwc/rc.xml`, `menu.xml`, `themerc`, `autostart`, `gtk-settings.ini` (`10px` radius, `36px` touch buttons, `W-Left/Right/Up/Down` snapping). |
| Layer-shell exclusive taskbar & foreign-toplevel | `CONFIG_ONLY` | `distro/waybar/config.jsonc` + `style.css` (`wlr/taskbar`, `exclusive: true`, `52px`); `waybar` is NOT yet added to `build-tablet-rootfs-v2.sh` (`cyberdeck-desktop` supplies the built-in taskbar today). |
| Zorin wallpaper desktop, 3 layouts, 24px SVG icons | `IMPLEMENTED_CI` | `desktop_shell.slint`, `desktop_icons.slint` (zero emojis), `theme.slint` (`desktop`/`dock`/`tablet`, light/dark/accent/wallpaper stops). |
| 580×480 Start menu + real XDG `.desktop` discovery | `IMPLEMENTED_CI` | `xdg_apps.rs` + `desktop.rs` (search, categories, profile, Lock/Restart/Power). |
| Desktop config persistence, Open With, Recent, Favorites | `IMPLEMENTED_CI` | `desktop_config.rs` (atomic KV store, `auto` theme hour resolver, MIME/ext associations, max-20 recent files). |
| Quick Settings & honest hardware probes | `IMPLEMENTED_CI` | `desktop.rs` + `bin/desktop.rs` (`nmcli`, `bluetoothctl`, `wpctl`, `wlr-randr`, `cyberdeck-power-helper`; missing hardware shown as `N/A`/`Unavailable`). Event-driven D-Bus listeners not yet wired. |
| Notification Centre | `PARTIAL` | Bounded in-memory drawer (`MAX_NOTIFICATIONS = 32`, secret redaction, dismiss/clear, DND). Standard `org.freedesktop.Notifications` D-Bus daemon NOT yet implemented. |
| Shell-pipeline / PTY terminal | `PARTIAL` | `pty_terminal.rs` supports pipes, redirection, history, `Ctrl+C` kill handle, bounded 64 KiB scrollback. Native `openpty`/`portable-pty` for full TUIs (`nano`, `vi`, `top`) pending. |
| Native apps in RootFS v2 | `IMPLEMENTED_CI` | `labwc`, `network-manager`, `wpasupplicant`, `bluez`, `pipewire`, `wireplumber`, `alsa-utils`, `pamtester`, `nano`, `imv`, `zathura`, `zathura-pdf-poppler`, `netsurf-gtk`, `foot`, `grim`, unpacked `/lib/modules/<krel>/`. |
| Non-free firmware & physical validation | `BLOCKED` | `CYBERDECK_INCLUDE_NONFREE_FW=0`; proprietary `a300_*.fw`/`WCNSS_*`/`adsp.*` and physical TB-X304L testing pending. RootFS v2 (`~190 MiB` compressed) RAM extraction budget must be measured on `2 GiB` hardware. |
