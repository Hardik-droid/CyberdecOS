# Phase 14C — Wayland Virtual Keyboard & Cage Protocol Audit

- **Target stack:** Debian 13 (`trixie`) ARM64 (`p14a-b01`), `cage` `0.2.0-2`, `libwayland-client0/server0` `1.23.1-3`, `libxkbcommon0` `1.7.0-2`, `foot` `1.21.0-2`, `seatd`, `libinput10`
- **Kernel config baseline:** `p13e-b02/reports/kernel.config` carried into `p13e-b03-r3` (`# CONFIG_INPUT_UINPUT is not set`, line 2207)
- **Live runtime protocol dump status:** **`NOT_STARTED`** (requires physical TB-X304L or ARM64 Cage session running `wayland-info` / `wl_registry` inspection)

---

## 1. Protocol & Compositor Audit (`cage 0.2.0-2`)

`cage` is a minimal single-window kiosk compositor built on `wlroots`. It is well suited for running a single full-screen shell (`cyberdeck-shell`) cleanly with software rendering (`WLR_RENDERER=pixman`), and launching one foreground child (such as `foot`) that takes over the screen until exit. That same kiosk design imposes hard constraints on external on-screen keyboards (OSKs):

| Mechanism / Protocol | Role | Compatibility with `cage 0.2.0-2` + `p13e-b03-r3` | Audit Verdict |
| --- | --- | --- | --- |
| **`zwp_text_input_v3`** | Client protocol declaring focused text field, input purpose (text/password), and surrounding context | Exposed by `wlroots`-based compositors for clients such as `foot` / GTK / Slint when an input-method service is bound; `cage` itself provides **no built-in OSK UI**. | **Insufficient alone** (requires an IME/OSK partner compositor surface) |
| **`zwp_input_method_v2`** | Compositor-to-IME protocol used by OSKs (`squeekboard`, `wvkbd`) to receive focus/purpose and commit text | `wlroots` implements the server side, **but** `cage`'s single-toplevel kiosk layout does not manage floating/anchored overlay surfaces for an external IME client. Running a separate OSK window conflicts with kiosk fullscreen focus rules. | **Blocked under `cage` kiosk layout** (needs multi-surface/layer-shell compositor) |
| **`zwp_virtual_keyboard_v1`** | Allows an OSK client to synthesize Wayland key events for the focused surface without kernel `uinput` | Works with `wlroots` compositors that also support `zwlr_layer_shell_v1` so the keyboard can render as a non-focus-stealing bottom strip (e.g., `wvkbd` under `labwc`/`sway`). Under `cage`, an external OSK cannot reliably float alongside `cyberdeck-shell` or `foot`. | **Deferred to Phase 14D** (viable after layer-shell compositor evaluation) |
| **Focus management** | `cage` focuses the single active toplevel window and restores focus when a child exits | Launching an external OSK as a regular toplevel steals focus from the target text field, breaking text entry and creating risk of keystrokes targeting the wrong window. | **Unsuitable for separate-window OSK** |
| **Kernel `uinput` (`CONFIG_INPUT_UINPUT`)** | Userspace daemon injects synthetic kernel `evdev` keyboard events globally | **`# CONFIG_INPUT_UINPUT is not set`** (line 2207 of `p13e-b02/reports/kernel.config`, carried into `p13e-b03-r3`). Also unavailable to unprivileged `cyber` user without root or broad `/dev/uinput` permissions. | **Unavailable & intentionally not enabled** |

> **Package note:** Debian 13 `trixie` `cage` (`0.2.0-2`) declares a hard dependency on `xwayland` (`xserver-xorg*` remains excluded per `scripts/linux/build-tablet-rootfs.sh`). Neither `wvkbd`, `squeekboard`, nor `labwc` is currently included in `p14a-b01`.

---

## 2. Why `p14b-b05` Uses Direct In-Process Slint Virtual Keyboard

For first-boot password setup, login/lock screens, and `CyberDeckShell` input fields, `p14b-b05` embeds the virtual keyboard **directly in-process inside Slint**:

