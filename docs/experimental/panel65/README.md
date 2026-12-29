# CyberspaceOS: separate experimental 65 Hz panel mode

**Opt-in only, NOT hardware certified. Do not flash, force modes, or use this as a boot image.**
Exact Lenovo TB-X304L panel previously documented by physical read-only Android DT:
`qcom,mdss_dsi_nt35521s_boe_wxga_video` (BOE NT35521S, 800x1280, 24 bpp RGB888, WLED).
The pinned kernel 7.1.3 commit is ff52314fba7f37c54a1d859572ead3784be6e241.
Exact driver is [panel-lenovo-tbx304x-nt35521s-boe.c](https://github.com/msm89x7-mainline/linux/blob/ff52314fba7f37c54a1d859572ead3784be6e241/drivers/gpu/drm/panel/msm89x7-generated/panel-lenovo-tbx304x-nt35521s-boe.c#L232-L251).
Its existing hardware mode is fixed at 60Hz, no manufacturer 65/70Hz support proven.

| Timing | Original 60 Hz | Optional 65 Hz |
|---|---:|---:|
| Active pixels | 800 x 1280 | unchanged |
| H front / sync / back | 200 / 4 / 80 | unchanged |
| V front / sync / back | 20 / 4 / 16 | unchanged |
| H/V total | 1084 / 1320 | unchanged |
| Pixel clock, kHz (integer truncation) | 85,852 | 93,007 |
| DSI lanes / format / video flags | 4 / RGB888 / existing burst mode | unchanged |
| Preferred | YES | NO |
| Available by default | YES | NO |

This amounts to +8.33% pixel scan clock; not a guarantee of panel capability, DSI throughput, app FPS or touch responsiveness.
No voltages, clocks outside the mode pixel clock, power sequence, panel commands, reset, backlight, DTB, or porches change.
The 60Hz mode's source is byte-identical and existing DRM helper marks it preferred. Patch adds boot-only bool default false, read-only module param, returning original mode only unless explicitly enabled. At opt-in the additional mode is nonpreferred. No 70Hz mode.

## Isolated source/build boundary

Apply `panel65-opt-in.patch` only to a separate fresh checkout of exact kernel commit:
`git apply --check panel65-opt-in.patch` then `git apply panel65-opt-in.patch`.
Do not apply to the in-progress GApps kernel or stable rollout. Use exact matching hardware config, DTB, modules and boot/rootfs hash/size verification from repository, with a distinct kernel release suffix `-cyberdeck-tbx304l-panel65-exp` (disable auto localversion suffix and set LOCALVERSION explicitly). A separate temporary RAM-only boot candidate must be built/verified.
The optional mode remains hidden unless that **separately reviewed experimental boot** sees boot-only commandline
`panel_lenovo_tbx304x_nt35521s_boe.experimental_65hz=1`. Observe module parameter as yes and boot default preferred 60 first. No boot with altered mode by default, no persistence and no mode selection automated at startup. A compositor can choose its own mode policy; only actual device acceptance can establish it honors preferred 60.

## First physical trial, strictly gated

1. Verify rollback p14b-b07 is local and boots; physical baseline 60Hz stable; separate experimental image/rootfs/modules pair passed matched SHA, RAM and TB-X304L hardware audits. No flash/write/mount of internal eMMC.
2. Verify actual native DSI output, e.g. `wlr-randr` (don't assume its name) shows preferred 800x1280 60Hz and nonpreferred 65Hz. Confirm model and experimental kernel release. If the compositor boots at anything other than 60Hz or rejects advertised modes, stop. Check touch, backlight and no visible artifact. Establish an independently reachable control/recovery path before changing display.
3. As the non-root Wayland session user, with a working external control path and stable power, the optional script `sh panel65-trial.sh DSI-1` requires correct ARM64 tablet, unique experiment release, RAM-boot and opt-in indicators, advertised-mode dryrun and interactive literal TEST65. It selects only the advertised modes (not --custom-mode), arms an independent 15-second watchdog, briefly requests 65 and always attempts 60 restoration. The official command syntax is [Debian wlr-randr](https://manpages.debian.org/trixie/wlr-randr/wlr-randr.1.en.html). Do not use this on current stable or a different monitor.
4. Measure visually, actual mode/refresh and panel output, flicker/tearing, Goodix touch edges/corners and input, brightness, thermal behavior, DRM errors. Accept only if physical evidence matches. If blackout, artifacts, flicker, thermal trouble or compositor/DRM errors occur, stop; watchdog may not work if kernel or DSI hangs, so power-cycle and return to the prior known-good RAM-only image. Never modify firmware, use voltage workarounds or persist the experimental mode.
5. Repeat stability/recovery only after the short trial and safe revert works. Record evidence with exact boot image hash and actual UTC observed result. If 65 fails remain 60. No manufacturer support or safety claim.

## Evidence
- Separate exact source patch, not included in the existing GApps kernel build.
- Six source/guard regression tests passed, including stock mode equality, all power/DSI code unchanged, default-off/read-only parameter, preferred stock and nonpreferred experimental, 65Hz timing arithmetic/no 70Hz expression, no custom-mode/persistent action. Actual cloud script refused non-ARM64 target.
- Isolated actual ARM64 panel object build **PASS** with pinned config and signed Debian cross GCC14.2/binutils 2.44. ELF64 AArch64 relocatable output verified separately; object not included in source. Symbol proof shows parameter, zero-initialized BSS default false, and get_modes function. No physical mode was applied. Source-only copy contains the optional patch and trial instructions, not compiled object, full boot image or tablet proof.
