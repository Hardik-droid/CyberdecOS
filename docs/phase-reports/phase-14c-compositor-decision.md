# Phase 14C — Wayland Compositor Decision (`cage` vs `labwc` vs `sway`)

- **Target:** Lenovo Tab 4 10 LTE (`TB-X304L`, Qualcomm MSM8917, 2 GiB DDR, RAM-resident Debian 13 `trixie` ARM64)
- **Current stack (`p14a-b01`):** `cage 0.2.0-2`, `libwayland-client0/server0 1.23.1-3`, `libxkbcommon0 1.7.0-2`, `foot 1.21.0-2`, `seatd`, `libinput10`, `WLR_RENDERER=pixman`, `SLINT_BACKEND=winit-software`
- **Kernel constraint:** `# CONFIG_INPUT_UINPUT is not set` (`d:\tab\CyberDeckOS\artifacts\p13e-b02\reports\kernel.config:2207`) — kernel-level synthetic input injection is unavailable and intentionally not enabled.
- **Decision status:** **`KEEP cage 0.2.0-2 FOR p14c-b01`**. Re-evaluate `labwc` + `wvkbd` only for external Wayland client OSK support in **Phase 14D.2** after authenticated USB remote dev (`cyberdeck_devd`) is verified live on TB-X304L.

---

## 1. Decision Summary

> **Zero-rebuild recommendation:** Keep `cage 0.2.0-2` for `p14c-b01` with **native in-process CyberDeck views** (persistent tablet navigation bar, `TerminalPanel`, `DiagnosticsPanel`, `VirtualKeyboard`, `FilesPanel`, `NetworkPanel`, `SettingsPanel`, `GamingPanel`). This eliminates the blank-`foot` kiosk trap (`DEF-001`), preserves the lowest RAM footprint on the 2 GiB RAM-resident rootfs, avoids rebuilding `p14a-b01` or the kernel, and keeps `# CONFIG_INPUT_UINPUT is not set`.
>
> Evaluate `labwc` + `wvkbd` strictly in **Phase 14D.2** if/when touch-only input into **external** Wayland applications (e.g., `foot`, `nvim`, third-party browsers) becomes a hard requirement.

---

## 2. Option Comparison Matrix

| Criterion | **`cage 0.2.0-2`** *(current)* | **`labwc` + `wvkbd`** *(candidate)* | **`sway` + `wvkbd`** *(alternative)* |
| --- | --- | --- | --- |
| **Window model** | Single-toplevel fullscreen kiosk (`wlroots`) | Stacking floating/maximized desktop (`wlroots`) | Tiling window manager (`wlroots`) |
| **Already installed in `p14a-b01`?** | **Yes** (`cage 0.2.0-2`, zero rebuild) | No (requires Debian rootfs/apt addition) | No (requires Debian rootfs/apt addition) |
| **Debian 13 `xwayland` dep** | Yes (hard `Depends` in Debian `cage 0.2.0-2`; `xserver-xorg*` excluded) | Optional / typically pulled unless `--no-install-recommends` | Optional / typically pulled unless `--no-install-recommends` |
| **Built-in OSK daemon** | **No** (use in-process Slint `VirtualKeyboard`) | No (pairs with external `wvkbd`) | No (pairs with external `wvkbd`) |
| **External app trap risk (e.g. `foot`)** | High for external apps without exit/OSK (`DEF-001`), **zero trap for native in-process views** | Low (window controls, keybindings, bottom-anchored `wvkbd`) | Medium (tiling rules, touch gesture UX less intuitive than stacking/kiosk) |
| **Kiosk lockdown / touch UX** | Strict single-surface shell; zero accidental window drags | Requires custom `rc.xml` lockdown to block Alt-Tab/titlebar clutter | Requires custom config to disable tiling splits/keybindings |
| **Software renderer (`WLR_RENDERER=pixman`)** | **Verified** on x86_64 VM & physical TB-X304L boot | Expected compatible (`wlroots` pixman backend); **unverified on TB-X304L** | Expected compatible (`wlroots` pixman backend); **unverified on TB-X304L** |
| **RAM / rootfs rebuild cost now** | **Zero** | Requires rootfs update or live RAM apt + benchmarking | Requires rootfs update or live RAM apt + benchmarking |

---

## 3. RAM Footprint Comparison (2 GiB RAM-Resident Rootfs)

Because TB-X304L runs the entire Debian 13 rootfs (`638.29 MiB` extracted) inside volatile `tmpfs` on `2,048 MiB` physical DDR (`phase-14b-ramboot.md` §3):
- Peak RAM during extraction is `~1,136 MiB`, reclaiming to **`~928 MiB` steady-state** (leaving `~930–994 MiB` headroom against `~1,858–1,922 MiB` usable DDR, with a `192 MiB` safety margin and `MemAvailable < 1,328 MiB` refusal gate).
- On the x86_64 Phase 09 desktop VM baseline (`docs/phase-reports/phase-09.md`), `cyberdeck-shell` `VmRSS` measured **`23.86 MiB`**, pre-GUI RAM was `180.25 MiB`, and full desktop idle RAM (including PipeWire/WirePlumber/Cage) was `230.48 MiB`.

