# Phase 14C — TB-X304L Goodix GT911 Touchscreen Audit

- **Target hardware:** Lenovo Tab 4 10 LTE (`TB-X304L`, Qualcomm MSM8917-PMI8937, ARM64)
- **Physical touch validation status:** **`NOT_STARTED`** (audit performed offline against built `p13e-b02` artifacts carried into `p13e-b03-r3`)
- **Kernel/DTB verdict:** **NO kernel or DTB rebuild required for initial touchscreen bring-up.** All required bus, touchscreen, input, display, and backlight drivers are compiled built-in (`=y`) and the DTB nodes are active (`status = "okay"`).

---

## 1. Evidence Sources

Inspected read-only from `d:\tab\CyberDeckOS\artifacts\p13e-b02\reports\`:

| Artifact | Key Metadata |
| --- | --- |
| `dtb-verify.json` | `msm8917-lenovo-tbx304l-cyberdeck.dtb` (`50,758` bytes, SHA-256 `fa4fb63df73f8827cd8752b009abee99bd5e47eab8b224d5000a0912877e5536`) |
| `msm8917-lenovo-tbx304l-cyberdeck.dts` | Decompiled DT verified against `dtb-verify.json` (`upstream-dts-preserved.txt` confirms upstream `msm8917-lenovo-tbx304x.dts` unmodified) |
| `kernel.config` | `msm89x7-mainline/linux` branch `msm89x7/7.1.3` @ `ff52314fba7f37c54a1d859572ead3784be6e241` |

---

## 2. Device Tree Node Audit

### 2.1 I2C Controller: `/soc@0/i2c@78b7000` (DTS lines 2164–2177)

| Property | DT Value | Resolved Meaning |
| --- | --- | --- |
| `compatible` | `"qcom,i2c-qup-v2.2.1"` | Qualcomm BLSP1 QUP I2C v2.2.1 |
| `reg` | `<0x78b7000 0x600>` | MMIO base `0x078b7000`, size `0x600` |
| `interrupts` | `<0x00 0x61 0x04>` | GIC SPI `97`, level-high trigger |
| `clocks` / `clock-names` | `<0x03 0x24 0x03 0x21>` (`"core"`, `"iface"`) | `clock-controller@1800000` (`qcom,gcc-msm8917`) |
| `dmas` / `dma-names` | `<0x6b 0x08 0x6b 0x09>` (`"tx"`, `"rx"`) | `dma-controller@7884000` (`qcom,bam-v1.7.0`) |
| `pinctrl-0` (`"default"`) | `<0x72>` (`blsp1-i2c3-default-state`) | `gpio10`, `gpio11`, `function = "blsp_i2c3"`, `drive-strength = 2`, `bias-disable` |
| `pinctrl-1` (`"sleep"`) | `<0x73>` (`blsp1-i2c3-sleep-state`) | `gpio10`, `gpio11`, `function = "gpio"`, `drive-strength = 2`, `bias-disable` |
| `status` | `"okay"` | Enabled at boot |

### 2.2 Touchscreen Controller: `/soc@0/i2c@78b7000/touchscreen@5d` (DTS lines 2179–2192)

| Property | DT Value | Resolved Meaning |
| --- | --- | --- |
| `compatible` | `"goodix,gt911"` | Goodix GT911 / GT9xx mainline driver (`CONFIG_TOUCHSCREEN_GOODIX`) |
| `reg` | `<0x5d>` | 7-bit I2C address `0x5d` |
| `interrupts-extended` | `<0x38 0x41 0x02>` | `pinctrl@1000000` (`qcom,msm8917-pinctrl`), **GPIO 65**, `IRQ_TYPE_EDGE_FALLING` (`0x02`) |
| `reset-gpios` | `<0x38 0x40 0x01>` | `pinctrl@1000000`, **GPIO 64**, `GPIO_ACTIVE_LOW` (`0x01`) |
| `pinctrl-0` (`"default"`) | `<0x74>` (`touch-default-state`) | `gpio64`, `function = "gpio"`, `drive-strength = 8`, `bias-pull-up` |
| `AVDD28-supply` | `<0x75>` | `pm8937` RPM regulator `l10` (`0x2ab980` = **2.8 V** fixed min/max) |
| `VDDIO-supply` | `<0x57>` | `pm8937` RPM regulator `l5` (`0x1b7740` = **1.8 V** fixed min/max) |
| `touchscreen-size-x` | `<0x320>` | **800** (native portrait X) |
| `touchscreen-size-y` | `<0x500>` | **1280** (native portrait Y) |
| `touchscreen-inverted-x` | present (boolean) | Kernel/driver inverts X axis |
| `touchscreen-inverted-y` | present (boolean) | Kernel/driver inverts Y axis |

### 2.3 Display & Backlight Pairing (`dtb-verify.json`)

| Node | Path | Compatible | Status |
| --- | --- | --- | --- |
| Panel | `/soc@0/display-subsystem@1a00000/dsi@1a94000/panel@0` | `"lenovo,tbx304x-nt35521s-boe"` | Native `800×1280` portrait |
| Backlight | `/soc@0/spmi@200f000/pmic@3/leds@d800` | `"qcom,pmi8950-wled"` | `"okay"` |

---

## 3. Kernel Config Audit (`p13e-b02/reports/kernel.config`)

| Symbol | Line | Value | Bring-Up Impact |
| --- | ---: | --- | --- |
| `CONFIG_TOUCHSCREEN_GOODIX` | 2133 | `=y` | Built-in GT911/GT9xx driver |
| `CONFIG_INPUT_TOUCHSCREEN` | 2110 | `=y` | Touchscreen input subsystem built-in |
| `CONFIG_INPUT_EVDEV` | 2062 | `=y` | `/dev/input/event*` built-in |
| `CONFIG_I2C_QUP` | 2359 | `=y` | BLSP1 QUP I2C controller built-in |
| `CONFIG_DRM_MSM` | 3619 | `=y` | Qualcomm MDP5/DSI DRM driver built-in |
| `CONFIG_DRM_PANEL_LENOVO_TBX304X_NT35521S_BOE` | 3825 | `=y` | Matches DT panel compatible |
| `CONFIG_BACKLIGHT_QCOM_WLED` | 3941 | `=y` | Matches DT PMI8950 WLED backlight |
| `CONFIG_INPUT_UINPUT` | 2207 | `# not set` | Virtual kernel input device disabled (see Wayland keyboard audit) |

