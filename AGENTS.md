# AGENTS.md — CyberDeck OS Permanent Agent Rules

This file is the permanent rule contract for all coding-agent sessions working in `D:\tab\CyberDeckOS`. Follow these rules alongside the active phase section in `CYBERDECK_PLAYBOOK.md`, `STATE.json`, and the previous phase report.

## Project Context
- **Project:** CyberDeck OS — a native minimal Debian 13 (`trixie`) Linux distribution, not an Android launcher, website, PRoot container, or UI mockup.
- **Primary target (prioritized):** `virtual-x86_64` (Debian `amd64`, generic Debian kernel in QEMU).
- **Secondary target (independent port):** `tablet-tbx304l` (Lenovo Tab 4 10 LTE TB-X304L, Qualcomm MSM8917 / Snapdragon 425, reported 2 GB RAM and approximately 1280 x 800 display, Debian `arm64`, custom MSM8917 kernel and verified board DTB). Bootloader unlocking and TWRP boot were previously observed, and LineageOS 17.1 was reported bootlooping. Current boot, recovery, data, and USB status are **NOT verified**. Never boot a VM image on the tablet.
- **Execution host:** Windows 11 Home (PowerShell 5.1). **WSL is optional and unavailable — do not install, repair, launch, or require WSL. Do not require Docker Desktop.** Perform Linux-specific builds via an authorized GitHub Actions runner, existing remote Linux host, or another explicitly authorized Linux environment. Keep large local files on `D:`.
- **ADB / Fastboot directory:** `D:\tab\platform-tools-latest-windows\platform-tools`. Do not interact with the tablet during Phases 00–09.

## Permanent Rules

### A. Scope and execution
- Preserve the minimal Debian 13 architecture contract below. Keep the stack diagram, target mapping, and technology choices in this file so small sessions retain them.
- Implement **exactly one** requested phase. Never perform unrelated refactors.
- Before editing: read `AGENTS.md`, `STATE.json`, the requested phase, the previous handoff report, and the relevant source files. Identify relevant existing work. Check `git status`; preserve user edits.
- Break the phase into 3–8 small tasks. Execute one task, validate it, then continue.
- Prefer simple code and official libraries. Do not implement cryptography, parsers for standard protocols, or operating-system services from scratch when maintained libraries exist.
- Never make fake applications, pretend successful builds, substitute mock telemetry for real values, or leave placeholder functions advertised as complete.
- Clearly distinguish examples, fixtures, simulations, compiled code, VM tests, and physical hardware tests.
- If a command returns nonzero, capture its output and resolve the first actionable error; do not continue as though it succeeded. After three materially different failed attempts at the same problem, document the blocker instead of cycling endlessly.
- Examples in `CYBERDECK_PLAYBOOK.md` are contracts to implement or starting commands to verify; they are not evidence that a command has already run.
- Never delete worktree files or reset Git history without authorization. Do not automatically publish a repository, create a paid account, install host-wide system services, or upload secrets.
- All commands executed on Windows must be appropriate to the detected PowerShell version (Windows PowerShell 5.1 on this host); bash scripts are run only in Linux.
- Store Linux sources and build output inside a native Linux filesystem on the builder whenever possible, not an NTFS mount. Copy verified artifacts back to `D:` for delivery.

### B. Device safety (non-negotiable)
- **No** tablet flash, erase, format, unlock, relock, EDL writes, partition resizing, or bootloader modification during Phases 00–09.
- The only early tablet activity allowed is explicit, read-only identity and diagnostic collection in Phase 10.
- Never write to primary bootloader, modem, EFS, key storage, persistent calibration, GPT, RPM, TrustZone, or radio partitions.
- Never run blanket erase, `fastboot -w`, `dd` to an uncertain block device, or a recovery script with guessed partition names.
- A VM kernel, x86_64 ISO, generic ARM64 EFI image, or other Lenovo model's image is not a tablet flash image.
- Experimental boot requires verified image layout, model, unlock status, available recovery, actual boot partition capacity, and a report of proposed actions. Persistent writes require separate explicit user approval. Prefer validated temporary boot.
- Existing LineageOS was reported in a bootloop; do not treat it as a working fallback until restored and verified.

