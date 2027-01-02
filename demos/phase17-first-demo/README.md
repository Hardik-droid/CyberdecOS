# CyberspaceOS Phase 17: first demo

A native GTK3/Cairo desktop-area prototype of the glass launcher, separate from
the integrated Rust/Slint desktop already in Phase 17. This folder contains the
renderer, touch gesture and cached transition source, original project
wallpaper and precomputed glass background, test sources and preview tools.
The native source follows the later Phase 17 motion update; the Browser tile
uses an original teal globe glyph drawn directly with Cairo primitives.

## Preview on Linux

Use a supported Linux x86-64 environment with GCC, a C toolchain, and the
installed GTK3, GDK3, GLib, GObject, Cairo and GTK layer-shell runtime libraries
(the build script links their shared-library SONAMEs). Install a compatible
Liberation Sans system font for matching text. FFmpeg is optional for video.
No root access, GUI display server or tablet is needed for the preview commands.

From this directory:

```sh
bash run-tests
bash build
```

The first command compiles and exercises the layout and real input-handler
code with generated GDK event sequences. The second compiles the desktop
renderer and saves five PNG previews of the home, applications, controls and
calendar views in portrait and landscape layouts. These previews use example
clock, memory and battery readings, not physical hardware telemetry.
Optionally, generate a local animation preview:

```sh
bash preview-video
```

View the generated PNG files or phase17-first-demo.mp4 with your usual viewer.
Outputs and executables remain untracked.

## Scope and safety

This is the first source demo, not an installer, ISO, boot image or finished
desktop replacement. The original integrated desktop, Drift artwork, kernels,
boot and recovery recipes are unchanged by the addition. The retained desktop
runtime source expects installed system apps and the Phase 17 session
environment; do not run its non-preview entry point on an unrelated host.
The preview and tests do not install apps, modify the system, attach a
device, boot anything, or perform internal-storage writes. This folder omits
device-specific launcher scripts, deploy/install tools, unrelated companion
features and Android images or packages. There is no functioning Android
runtime in this demo. An optional package-availability hook remains in the
original renderer; it is inactive in the standalone preview.

The gesture model tracks a single contact; drag progress follows input,
reverse/cancel settles back, and cached Cairo surfaces limit redraw work.
Reduced motion is available. The test harness supplies synthetic events and
records launches without starting real apps. Render timings, frame samples
and simulated gestures do not establish physical tablet FPS, battery life,
Wayland compositor/device touch behavior or end-to-end app operation.

## License

See the repository's [license scope](../../LICENSE_SCOPE.md) and
[GNU GPL version 3](../../LICENSE) for project-owned material. External
assets, system fonts and libraries retain their own terms; the preview
does not vendor or relicense system libraries or fonts. See
[third-party notices](../../THIRD_PARTY_NOTICES.md).