- **Zero focus stealing:** Key taps invoke callbacks directly inside the same Slint event loop and update the focused field without switching Wayland toplevel focus.
- **Zero root / zero privileged helpers:** Runs entirely as the unprivileged `cyber` user (or locked down first-boot session); no `uinput` daemon, no `SUID` helper, and no `/dev/input` write access.
- **Zero `uinput` / zero kernel rebuild:** Preserves `# CONFIG_INPUT_UINPUT is not set` in `p13e-b03-r3`.
- **Reliable under `cage` software rendering:** Renders deterministically via `WLR_RENDERER=pixman` and `SLINT_BACKEND=winit-software` with zero external compositor protocol dependencies.
- **Deterministic layout & touch targets:** Key heights/spacing can be tuned directly for the `1280×800` tablet screen (`>= 44 px` tap targets).

### Honest Scope Limit

An in-process Slint virtual keyboard **only sends input to Slint-rendered UI** (first-boot setup, login/lock screen, and `CyberDeckShell` views). It **cannot** type into separate Wayland client processes such as `foot` (`1.21.0-2`).

---

## 3. Non-Root Wayland Protocol Path for External Clients (`foot`) — Phase 14D

To enable touch-only typing inside external Wayland applications (starting with `foot`) without root or `uinput`, Phase 14D should evaluate these options in priority order:

1. **Primary candidate: Layer-shell `wlroots` compositor (`labwc` or `sway`) + `wvkbd`**
   - Uses `zwlr_layer_shell_v1` to anchor the OSK cleanly at the bottom edge without stealing focus from `foot` or `cyberdeck-shell`.
   - Uses `zwp_virtual_keyboard_v1` (and optionally `zwp_text_input_v3` / `zwp_input_method_v2`) purely over Wayland sockets as unprivileged `cyber`.
   - Keeps `# CONFIG_INPUT_UINPUT is not set`.
   - **Required gate:** Verify exact Debian 13 `trixie` ARM64 package footprint, RAM/RSS overhead on `2 GiB` DDR, kiosk lock-down config (disabling unwanted Alt-Tab/floating escapes), software rendering performance (`pixman`), and live `wayland-info` protocol listing on TB-X304L.
2. **Alternative: Embedded / custom kiosk compositor extension**
   - Extend a minimal `wlroots` compositor (or fork `cage`) with a reserved overlay layer and scoped `zwp_virtual_keyboard_v1` routing limited to the active client.
   - Higher maintenance and security review burden than reusing Debian-packaged `labwc`/`sway` + `wvkbd`.
3. **Interim bring-up workaround (Phase 14C/14D):**
   - Physical USB OTG keyboard via standard `evdev` works immediately under `cage` and `foot` without any OSK protocol changes.

---

## 4. Security Properties

| Property | In-Process Slint OSK (`p14b-b05`) | Phase 14D `wlroots` + `wvkbd` Goal |
| --- | --- | --- |
| **No keylogging** | No global `evdev` listener; key presses are never logged or written to disk/journal | Must disable any key-echo/debug logging flags; scoped to Wayland seat |
| **No network** | Zero network sockets or remote IME dependencies | Local Unix domain Wayland socket only (`$XDG_RUNTIME_DIR`) |
| **No password clipboard leakage** | Password fields never invoke clipboard copy/paste or primary selection; masked glyph display; buffers cleared after submit | Verify OSK does not populate `wl_data_device` or commit secret text to logs; respect `text_input_v3` password purpose hint |
| **No unrestricted root helper** | Zero root processes, zero SUID binaries, zero `uinput` | Runs strictly as non-root `cyber` user; `# CONFIG_INPUT_UINPUT is not set` retained |

---

## 5. Open Verification Items (`NOT_STARTED`)

- [ ] Capture `wayland-info` (or `wl_registry` global list) from live `cage 0.2.0-2` on TB-X304L to confirm exact runtime globals advertised in `p14a-b01`.
- [ ] Verify Slint in-process virtual keyboard touch responsiveness, key repeat behavior, and password masking on `1280×800` rotated tablet display.
- [ ] Benchmark `labwc`/`sway` + `wvkbd` ARM64 Debian 13 `trixie` RSS and touch-to-`foot` latency in Phase 14D before selecting the external-client OSK stack.