Additional verified context:
- `CONFIG_I2C_CHARDEV=m` (line 2320): userspace `i2c-dev` diagnostic tools are not built-in unless module is loaded.
- `CONFIG_TOUCHSCREEN_GOODIX_BERLIN_I2C` / `_SPI` (lines 2134–2135): not set (not needed for GT911).
- `CONFIG_DRM_SIMPLEDRM=y` (line 3881): fallback only if bootloader enables `/chosen/framebuffer@90001000` (currently `status = "disabled"` in DTB).

---

## 4. Coordinate Space & Rotation Risk

The DT panel (`lenovo,tbx304x-nt35521s-boe`) and GT911 touch node (`800×1280` with `touchscreen-inverted-x` and `touchscreen-inverted-y`) are **native portrait**, while `CyberDeckShell` targets a **`1280×800` landscape** layout.

Until verified physically on the TB-X304L, the exact combination of:
1. Compositor output rotation (`90° CW` vs `270° CW` via wlroots/Cage transform),
2. Kernel `touchscreen-inverted-x` / `touchscreen-inverted-y` matching this unit's digitizer orientation, and
3. `libinput` / Wayland compositor mapping of touch coordinates to the rotated output

remains **`UNVERIFIED`**. The pure-std helper module `crates/shell/src/touchscreen.rs` provides `probe_touchscreen_devices()`, `parse_proc_input_devices()`, `transform_coordinates()` (supporting all 4 orientations + axis inversion + clamping), and `TouchDiagnosticState` (tracking multitouch slots, event rate, and a 5-target 4-corner + center calibration check).

---

## 5. Hardware Verification Checklist (`NOT_STARTED`)

Run on the physical TB-X304L once booted into Phase 14C/14D:

- [ ] **Driver probe:** `dmesg | grep -iE 'goodix|78b7000|gt911|l10|l5'` shows `goodix,gt911` bound at `0x5d` with zero `-EPROBE_DEFER`, regulator, or I2C NACK errors. (Note: verify whether hardware responds at `0x5d` vs GT911 alternate address `0x14` if probe fails.)
- [ ] **Input node & permissions:** `/proc/bus/input/devices` lists `Goodix Capacitive TouchScreen` with `Handlers=event*` and `EV_ABS`; verify non-root `cyber` user access via `seatd`/`systemd-logind` (do not run GUI as root).
- [ ] **`EV_ABS` & multitouch capability:** Confirm `EV_ABS`, `ABS_MT_POSITION_X`, `ABS_MT_POSITION_Y`, `ABS_MT_SLOT`, and `INPUT_PROP_DIRECT` via `evtest` or `libinput debug-events`. Confirm reported axis maxima match `800×1280` (DT `0x320 × 0x500`).
- [ ] **Multitouch slots:** Hold 2+ simultaneous fingers; confirm distinct `ABS_MT_SLOT` tracking with clean press/release (`tracking_id == -1`) and zero stuck contacts.
- [ ] **Orientation alignment (`800×1280` → `1280×800`):** Verify compositor rotation matches physical landscape viewing angle (USB/buttons position) and touch tracks finger direction without mirrored or swapped axes.
- [ ] **Edge & corner accuracy:** Tap all 4 corners (top-left, top-right, bottom-left, bottom-right) and center; confirm all 5 targets register cleanly with no dead bezel margin or axis drift.
- [ ] **Idle stability:** Leave screen untouched for 60 s; confirm zero ghost touches or spurious IRQ storms in `/proc/interrupts`.
- [ ] **Evidence capture:** Record UTC timestamp, build ID, `dmesg` snippet, `/proc/bus/input/devices` excerpt, `libinput debug-events` sample, and photo/result of 5-target check.
