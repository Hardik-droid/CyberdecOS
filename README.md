# CyberspaceOS

CyberspaceOS is an experimental, touch-first Linux workspace for low-resource tablets, built on Debian 13 (Trixie). The native desktop uses Rust, Slint and Wayland. The goal is a lightweight, customizable Linux experience with optional Android application compatibility.

> **Development preview, not an installable release.** Explore the [Phase 17 first demo](https://github.com/Hardik-droid/CyberdecOS/tree/phase17-first-demo/demos/phase17-first-demo), a standalone native GTK3/Cairo UI preview. The separate integrated Rust/Slint source candidate remains on the [Phase 17 development branch](https://github.com/Hardik-droid/CyberdecOS/tree/phase17-liquid-ram-test01). The matched experimental ARM64 RAM candidate [built successfully in CI](https://github.com/Hardik-droid/CyberdecOS/actions/runs/52587215064); final physical tablet UI acceptance and Android or Google apps runtime are not verified. Do not flash this source candidate.

## Phase 17 preview gallery

![CyberspaceOS landscape home, native GTK3/Cairo renderer preview](https://raw.githubusercontent.com/Hardik-droid/CyberdecOS/f7c80934715c029b09254f633eb54ee9bb82ae0b/docs/screenshots/phase17-first-demo/landscape-home.png)

*Actual Linux desktop-area render (1280 × 752), with example system readings. This is a preview, not a photograph of a physical tablet or verified device telemetry.*

[View all five verified renders: landscape and portrait Home, Applications, Control Center, and Calendar](https://github.com/Hardik-droid/CyberdecOS/tree/phase17-first-demo/demos/phase17-first-demo#screenshot-gallery).

## Project status

| Development line | Status |
| --- | --- |
| `main` (Phase 03) | Virtual x86_64 Debian build and QEMU serial boot verified; GUI and physical tablet not verified on this branch. |
| [Phase 17](https://github.com/Hardik-droid/CyberdecOS/tree/phase17-liquid-ram-test01) | Kinetic Glass desktop and Drift identity; native UI component tests, a separately verified ARM64 kernel, and opt-in Waydroid compatibility research. Matched ARM64 RAM candidate built successfully in CI; physical acceptance and Android runtime remain unverified. |
| [Phase 17 first demo](https://github.com/Hardik-droid/CyberdecOS/tree/phase17-first-demo/demos/phase17-first-demo) | Standalone GTK3/Cairo native preview, 16 layout checks, 184 simulated input-event checks and five actual rendered views. Not integrated with the device desktop and not an installer. |

Read the [Phase 17 integration and safety guide](https://github.com/Hardik-droid/CyberdecOS/blob/phase17-liquid-ram-test01/docs/phase-reports/phase-17.md) before attempting any build. The project does not bundle proprietary Google apps.

## Targets

- **Primary target:** `virtual-x86_64` — Debian `amd64`, generic Debian kernel, QEMU direct Linux boot.
- **Secondary target:** `tablet-tbx304l` — Debian `arm64`, custom MSM8917 kernel and verified board DTB for Lenovo Tab 4 10 LTE (TB-X304L). Independent hardware port; **no tablet writes in Phases 00–09**.
- **Host workflow:** Windows 11 Home (Windows PowerShell 5.1) orchestrates repository checks, artifact verification, and future CI/remote Linux builds. WSL and Docker Desktop are not required.

## Current Phase
The default branch records Phase `03` (verified virtual Linux boot). The current development preview lives on the Phase 17 branch linked above. See [STATE.json](./STATE.json) and [Phase 03 report](./docs/phase-reports/phase-03.md) for the baseline, and the separate Phase 17 state for its development limitations.

## Safe Windows entry points

```powershell
# Inspect host environment, tool availability, and disk space (exits 0 when optional tools are absent)
powershell -NoProfile -File .\cyberdeck.ps1 doctor

# Emit machine-readable JSON doctor report
powershell -NoProfile -File .\cyberdeck.ps1 doctor -Json

# Fail nonzero if a specific tool required for an upcoming operation is missing
powershell -NoProfile -File .\cyberdeck.ps1 doctor -Require git,qemu-system-x86_64

# Validate STATE.json and config/targets/*.toml, then show project status
powershell -NoProfile -File .\cyberdeck.ps1 status

# Show CLI help
powershell -NoProfile -File .\cyberdeck.ps1 help
```

Refer to the playbook and branch-specific phase reports for implemented build and smoke-test commands. Never use unverified installation or flash commands.

## Key Files
- [AGENTS.md](./AGENTS.md) — Permanent engineering, device safety, security, and architecture rules.
- [STATE.json](./STATE.json) — Machine-readable phase and target verification state.
- [config/targets/virtual-x86_64.toml](./config/targets/virtual-x86_64.toml) — Virtual edition target configuration.
- [config/targets/tablet-tbx304l.toml](./config/targets/tablet-tbx304l.toml) — Tablet edition target configuration (unverified tablet fields intentionally unset).
- [cyberdeck.ps1](./cyberdeck.ps1) — Windows CLI entrypoint (`doctor`, `status`, `help`).
- [scripts/windows/Doctor.ps1](./scripts/windows/Doctor.ps1) — Read-only host capability detector.
- [scripts/windows/Validate-Project.ps1](./scripts/windows/Validate-Project.ps1) — Validator for `STATE.json` and target configs.
- [scripts/windows/validate_configs.py](./scripts/windows/validate_configs.py) — Python 3.11+ `tomllib` / `json` validator invoked by `Validate-Project.ps1`.

## Safety Boundary
This repository does not flash, erase, unlock, or modify any tablet hardware during Phases 00–09. Never boot a VM image on the TB-X304L.


## Contributing

This repository is public for development and technical review. Please start with a focused issue, preserve the [engineering and device safety rules](./AGENTS.md), and include reproducible test evidence. Do not include credentials, personal device identifiers, proprietary firmware or Google apps. Original project-owned userspace and documentation are licensed under [GPL-3.0-only](./LICENSE), within the [license scope](./LICENSE_SCOPE.md). Third-party materials retain their own terms; see [third-party notices](./THIRD_PARTY_NOTICES.md).