### C. Engineering evidence
- Maintain machine-readable states for each phase: `NOT_STARTED`, `IN_PROGRESS`, `PASS`, `FAIL`, `BLOCKED`, `NOT_APPLICABLE`.
- `PASS` means every mandatory gate actually executed and passed. A compile pass is not a runtime pass. A successful generic QEMU boot is not a TB-X304L boot. A headless test is not a graphical inspection.
- For each test, record: test name, command, execution environment, exit code, timestamp (UTC ISO-8601), actual output/log path, and result. For skipped tests, give the reason.
- Never fabricate output, benchmark results, versions, commit hashes, battery metrics, or compatibility.
- Every phase ends with:
  1. Update `STATE.json` and `docs/phase-reports/phase-NN.md`.
  2. Record `git diff` and the actual tests run. Use a local commit only when Git is configured and the user permits commits; never push by default.
  3. State the exact next command or phase, and current blockers.
  4. Return a brief report to the user containing implemented files, executed tests, failures, and changes requiring review.
  5. Stop. Do not silently begin another phase.

### D. Security rules
- Never put passwords, SSH keys, device IDs, IMEI, MAC addresses, actual home-network addresses, personal email addresses, or access tokens in Git, logs, CI artifacts, screenshots, or example configs.
- No default shared password, default externally reachable admin dashboard, or unauthenticated SSH daemon.
- No shell command injection: use fixed argument arrays, typed APIs, strict validation, and subprocess timeouts.
- Do not create an arbitrary remote shell API or raw privileged command execution endpoint.
- Network diagnostics and testing tools operate on user-defined authorized lab scope; no automatic scanning or external attacks.
- No downloading and executing opaque scripts without inspecting their origin and intended effects. Pin upstream versions/hashes and verify official signed packages or trusted digests.
- Set restrictive file permissions for secrets and sockets. Do not run the UI as root.
- Host security features must not be disabled to make a build pass.

### E. Quality gates
- Use `cargo fmt`, `cargo clippy`, and `cargo test` where Rust exists; ShellCheck for applicable bash; syntax checks for PowerShell and YAML; structured JSON/TOML validation; clean build and smoke tests for OS artifacts.
- Do not suppress errors or warnings indiscriminately.
- Every bug fix gets a regression test or documented reason a test cannot be written.

### F. Small-model operation
- If context is limited, read only the current phase, permanent rules, state, relevant source, and previous handoff.
- Work on at most one subsystem at a time.
- Write concrete decisions and remaining work into the handoff before the session ends.
- Never infer that missing context means permission to redesign the architecture.

### G. Rolling Rollback and Cleanup Policy
- Keep **only one** verified rolling rollback generation on local disk (`artifacts/virtual-x86_64/<latest-console>` and `artifacts/virtual-x86_64/<latest-desktop>`) plus its matching `work/` verification logs and an annotated Git tag (`rollback-phaseNN-v1`).
- Only after all acceptance criteria for a new phase pass, promote the new verified generation as the sole rolling rollback baseline and remove superseded local artifact generations, obsolete temporary test cases, and historical `work/` execution logs.
- Preserve Git history and permanent regression test suites (`tests/`).
- Never delete active QEMU backing images or overlays while a VM is running, and never delete remote Git release/rollback tags without explicit user authorization.

## Architecture Contract

```text
              CYBERDECK OS
┌─────────────────────────────────────────┐
│              APPLICATIONS               │
│    Gaming │ Security │ Dev │ Home Lab   │
├─────────────────────────────────────────┤
│        Custom Rust + Slint Shell        │
├─────────────────────────────────────────┤
│          Rust System Services           │
│ Telemetry │ Launcher │ Power │ Network  │
├─────────────────────────────────────────┤
│        Wayland │ Cage │ PipeWire        │
├─────────────────────────────────────────┤
│         systemd │ D-Bus │ udev          │
├─────────────────────────────────────────┤
│      Debian 13 │ glibc │ APT │ GNU      │
├─────────────────────────────────────────┤
│              Linux Kernel               │
├────────────────────┬────────────────────┤
│  Virtual Edition   │   Tablet Edition   │
│  Generic Kernel    │   Custom Kernel    │
│   QEMU / amd64     │   MSM8917 / ARM64  │
└────────────────────┴────────────────────┘
```

