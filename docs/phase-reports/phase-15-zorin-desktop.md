# Phase 15 — Zorin-Inspired Desktop Architecture (`phase15-zorin-desktop`)

- **Branch / Worktree:** `phase15-zorin-desktop` at `d:\tab\CyberDeckOS-phase15` (branched from `phase14-native-debian` @ `77877ee`).
- **Policy:** Do NOT merge into `phase14-native-debian` until Phase 14 backend CI passes and x86_64 QEMU screenshots are reviewed. Zero physical tablet kernel rebuilds for visual changes. Zero permanent flashing or AI integration.

## Implemented Foundation
1. **Labwc Native Window Management (`distro/labwc/`):** `rc.xml`, `menu.xml`, `autostart`, `cyberdeck-labwc-session.sh` (server-side decorations, Alt+Tab switcher, touch drag/maximize, `wvkbd-mobintl` system-wide OSK hook, `pixman` software fallback).
2. **Unified Light & Dark Design System (`crates/shell/ui/theme.slint`):** Live `Theme.dark-mode` toggle with Zorin-inspired slate-blue accent (`#4DA3FF` dark / `#2563EB` light), soft restrained radii (`8px`/`6px`), `>= 44px` touch targets, preserving all existing token names for automatic inheritance.
3. **Wallpaper Desktop Shell (`crates/shell/ui/desktop_shell.slint` + `crates/shell/src/desktop.rs`):**
   - Layered gradient wallpaper (light/dark, zero heavy raster assets).
   - 3 switchable layouts: **Desktop** (classic taskbar + Start menu + tray), **Modern Dock** (top bar + floating centered dock), **Tablet** (touch-first app grid + bottom nav).
   - Application menu with category filter and search.
   - Quick Settings popover (Wi-Fi, Bluetooth, Dark/Light, Layout cycle, Keyboard, DND, brightness/volume sliders, power profile).
   - Bounded Notification Centre (max 32 items, secret redaction, dismiss/clear, DND).
4. **Shell-Pipeline Terminal (`crates/shell/src/pty_terminal.rs`):** Supports pipes, redirection, `cd`, `clear`, history cursor, `Ctrl+C` kill handle, and bounded 64 KiB scrollback in pure safe Rust. Ready for drop-in `openpty`/`portable-pty` backend for full interactive TUIs (`nano`, `vi`, `top`).

## x86_64 QEMU Preview & Screenshot Verification Gate
Before publishing any ARM64 Phase 15 release:
1. Build `cyberdeck-shell` on x86_64 Linux inside the existing generic VM image (`WLR_RENDERER=pixman SLINT_BACKEND=winit-software`).
2. Capture screenshots across:
   - `desktop` layout (Dark & Light)
   - `dock` layout (Dark & Light)
   - `tablet` layout (Dark & Light)
   - Application Menu open, Quick Settings open, Notification Centre open
   - Files, Settings, Terminal views
3. Confirm readable contrast, `>= 44px` touch targets, zero overflow/clipping at `1280×800` and `1024×768`.
