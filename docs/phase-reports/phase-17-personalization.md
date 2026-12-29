# CyberspaceOS Screens Studio — Phase 17 Kinetic Liquid Glass x86_64-verified source candidate
Base: exact Drift source archive SHA256 b3d512aae17235ff7c852b334ec4e09a6515a27e4d3eff7648446c731d800c4a / local Phase16 commit a6a100fab5008043b10c1f7de478a65fcdd460ac.

The Screens button in the workspace header opens three tabs:
- Appearance: decorative lock-screen preview (not secure authentication; a normal client window cannot implement a trusted compositor lock).
- Standby: manually entered decorative clock display. Low-motion phase is opt-in and steps every 2 seconds only when its page is visible; no idle daemon, display power policy, or authentication.
- Home: choose one of four built-in original palettes, three clock styles, widget visibility and compact or comfort grid. Widget cards and density apply in the actual Touch Home layout; select that layout using Controls.

Persistence: validated bounded settings in the current user's verified tmpfs/ramfs runtime directory; otherwise memory-only. Preferences reset at reboot by design. No eMMC, mount, flash, or new daemon. No imported or copied third-party wallpapers. No promises of physical ARM64 rendering or session security.

Visual revision: four original prism-wave vector glass wallpapers; translucent layered gradient controls, larger typography, glass widget surfaces and icon glints. Native Slint render at actual 1280×800 tablet resolution (and rotated 800×1280). The new GlassAction component uses actual pointer-state driven compression (bounded 3px), horizontal deflection (±7px) and vertical deflection (±3px), specular reflection tracks pointer position, and the 260ms overshoot easing returns to neutral. Motion is opt-in via Fluid motion: On and disabled otherwise. These native event-driven animations stop at rest; there is no resident continuous fluid simulation. Thick layered translucent borders are visible even at rest. GPU backdrop blur and lens refraction are not implemented: static precomposed SVG gradients and bounded primitive effects keep work limited on software rendering. No claim of Retina hardware.

Typography: official Inter 4.1 unmodified Light, Regular, Medium, SemiBold and Bold TTFs (<2.1MB), SIL OFL 1.1. Pinned upstream archive and per-file SHA-256, copyright/license in assets/fonts/inter-4.1. Inter is native default for desktop, firstboot and shell; clock uses Inter for normal/light, monospace for fixed-digit mode. Slint does not expose a verified tnum OpenType setting for this component; no claim of enabled Inter tabular numerals. System fallback remains renderer-dependent; physical tablet language coverage not verified. No Apple proprietary fonts. Native renderer screenshots show the typography.

Changed only:
- crates/shell/src/lib.rs
- crates/shell/src/personalization.rs
- crates/shell/src/bin/desktop.rs
- crates/shell/ui/desktop_shell.slint
- crates/shell/ui/personalization.slint
- crates/shell/ui/main.slint
- crates/shell/ui/firstboot.slint
- crates/shell/ui/assets/fonts/inter-4.1/{five TTFs,OFL.txt,PROVENANCE.txt}
- crates/shell/ui/assets/glass-{aurora,dusk,tide,slate}.svg

Reproduce: compile with Rust 1.97.1 and locked Slint 1.19.0 dependencies. The Phase16 GitHub native-smoke fixture procedure still applies. New smoke tests interact with customization controls, tablet layout and landscape/portrait render outputs.

Verification: actual locked offline Rust 1.97.1 build of cyberdeck-desktop completed (Slint 1.19.0). Shell library tests 50/50 including 3 personalization tests. Actual native Rust smoke passed 21 landscape and portrait framebuffer captures, real harmless XDG fixture spawn, prior workspace/theme/navigation regressions, customization taps, preference changes, fullscreen standby, held/moved/released kinetic events, and compact Touch Home. x86_64 debug/unoptimized run took 115.8 seconds for the complete smoke and all frame captures, child peak RSS 43,556 KiB; this is not a tablet performance benchmark. Native executable SHA256 67985adb57b07bf728aac968b50d05c29bf7494a1c8ccd8c0ff2548d13d1b024.
Independent native Slint C++ fixture verified held and moved gesture pixels, exact return to baseline, a single release callback, zero active animations at rest, and zero change with reduced motion. No continuous physical fluid solver or real ray-traced refraction.
The local x86_64 host lacked fontconfig.pc; independent system Fontconfig 2.15.0 shared ABI was verified, scoped link metadata pointed to that real library, no host packages modified. For standard Debian dev environments install libfontconfig-dev as usual, and follow the Phase16 CI fixture.
ARM64 build and physical tablet acceptance are not verified; do not use x86_64 binary on Lenovo. No GitHub push or tablet flashing took place. 
Apply this overlay only over exact Drift Phase16 source archive identified above (copy paths, not an installer). Build using original Rust project and Phase16 target workflow. The source files have no device-write functionality beyond the existing project. The source-only integration retains this summarized x86 test evidence, not raw build logs.

Full screen opens from Appearance or Standby within the normal desktop window; tap to return. It does not cover other compositor layers or protect any data. Automatic desktop-wide idle trigger is deliberately absent: a trusted compositor idle protocol was not verified on this build.