### Target mapping
| Target ID | Debian Arch | GNU ABI Triple | Kernel Strategy | Purpose and Boot Strategy |
| --- | --- | --- | --- | --- |
| `virtual-x86_64` | `amd64` | `x86_64-linux-gnu` | Generic Debian kernel | QEMU direct boot, matching initramfs, `ext4` root |
| `tablet-tbx304l` | `arm64` | `aarch64-linux-gnu` | Custom MSM8917 kernel + board DTB | Verified device boot format only (unverified until Phases 10–11) |
| `virtual-aarch64` | `arm64` | `aarch64-linux-gnu` | Generic / virt kernel (optional) | Optional QEMU `virt` userspace checks only; no tablet compatibility claim |

Share source and package recipes. Build and verify binaries separately per target. Shared logic must not assume `x86_64`, Android, or a specific GPU.

### Technology choices (target design, verified phase by phase)
- **Foundation:** minimal Debian 13 (`trixie`), GNU tools, `glibc`, and signed APT repositories. Pin inputs in Phase 01. Keep the console free of desktop suites and optional apps.
- **Init and devices:** `systemd` as PID 1, `D-Bus` for system and session integration, `udev` for device events. Native Debian packages for project components.
- **Rust services:** unprivileged telemetry daemon first (Phase 04); session launcher, power, and network modules in Phases 05–06. Interactive processes run in the logged-in user session; privileged ops go through existing OS services.
- **Graphics and media:** Cage hosts the Wayland session; Slint renders the shell (initially software renderer); PipeWire handles media in the user session. Prove app focus, return to shell, seat access, and audio separately on each target. Report blockers before changing this stack.
- **IPC:** local Unix sockets, newline-delimited JSON, explicit message size/timeout limits, and protocol version. No local TCP API by default.
- **Guest storage:** `ext4` root filesystem. Separate runtime data and logs logically; do not invent a tablet partition plan.
- **Build:** Linux runner (CI or authorized remote Linux host). Windows controls builds and artifact delivery; portable Rust host unit tests may run on Windows.
- **Testing:** QEMU direct Linux boot first; optional hybrid ISO or independently bootable disk only after real bootloader integration. Do not call a filesystem image a standalone ISO.
- **Release:** immutable target-specific manifests, digests, and compatibility states.

### Logical architecture
```text
Windows-native orchestration
         |
   CI / Linux builder
         |
    shared Rust code + Debian package recipes
        /                         \
  x86_64 virtual                ARM64 tablet
  generic kernel                verified kernel/DTB
  QEMU emulation                verified boot path
        |                         |
  VM smoke + GUI             real-device evidence
```

### Repository tree (create only files needed in each phase)
```text
CyberDeckOS/
  AGENTS.md
  STATE.json
  README.md
  LICENSE
  .gitignore
  .gitattributes
  .github/workflows/
  config/
    targets/virtual-x86_64.toml
    targets/tablet-tbx304l.toml
    sources.lock.json
    profiles/
  crates/
    core/
    protocol/
    daemon/
    ctl/
    shell/
  distro/
    packages/
    rootfs/
    overlay/
    init/
  device/lenovo-tbx304l/
    board/
    dts/
    kernel/
    patches/
  scripts/
    windows/
    linux/
    ci/
    device/
  tests/
    fixtures/
    vm/
    hardware/
  docs/
    phase-reports/
  artifacts/           # ignored, verified downloaded outputs
  work/                # ignored, temporary build outputs
  diagnostics/         # ignored, local-only private data
  recovery/            # ignored, private boot/recovery backups
```

### State file contract (`STATE.json`)
Required top-level fields: `schema_version` (`1`), `project` (`"cyberdeck-os"`), `active_phase` (two-digit string), `phases` (object keyed by `"00"`..`"15"`), `targets` (`virtual-x86_64` and `tablet-tbx304l` each with `build`, `boot`, `gui` states), `blockers` (array), `last_verified_commit` (verified hash or `null`). Persist UTC timestamps with timezone. Keep device identifiers outside `STATE.json`.

### Artifact contract (first direct-kernel-boot bundle)
`artifacts/virtual-x86_64/<build-id>/` must contain `kernel`, `initramfs`, `rootfs.ext4`, `manifest.json`, `SHA256SUMS`, `boot-instructions.md`, `build.log`, `package-manifest.txt`, and `vm-serial.log` (only when a VM run actually happened). Validate sizes, SHA-256 digests, expected architecture, target, no path traversal, no absolute output paths, no duplicate names, and no unexpected boot payloads. Never place destructive commands in auto-executed manifest fields.
