> **CyberspaceOS — Phase 17 experimental source candidate:** Kinetic Glass personalization, separately verified ARM64 kernel and manually opted-in Waydroid integration for TB-X304L. [Integration and safety guide](docs/phase-reports/phase-17.md). Not an installable release. No physical acceptance, no GApps bundled, do not flash.

# CyberspaceOS

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="crates/shell/ui/assets/cyberspaceos-01-drift-white-wordmark.svg">
  <img alt="CyberspaceOS Drift" src="crates/shell/ui/assets/cyberspaceos-01-drift-black-wordmark.svg" width="310">
</picture>

Native minimal Debian 13 (`trixie`) Linux distribution built phase by phase following [CYBERDECK_PLAYBOOK.md](./CYBERDECK_PLAYBOOK.md).

- **Primary target:** `virtual-x86_64` — Debian `amd64`, generic Debian kernel, QEMU direct Linux boot.
- **Secondary target:** `tablet-tbx304l` — Debian `arm64`, custom MSM8917 kernel and verified board DTB for Lenovo Tab 4 10 LTE (TB-X304L). Independent hardware port; **no tablet writes in Phases 00–09**.
- **Host workflow:** Windows 11 Home (Windows PowerShell 5.1) orchestrates repository checks, artifact verification, and future CI/remote Linux builds. WSL and Docker Desktop are not required.

## Current Phase
Phase `17` — source integration candidate (BLOCKED pending combined ARM64 rootfs, matched RAM-only build and physical acceptance). See [STATE.json](./STATE.json) and [Phase17 guide](./docs/phase-reports/phase-17.md). Original Phase16 guide and p14b-b07 rollback remain separate.

## Windows Commands (Implemented in Phase 00)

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

Unimplemented future commands (`build`, `verify`, `boot`, `vm`, `flash`, `release`, etc.) explicitly exit nonzero with a clear message.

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