| Compositor Stack | Compositor + OSK Extra Runtime RSS *(honest status)* | Rootfs `tmpfs` Disk Impact | Risk to 2 GiB RAM Budget |
| --- | --- | --- | --- |
| **`cage 0.2.0-2` + in-process Slint OSK** | **Baseline (`0 MiB` extra)** — `cage` + `cyberdeck-shell` already budgeted inside the `256 MiB` runtime allowance | **`0 MiB`** (already in `p14a-b01`) | **Lowest** — no extra daemon, no separate OSK process, no `uinput` helper |
| **`labwc` + `wvkbd`** | **ESTIMATED / UNMEASURED** (additional compositor config/theme + separate `wvkbd` Wayland client RSS; must measure on ARM64 TB-X304L) | Small–moderate extra packages (`labwc`, `wvkbd`, deps; **UNMEASURED** in `p14a-b01`) | **Low–Moderate** — likely fits in 2 GiB DDR, but must be measured with live `/proc/meminfo` (especially since `# CONFIG_ZRAM is not set`, `DEF-010`) |
| **`sway` + `wvkbd`** | **ESTIMATED / UNMEASURED** (typically heavier than `cage`/`labwc` due to i3-compatible layout/bar/IPC subsystems + separate `wvkbd` client) | Moderate extra packages (`sway`, `swaybg`/deps, `wvkbd`; **UNMEASURED** in `p14a-b01`) | **Moderate** — higher complexity and memory overhead without matching tablet UX advantages over `labwc` |

> **Honesty note:** Neither `labwc`, `sway`, nor `wvkbd` is installed in `p14a-b01`, so their ARM64 RSS and `tmpfs` footprints are explicitly marked **UNMEASURED**. Do not commit to switching until Phase 14D.2 captures real TB-X304L RSS and `wayland-info` data.

---

## 4. Wayland Protocol & Input Support Matrix

| Protocol / Mechanism | Purpose | `cage 0.2.0-2` | `labwc` *(wlroots)* | `sway` *(wlroots)* | Impact with `# CONFIG_INPUT_UINPUT is not set` |
| --- | --- | --- | --- | --- | --- |
| **`zwp_text_input_v3`** | Client announces focused text field & purpose (text/password) | Exposed by `wlroots` server; **no built-in OSK UI** | Exposed by `wlroots` server; pairs with IME/OSK | Exposed by `wlroots` server; pairs with IME/OSK | Pure Wayland socket; does **not** require `uinput` |
| **`zwp_input_method_v2`** | Compositor-to-IME surface & text commit protocol | `wlroots` implements protocol, **blocked by single-toplevel kiosk layout** (no floating IME overlay) | Supported when paired with compatible IME + layer-shell | Supported when paired with compatible IME + layer-shell | Pure Wayland socket; does **not** require `uinput` |
| **`zwp_virtual_keyboard_v1`** | OSK injects Wayland key events to focused surface | Unusable for external overlay OSK under kiosk single-window focus rules | Supported; primary non-root path for `wvkbd` | Supported; primary non-root path for `wvkbd` | **Zero `uinput` / zero root** — scoped to Wayland seat |
| **`zwlr_layer_shell_v1`** | Anchors bottom-edge OSK without stealing focus from target window | **Not exposed for multi-surface overlay ergonomics** in kiosk design | Supported (anchors `wvkbd` cleanly at bottom edge) | Supported (anchors `wvkbd` cleanly at bottom edge) | Pure Wayland socket; prevents focus-stealing race |
| **In-process Slint callbacks** | Direct key events inside `CyberDeckShell` / `cyberdeck-firstboot` | **Works natively (zero protocol dependency)** | Works natively | Works natively | Zero `uinput`, zero focus stealing, zero external keylogging |

> **Live protocol dump status:** `wayland-info` / `wl_registry` global enumeration on the running TB-X304L `cage 0.2.0-2` session remains **`NOT_STARTED`** (see `phase-14c-wayland-keyboard-audit.md` §5).

---

## 5. Phased Execution Plan

1. **Phase 14C (`p14c-b01`, current):**
   - Keep `cage 0.2.0-2` with `WLR_RENDERER=pixman` and `SLINT_BACKEND=winit-software`.
   - Ship all primary workflows as **native in-process Slint views** (`TerminalPanel`, `DiagnosticsPanel`, `FilesPanel`, `NetworkPanel`, `SettingsPanel`, `GamingPanel`) with persistent `Home` / `Back` / `Recent` / `KB` / `Close` nav bar and in-process `VirtualKeyboard`.
   - Keep `foot` / external apps explicitly marked `Experimental` and capture stdout/stderr to `/run/cyberdeck-diag/<id>.log` (`DEF-001`).
   - Verify authenticated USB remote dev (`cyberdeck_devd` `CDDV` v1) live on TB-X304L.
2. **Phase 14D.2 (deferred gate — external Wayland apps):**
   - Only once remote dev is live, capture `wayland-info` from TB-X304L, then evaluate `labwc` + `wvkbd` via a bounded RAM-resident experiment.
   - Gate criteria before replacing `cage`:
     - Exact Debian 13 `trixie` ARM64 package list and `tmpfs` delta measured.
     - Live TB-X304L steady-state RSS measured with `MemAvailable` staying safely above the `192 MiB` margin (without requiring `ZRAM`).
     - Verified non-root `cyber` execution with `# CONFIG_INPUT_UINPUT is not set`.
     - Touch-to-`foot` typing latency, bottom-edge `wvkbd` anchoring without focus steal, password-field masking (no clipboard leakage, no keylogging), and kiosk escape lockdown verified on hardware.
