# CYBERDECK OS — PHASE-BY-PHASE IMPLEMENTATION PLAYBOOK
Version 3.1 · 21 December 2026 · Minimal Debian 13
Target: Lenovo TB-X304L and a portable virtual x86_64 edition
Execution host: Windows 11 Home; WSL is optional and currently unavailable

## READ THIS FIRST — HOW TO USE THIS FILE
This is a sequence of independent implementation prompts, not a request to implement an entire operating system in one agent response. It is designed for a coding agent with terminal access, including a relatively small open-weight model.
1. Save this file as `D:\tab\CyberDeckOS\CYBERDECK_PLAYBOOK.md`. If already there, use it in place.
2. Open that directory in your coding agent.
3. Paste the BOOTSTRAP PROMPT below. Let the agent finish Phase 00.
4. Start a fresh coding-agent session for each subsequent phase if its context is small. Supply the phase section, the repo's AGENTS.md, STATE.json, and the previous phase report. Do not paste the entire playbook into every small-model session.
5. The phase must produce runnable code and evidence. Do not advance if its mandatory verification fails. If hardware or authorization is missing, mark the specific phase BLOCKED and work only on explicitly independent phases.
6. Never paste generated experimental flash commands into the tablet blindly.
7. Keep Git commits small, and review the diff and phase report before advancing.
No model can guarantee bug-free operating-system development. These instructions deliberately constrain scope, require reproducible tests, and prevent a model from treating an untested image as working firmware.

## BOOTSTRAP PROMPT — PASTE FIRST

```text
You are the implementation agent for CyberDeck OS. Work in D:\tab\CyberDeckOS on Windows 11 Home. Read CYBERDECK_PLAYBOOK.md, then implement Phase 00 only. This is a native Linux distribution, not an Android launcher, website, PRoot container, or UI mockup.

Build minimal Debian 13 (trixie) with GNU userspace, glibc, APT/dpkg, systemd, D-Bus and udev. Prove the console first. Add Rust services for telemetry, launcher, power and network, then a Rust + Slint shell on Wayland under Cage with PipeWire for media. Keep Gaming, Security, Dev and Home Lab optional. Use a generic Debian amd64 kernel in QEMU and a separate custom MSM8917 ARM64 kernel and verified board DTB for the tablet. All of this is a target design. Verify every milestone independently.
The current tablet is a Lenovo Tab 4 10 LTE TB-X304L with Qualcomm MSM8917 (Snapdragon 425), 2 GB RAM and an approximately 1280 x 800 display. Bootloader unlocking and TWRP boot were previously observed. LineageOS 17.1 was flashed but the device was reported to be bootlooping. Its current boot, recovery, data and USB status are NOT verified. Do not alter the tablet during virtual-edition development.

Prioritize virtual-x86_64 in QEMU. Port tablet-tbx304l independently using the same sources and separate arm64 packages. Never boot a VM image on the tablet.

WSL is currently unavailable. Do not install, repair, launch, or require WSL. Do not require Docker Desktop. Write and manage files using Windows tools; perform Linux-specific builds through an authorized GitHub Actions runner, existing remote Linux host, or another explicitly authorized Linux environment. WSL may be used later as an optional Linux build/test backend, not as a requirement. Keep large local files on D:.

Implement incrementally. Read the repository state before editing, use the existing code rather than replacing it, run the specified tests, and report actual results. Do not skip gates or invent output. Stop for authorization before destructive hardware operations, GitHub publication or paid infrastructure, installing host-wide system services, uploading private information, or overwriting unrelated files.

Create AGENTS.md from the permanent rules below. Then finish Phase 00 with the exact mandatory artifacts, tests, and handoff. Do not implement later phases until requested.
```

## PERMANENT AGENT RULES — INSERT INTO AGENTS.md

### A. Scope and execution
- Preserve the minimal Debian 13 architecture contract below in AGENTS.md. Copy the stack diagram, target mapping and technology choices into the permanent rules so small sessions retain them.
- Implement exactly one requested phase. Never perform unrelated refactors.
- Before editing: read AGENTS.md, STATE.json, the requested phase, the previous handoff, and the relevant source files. Identify relevant existing work. Check git status; preserve user edits.
- Break the phase into 3–8 small tasks. Execute one task, validate it, then continue.
- Prefer simple code and official libraries. Do not implement cryptography, parsers for standard protocols, or operating-system services from scratch when maintained libraries exist.
- Never make fake applications, pretend successful builds, substitute mock telemetry for real values, or leave placeholder functions advertised as complete.
- Clearly distinguish examples, fixtures, simulations, compiled code, VM tests, and physical hardware tests.
- If a command returns nonzero, capture its output and resolve the first actionable error; do not continue as though it succeeded. After three materially different failed attempts at the same problem, document the blocker instead of cycling endlessly.
- Examples in this playbook are contracts to implement or starting commands to verify; they are not evidence that a command has already run.
- Never delete worktree files or reset Git history without authorization. Do not automatically publish a repository, create a paid account, or upload secrets.
- All commands executed on Windows must be appropriate to the detected PowerShell version; bash scripts are run only in Linux.
- Store Linux sources and build output inside a native Linux filesystem on the builder whenever possible, not an NTFS mount. Copy verified artifacts back to D: for delivery.

### B. Device safety (non-negotiable)
- No tablet flash, erase, format, unlock, relock, EDL writes, partition resizing, or bootloader modification during Phases 00–09.
- The only early tablet activity allowed is explicit, read-only identity and diagnostic collection in Phase 10.
- Never write to primary bootloader, modem, EFS, key storage, persistent calibration, GPT, RPM, TrustZone, or radio partitions.
- Never run blanket erase, fastboot -w, dd to an uncertain block device, or a recovery script with guessed partition names.
- A VM kernel, x86_64 ISO, generic ARM64 EFI image, or other Lenovo model's image is not a tablet flash image.
- Experimental boot requires verified image layout, model, unlock status, available recovery, actual boot partition capacity and a report of proposed actions. Persistent writes require separate explicit user approval. Prefer validated temporary boot.
- Existing LineageOS was reported in a bootloop; do not treat it as a working fallback until restored and verified.

### C. Engineering evidence
Maintain these machine-readable states for each phase: NOT_STARTED, IN_PROGRESS, PASS, FAIL, BLOCKED, NOT_APPLICABLE. PASS means every mandatory gate really executed and passed. A compile pass is not a runtime pass. A successful generic QEMU boot is not a TB-X304L boot. A headless test is not a graphical inspection.

For each test, record: test name, command, execution environment, exit code, timestamp, actual output/log path, and result. For skipped tests, give the reason. Never fabricate output, benchmark results, versions, commit hashes, battery metrics or compatibility.

Every phase ends with:
1. Update STATE.json and docs/phase-reports/phase-NN.md.
2. Record Git diff and the actual tests run. Use a local commit when Git is configured and the user permits commits; never push by default.
3. State the exact next command or phase, and current blockers.
4. Return a brief report to the user containing implemented files, executed tests, failures and changes requiring review.
5. Stop. Do not silently begin another phase.

### D. Security rules
- Never put passwords, SSH keys, device IDs, IMEI, MAC addresses, actual home-network addresses or access tokens in Git, logs, CI artifacts, screenshots, or example configs.
- No default shared password, default externally reachable admin dashboard or unauthenticated SSH daemon.
- No shell command injection: use fixed argument arrays, typed APIs, strict validation, and subprocess timeouts.
- Do not create an arbitrary remote shell API or raw privileged command execution endpoint.
- Network diagnostics and testing tools operate on user-defined authorized lab scope; no automatic scanning or external attacks.
- No downloading and executing opaque scripts without inspecting their origin and intended effects. Pin upstream versions/hashes and verify official signed packages or trusted digests.
- Set restrictive file permissions for secrets and sockets. Do not run the UI as root.
- Host security features must not be disabled to make a build pass.

### E. Quality gates
Use cargo fmt, cargo clippy and cargo test where Rust exists; ShellCheck for applicable bash; syntax checks for PowerShell and YAML; structured JSON validation; clean build and smoke tests for OS artifacts. Do not suppress errors or warnings indiscriminately. Every bug fix gets a regression test or documented reason a test cannot be written.

### F. Small-model operation
If context is limited, read only the current phase, permanent rules, state, relevant source, and previous handoff. Work on at most one subsystem at a time. Write concrete decisions and remaining work into the handoff before the session ends. Never infer that missing context means permission to redesign the architecture.
## ARCHITECTURE CONTRACT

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

Keep the existing target IDs in state and manifests. Map virtual-x86_64 to Debian amd64 (x86_64-linux-gnu ABI) and tablet-tbx304l to Debian arm64 (aarch64-linux-gnu ABI). Share source and package recipes. Build and verify binaries separately.

### Project targets
```text
Target ID          Architecture   Purpose and boot strategy
virtual-x86_64     amd64          QEMU direct boot, generic Debian kernel, matching initramfs, ext4 root
tablet-tbx304l     arm64          Custom MSM8917 kernel and board DTB, verified device boot format only
virtual-aarch64    arm64          Optional QEMU virt userspace checks only, no tablet compatibility claim
```
A generic distribution kernel in the virtual target is intentional; it avoids writing a custom Linux kernel before proving the OS. Build the tablet-specific kernel independently. Shared logic must not assume x86_64, Android, or a specific GPU.

### Technology choices (defaults, not unverifiable guarantees)
- Foundation: minimal Debian 13 (trixie), GNU tools, glibc and signed APT repositories. Pin inputs in Phase 01. Keep the console free of desktop suites and optional apps.
- Init and devices: systemd as PID 1, D-Bus for system and session integration, udev for device events. Use native Debian packages for project components.
- Rust services: start with an unprivileged telemetry daemon in 04. Add session launcher, power and network modules in 05–06. Keep interactive processes in the logged-in user session. Use existing OS services for privileged operations.
- Graphics and media: Cage hosts the Wayland session. Slint renders the shell, initially in software. PipeWire handles media in the user session. Prove app focus, return to shell, seat access and audio separately on each target. Report blockers before changing this stack.
- IPC: local Unix sockets, newline-delimited JSON, explicit message size/timeout limits and protocol version. No local TCP API by default.
- Guest storage: ext4 root filesystem. Separate runtime data and logs logically; do not invent a tablet partition plan.
- Build: Linux runner. Windows controls builds and artifact delivery; Rust host-only unit tests may run on Windows when portable.
- Testing: QEMU direct Linux boot first; later optional hybrid ISO or independently bootable disk with an actual bootloader. Do not call a filesystem image a standalone ISO.
- Release: immutable target-specific manifests, digests and compatibility states.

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

### State file contract
STATE.json must conform to a checked JSON schema or equivalent explicit validator. Start with:
```json
{
  "schema_version": 1,
  "project": "cyberdeck-os",
  "active_phase": "00",
  "phases": {},
  "targets": {
    "virtual-x86_64": {"build":"NOT_STARTED","boot":"NOT_STARTED","gui":"NOT_STARTED"},
    "tablet-tbx304l": {"build":"NOT_STARTED","boot":"NOT_STARTED","gui":"NOT_STARTED"}
  },
  "blockers": [],
  "last_verified_commit": null
}
```
Populate phase entries with status, changed paths, test records and report path. Do not manufacture a commit hash. Persist UTC timestamps with timezone. Keep device identifiers outside STATE.json.

### Artifact contract
For the first direct-kernel-boot bundle, required files:
```text
artifacts/virtual-x86_64/<build-id>/
  kernel
  initramfs
  rootfs.ext4
  manifest.json
  SHA256SUMS
  boot-instructions.md
  build.log
  package-manifest.txt
  vm-serial.log     # only when a VM run actually happened
```
Manifest example (the values below are placeholders for schema design; generate real values in code):
```json
{
  "schema_version":1,
  "target":"virtual-x86_64",
  "architecture":"x86_64",
  "boot_method":"qemu-direct-linux",
  "build_id":"<computed>",
  "source_commit":"<actual>",
  "distribution":"debian",
  "debian_release":"13",
  "suite":"trixie",
  "debian_arch":"amd64",
  "source_lock_sha256":"<computed>",
  "kernel_version":"<actual>",
  "files":[{"name":"kernel","size_bytes":0,"sha256":"<computed>"}],
  "verification":{"build":"NOT_STARTED","vm_boot":"NOT_STARTED","hardware_boot":"NOT_APPLICABLE"}
}
```
The file list must enumerate all deliverable binary payloads. Verify sizes, hashes, expected architecture and target. Reject missing, extra unexpected boot payloads, path traversal, absolute output paths, malformed manifests, and duplicate names. For the tablet, add specific boot format/partition metadata only from evidence. Do not put destructive commands in a manifest's automatically executed fields.

## PHASE 00 — REPOSITORY, HOST DOCTOR, GUARDRAILS
Independence: start here; no WSL, internet or tablet needed for basic scaffold.

### Agent prompt
Initialize the project without installing OS features or touching the tablet. Inspect D:\tab\CyberDeckOS and preserve all existing files. Create only the necessary scaffold, AGENTS.md, state, target configuration, README, ignore rules and host doctor. Establish how subsequent phases run.

### Implementation tasks
1. Use Get-Location, Get-ChildItem -Force and git status if Git exists. Confirm workspace path and whether it is an existing repository. Do not create a duplicate nested repository or overwrite AGENTS.md if it exists; merge permanent rules carefully.
2. Gather host facts: Windows version, PowerShell version, free bytes on D:, available Git/SSH/QEMU/ADB/Fastboot/Rust CLI, and WSL version only if safe to query without installing or starting a distro. Do not require WSL to pass.
3. Detect tools through Get-Command or verified full paths, not assumed PATH. ADB directory: D:\tab\platform-tools-latest-windows\platform-tools. Do not interact with the tablet in this phase.
4. Implement scripts/windows/Doctor.ps1 returning JSON and readable output with available/missing/optional states. JSON must parse and exit 0 when optional tools are absent. Required missing tools for a requested operation must produce nonzero.
5. Create cyberdeck.ps1 with only implemented subcommands: doctor, status, help. Other subcommands must clearly return not-implemented/nonzero, never fake success.
6. Use strict native exit-code handling; error output to stderr, structured output to a file or stdout. Implement safe path handling for spaces. Wire doctor and status.
7. Set ignore rules for artifacts, work, diagnostics, recovery, .env, private keys, logs, target and large image files. Use LF for bash, preserve PowerShell-compatible line endings.
8. Set both target configs to Debian 13 minimal. Validate target ID, Debian architecture, generic versus custom kernel and the planned stack. Leave unverified package versions and tablet parameters unset. Test rejection of swapped architectures.
Mandatory files
AGENTS.md, README.md, STATE.json, config/targets/*.toml, cyberdeck.ps1, scripts/windows/Doctor.ps1, .gitignore, .gitattributes, docs/phase-reports/phase-00.md.
Validation commands (Windows)

```powershell
powershell -NoProfile -File .\cyberdeck.ps1 doctor
powershell -NoProfile -File .\cyberdeck.ps1 status
Get-Content .\STATE.json -Raw | ConvertFrom-Json
git diff --check
```

Test an intentionally invalid subcommand: exit nonzero with clear help. Test paths containing spaces without writing outside the repo. No remote build or device operations. Phase 00 PASS only when the doctor and state validator actually run successfully.

## PHASE 01 — SOURCE LOCK, BUILD BACKEND AND CI
Depends on 00. No tablet access.

### Agent prompt
Create deterministic build orchestration without WSL. Prefer GitHub Actions using a Linux runner, but also implement a remote SSH backend if the user supplies a configured host. If neither is available, create and validate workflows locally; mark remote execution BLOCKED, not PASS.

### Implementation tasks
1. Verify Debian 13 trixie from official Debian sources. Lock the amd64 base, updates and security repositories using dated snapshots or an equivalent reproducible archive. Record signed metadata, trusted Debian keyring provenance, exact package versions, hashes, architecture and source URLs in config/sources.lock.json. Verify signatures and freshness. Fail closed on missing evidence. Refresh pins explicitly with regression tests. Resolve arm64 separately before building its userspace.
2. Select supported Rust stable version based on actual dependency requirements. Add rust-toolchain.toml and use Cargo.lock for application builds. Pin toolchain and exact reviewed GitHub Actions refs, preferably commit SHAs.
3. Create scripts/linux/doctor.sh and scripts/linux/common.sh with strict Bash handling, safe workspace paths, isolated mounts and cleanup traps. Check bash, curl, tar, sha256sum, e2fsprogs, file, QEMU, Python, debootstrap or mmdebstrap, Debian archive keyring, APT/dpkg and the privileges needed by the selected method.
4. Implement backend selection in Windows script: build -Backend GitHub|Remote -Target virtual-x86_64 -Stage <supported>. GitHub dispatch/download needs an already authenticated gh installation and explicit publication/dispatch authorization. Remote needs a defined SSH config alias; use BatchMode, timeouts and verified host keys; copy only intended repository sources, excluding artifacts, .git metadata when not needed, diagnostics and recovery.
5. Linux build commands must be identical whether invoked by CI, local Linux, or remote. Avoid CI-only behavior except test and artifact publishing. Enforce bounded job count and timeouts.
6. Create validate.yml and build-virtual.yml using explicit triggers and workflow_dispatch. Use minimal permissions, sanitized arguments, job timeout, immutable versions, and no automatic tablet flashing. Use an authorized runner's temporary directory and appropriate sudo/container privileges only within that build workspace. Do not change production services.
7. Implement artifact retrieval with build/run ID selection and verification before copying into artifacts/<target>/<id>. Never select an arbitrary newest file without checking target and manifest.

### Required gates
- Local syntax tests, shellcheck where available, PowerShell parser and config validation.
- A real runner job must report tool versions and print CYBERDECK_BUILDER_READY in its log before remote execution is considered verified.
- Verify source lock entries have actual pinned versions, not latest tags or placeholder hashes.
- A fabricated green workflow badge is not a test.

## PHASE 02 — REAL VIRTUAL LINUX ROOT FILESYSTEM
Depends on 01 with a verified Linux builder. No GUI yet.

### Agent prompt
Build minimal Debian 13 amd64 from the Phase 01 lock. Produce a console-only QEMU direct-boot bundle with the generic Debian kernel, matching initramfs and ext4 root.

### Implementation sequence
1. Create an isolated staging directory on the Linux builder. Bootstrap trixie amd64 with a verified minbase configuration of debootstrap or mmdebstrap using the locked signed sources. Never target the builder root. Prevent guest service starts during staging and remove build-only overrides before packaging.
2. Use APT with explicit dependencies and no unnecessary recommendations. Verify candidates including systemd-sysv, udev, dbus, linux-image-amd64 and initramfs-tools against the lock. Confirm GNU utilities, libc6, apt and dpkg. Record the resolved kernel package, installed versions and architecture. Do not assume the metapackage name is a kernel filename.
3. Generate the initramfs for the exact installed kernel release. Check the modules tree and inspect the archive and kernel configuration for virtio PCI, virtio block and ext4 support, accounting for built-ins. Verify root lookup configuration offline. Actual root mounting is a Phase 03 gate.
4. Configure hostname, preserve Debian release identity, add separate CyberDeck build metadata, configure fstab, systemd multi-user boot, writable runtime mounts and serial console. Check /sbin/init resolves to systemd inside the guest. Ensure fresh instances generate their own machine identity.
5. Create a non-root account named cyber. Credentials must be set by the user or generated per local run, never hardcoded. For CI, permit a dedicated noninteractive one-shot test service; do not add production autologin, default root login over network or fixed passwords.
6. Create a root image as a regular file using e2fsprogs (mke2fs -t ext4 with a verified staging-tree population method such as -d). Allocate enough size for measured contents and reasonable free space. If a privileged mount is required, mount ONLY a verified file inside the build directory, trap cleanup, and verify target/device identity. Never use a physical disk. The first image may be a raw ext4 filesystem, not a partitioned BIOS boot disk.
7. Copy matching kernel and initramfs from the staged root tree, compute manifest/checksums, package logs. Verify ext4 health offline and image metadata. No hardcoding a fake checksum.
Build interface to implement

```bash
bash scripts/linux/build-virtual.sh --profile console --out <explicit-output-directory>
bash scripts/linux/verify-artifacts.sh <artifact-directory>
```

Required output
Actual kernel, matching initramfs, rootfs.ext4, manifest.json, SHA256SUMS, package manifest, logs. A direct-boot bundle may be called a kernel/rootfs bundle, not a standalone bootable ISO. Reserve ISO creation for an actual independent bootloader integration later.
Verification gate
Use file to identify kernel/image type, e2fsck in non-modifying mode on the unmounted image, compare checksums, validate architecture, verify init and module consistency, and inspect archive/image contents. This phase is a build gate only; set virtual boot to NOT_STARTED until Phase 03 executes.

## PHASE 03 — QEMU BOOT, AUTOMATED SERIAL SMOKE TEST
Depends on 02. Can execute on GitHub Actions, authorized remote builder, Linux, later WSL, or QEMU for Windows with the appropriate wrapper.

### Agent prompt
Boot the exact Phase 02 artifacts in QEMU. Prove Linux starts and mounts the correct root filesystem. Implement automatic serial verification and interactive Windows launch commands. Do not claim this simulates Qualcomm hardware.

### Implementation sequence
1. Validate the manifest and digest before launch. Make a disposable copy or QCOW2 overlay of the disk, so test boots do not mutate release payloads.
2. Use QEMU system emulation, not qemu-user. Use x86_64 with TCG when KVM/WHPX is unavailable. Do not enable Hyper-V/WSL to obtain acceleration. Configure 2 GB RAM, two vCPUs, virtio disk, serial output, no default external networking for the automated smoke run. Avoid requiring nested virtualization.
3. Build a QEMU command from fixed arguments. Reference example, adjust to the verified kernel/initramfs/root lookup:

```text
    qemu-system-x86_64 -machine q35 -accel tcg -m 2048 -smp 2
   -kernel kernel -initrd initramfs
   -drive file=test-rootfs.ext4,format=raw,if=virtio
   -append "root=/dev/vda rw rootwait console=ttyS0"
   -display none -serial stdio -monitor none -nic none -no-reboot
```

Verify root lookup against the generated Debian initramfs, actual disk layout and boot logs. The sample assumes a whole ext4 virtio disk. Use a label only after validating support.
4. Use a test-only systemd oneshot unit gated by an explicit smoke kernel argument. Order it after local filesystems and the required D-Bus and udev services. Check PID 1, bus access, udev, /proc, /sys, Debian 13 identity, dpkg architecture, kernel release, expected root mount and writable scratch space. Emit CYBERDECK_BOOT_OK:<build-id> to serial from the guest only after success. Read the ID from staged metadata and compare with the manifest on the host.
5. Implement a Python serial harness using subprocess argument lists, bounded log capture, timeout (e.g. 180s with configurable override), clear kernel panic/emergency shell/root mounting failure detection, and child-process cleanup. Stop QEMU after the verified marker; a timeout is FAIL. A successful marker without valid artifact hash is FAIL.
6. For interactive Windows use, implement scripts/windows/Start-Virtual.ps1 with QEMU path detection, target validation, separate console/GUI modes, mutable test overlay and useful errors. No WSL. Later Linux/WSL invocation uses same artifact format.
7. Upload guest serial logs and build report for completed CI tests. Keep automated and manual test status separate.

### Acceptance criteria
- Exact built kernel boots real Linux in QEMU.
- Actual expected root filesystem mounts.
- systemd runs as PID 1 and guest checks for D-Bus, udev and Debian amd64 pass.
- Host harness distinguishes successful marker, panic, timeout and early QEMU exit.
- Two consecutive fresh test boots pass with independent mutable copies.
- No unauthenticated network-exposed service running.
- Evidence log contains guest-produced marker and checksums.
Run one negative test with an intentionally invalid or missing test artifact; ensure the verifier rejects it before QEMU starts.

## PHASE 04 — RUST CORE AND REAL TELEMETRY
Depends on 03. Independent of all tablet phases.

### Agent prompt
Implement a shared, small Rust workspace with real Linux telemetry, a CLI, a local protocol and a daemon. Keep it usable on a constrained 2 GB target. Do not implement UI yet.
Structure

```text
crates/core       # parsing, models, OS abstractions
crates/protocol   # serializable request/response contracts
crates/daemon     # local Unix socket server
crates/ctl        # human and JSON CLI
tests/fixtures    # deterministic Linux file samples
```

Use workspace-level dependency versions, Cargo.lock and a supported Rust toolchain. Allow portable parser/unit tests to run on Windows; confine actual Linux filesystem/socket functionality to Linux-specific modules and compile guards rather than pretending Windows is Linux.
Data contract

```rust
struct SystemSnapshot {
    schema_version: u16,
    sampled_at_unix_ms: u64,
    cpu_percent: Option<f32>,
    memory_total_bytes: Option<u64>,
    memory_available_bytes: Option<u64>,
    uptime_seconds: Option<u64>,
    battery_percent: Option<u8>,
    temperature_celsius: Option<f32>,
    network: Vec<NetworkInterface>,
    warnings: Vec<String>,
}
```

Use a typed Result for systemic failures. Distinguish absent hardware (battery=null on VM), unreadable file, malformed data, and stale samples. Keep units in names. Do not use random or default fake telemetry.

### Implementation details
- CPU: parse aggregate /proc/stat cpu row; calculate usage from two samples separated by a bounded interval. Avoid guest/guest_nice double counting. Handle first sample, zero delta, decreasing counters, overflow and malformed input.
- Memory: parse MemTotal and MemAvailable from /proc/meminfo, convert kB to bytes with checked multiplication; handle absent MemAvailable explicitly. No unsupported RAM formula silently substituted.
- Uptime: parse /proc/uptime with checked nonnegative range.
- Battery: enumerate actual /sys/class/power_supply entries; use type=Battery and capacity when available. No battery in QEMU is valid.
- Thermal: enumerate thermal zones, identify type, normalize verified milli-Celsius values; don't choose unrelated sensor blindly.
- Network: use /sys/class/net counters and monotonic time deltas; detect interface changes and counter reset. Do not persist real MAC addresses.
- Injectable filesystem root and clock for parser tests; production uses real /proc and /sys.
- One daemon sample interval, shared cache with timestamp, no per-widget polling.
- Unix socket /run/cyberdeck/control.sock under a restricted runtime directory. Prefer normal-user owned service or restricted group; avoid root for metrics.
- Protocol v1: request_id, version, action, arguments where applicable; response with request_id, ok, data or typed error.
- Actions initially: ping, get_snapshot, get_version, list_applications. No arbitrary command execution.
- Require bounded message length (e.g. 64 KiB), read/write timeouts, limited client concurrency, permission checks, malformed JSON handling and graceful shutdown.
- Install a systemd unit for the non-root daemon with a restricted RuntimeDirectory and socket permissions. Test startup, restart and access denial. Keep GUI launches and session bus access out of the system daemon.
CLI contract

```text
cyberdeckctl ping
cyberdeckctl status --json
cyberdeckctl version
cyberdeckctl apps list
```

CLI returns a nonzero exit code when the daemon is unavailable; never reports healthy if socket connection failed.
Tests

```bash
cargo fmt --all -- --check
cargo clippy --workspace --all-targets -- -D warnings
cargo test --workspace --locked
```

Unit fixtures cover CPU deltas, first sample, reset, malformed data, memory units, overflow, missing battery, invalid JSON and version mismatch. Linux integration tests cover real socket roundtrip, oversized requests, unauthorized access, timeout, daemon restart and concurrency. Build for Debian 13 amd64 glibc, inspect ELF dependencies, package as .deb and run in the actual guest.

Gate: VM reports real telemetry, null for unavailable components, and CLI works after service restart. Compare reported RAM/uptime against actual guest files.

## PHASE 05 — VIRTUAL DESKTOP AND REAL NATIVE GUI
Depends on 04.

### Agent prompt
Build the native Rust + Slint shell in the Debian VM. Run it as a Wayland client under Cage. Start PipeWire in the same non-root session. Keep the Phase 03 console profile available for diagnostics.

### Implementation sequence
1. Verify the pinned Slint release, license, minimum Rust version, Wayland backend and software renderer features. Test a small native window inside the guest. Inspect dependencies and prove the Wayland connection. Record incompatibilities as blockers.
2. Resolve and lock the minimal Debian packages for Cage, Wayland, seat and input access, fonts, graphics, a Wayland terminal, session D-Bus, PipeWire and a compatible session manager such as WirePlumber. Check package availability and dependencies before installation.
3. Use a local login for cyber with a valid seat, runtime directory, session bus and user services. Start Cage with the shell as its primary client. Verify graphics and input access without root. Keep isolated CI session setup out of production.
4. Add crates/shell and reusable .slint components. Design for 1280×800 landscape with scalable layout, keyboard/controller focus, touch targets of at least 44 px where practical and readable contrast. Select only verified backend and renderer options.
5. Main shell layout: slim top status bar, application grid with Gaming, Security, Terminal, Development, Home Lab, Files, Network, Settings; lower activity/status area. Use a restrained industrial dark palette: #090D0F, #11191D, #38E5A2, #D5A657, #E5E8EB. No excessive neon, fake hack animations or gratuitous cards. Original design; no copying SteamOS assets/interface.
6. Connect UI to the local typed daemon API. Use a worker for blocking IPC, update UI through the framework's safe event-loop callback. Display loading, offline, unknown metrics and retry states. Never block the renderer on I/O or render dummy statistics as real.
7. Implement a Rust session launcher. Prototype terminal launch early. Verify the terminal inherits the correct Wayland session, receives focus, accepts input and returns focus to the shell on exit. If Cage cannot support this workflow, document the failing case and block the GUI gate before expanding the launcher.
8. Add display-safe fallback: if UI exits, return to local terminal/session; log failures and cap restart attempts. No endless crash loop.
9. Provide a GUI test profile with QEMU virtual display (select a verified device/renderer). Add a Windows QEMU GUI mode if supported, and use Linux/WSL GUI mode later. Do not require WSLg for CI headless testing.

### Acceptance criteria
- A compiled native app actually opens in the VM, not merely on the build host.
- Main shell displays real CPU/RAM and correct unknown battery/temperature states.
- Terminal opens, accepts input and returns control to the shell on close. All enabled navigation works.
- Verify PipeWire and the session manager with a real stream through a test sink. Record audible output separately. A missing device cannot count as playback evidence.
- Keyboard focus visible, no clipped text at 1280x800, no giant layout overflow at 1024x768 (if supported), no animation that saturates CPU.
- Disconnect/restart daemon and confirm shell recovers without crash.
- Require graphical inspection or a reproducible guest screenshot plus interaction test. Without access, set gui=BLOCKED and record the missing evidence.
- Measure resident memory using real guest tools. Target low footprint, not a fabricated 80 MB benchmark.

## PHASE 06 — APPLICATION MANAGER, SETTINGS, TERMINAL AND FILES
Depends on 05.

### Agent prompt
Make CyberDeck a usable daily lightweight Linux environment by integrating actual installed applications, settings and native CLI. Prefer maintained native apps over writing a file manager, terminal emulator, network stack or package manager.

### Implementation
- Define versioned application descriptors in a root-owned system directory and optional validated user directory. Fields: stable id, human name, installed command path, fixed arguments, categories, architecture/availability, optional icon; never accept shell strings from untrusted config.
- Discover actual installed executables/desktop entries, validate paths and use std::process::Command with fixed argument lists. Handle missing app, exit/crash, duplicate id and incompatible architecture. Launch as non-root.
- File access: use native lightweight file manager or integrate a simple user-owned folder browser. Prevent path traversal when interacting with managed game/capture/project directories. Do not restrict ordinary local user navigation unnecessarily.
- Terminal: launch existing lightweight terminal, start user shell in requested authorized directory. No fake terminal or custom arbitrary command execution daemon.
- Settings: maintain versioned TOML config, validate ranges/types, use atomic write (temporary file and rename), preserve prior valid config on error. UI changes refresh through daemon/app configuration.
- Rust power module: use systemd-logind over D-Bus for capability checks and authorized power requests. Require explicit user action. Test denied and unsupported requests and approved shutdown on a disposable VM.
- Rust network module: expose real interface state and counters. Use a verified D-Bus provider for managed connections only when installed and authorized. Test missing provider, offline state and interface changes. Show unavailable Wi-Fi honestly.
- User-specific data belongs under actual user's home or explicitly configured /data directories. Do not use hardcoded /home/cyber assumptions for arbitrary user sessions.
Test cases
Missing command, invalid descriptor JSON/TOML, shell metacharacters in a benign argument passed literally, corrupted config, permission failure, interrupted config write, app exits immediately, daemon offline. Manual VM check: terminal, file manager, preferences save/reload and disabled modules. Gate: no menu item claims functionality it cannot perform.

## PHASE 07 — GAMING MODULE
Depends on 06. Build optional package/profile to protect base footprint.

### Agent prompt
Create an original console-friendly gaming interface with real local emulator integration and remote PC game streaming. Modern PC games run on the user's gaming PC, not promised locally on Snapdragon 425. Do not copy Steam Deck UI or distribute ROMs/BIOS files.

### Implementation
1. Resolve compatible RetroArch and available cores in the selected pinned distribution/architecture. Verify each installed core and emulator executable. Make large emulator packages optional. Use legal user-provided files.
2. Store a library index with stable IDs, title, normalized path within explicitly configured library, emulator/core association, last played and favorites. Handle deleted/moved game files, unsupported extensions, invalid metadata and duplicate imports. File discovery must never execute game files directly.
3. Build fixed command argument lists from trusted emulator mappings; never accept arbitrary parameters interpreted as shell commands. Launch selected emulator as user; record exit code and session duration. Store saves in a documented user data directory.
4. Support keyboard-first navigation and configurable controller mapping. Use real detected inputs. Test physical controller separately; VM virtual input is not tablet USB evidence.
5. Investigate Moonlight package/source build and compatible runtime dependencies for each architecture. Make it optional; if unavailable, list the actual blocker, not a fake button. Document Sunshine on user's own host. No default pairing or credentials.
6. Streaming profiles: configurable 480p/720p/1080p and bitrate/frame-rate settings, only enable modes validated by the client. On actual tablet start low; measure decode quality/latency before raising defaults.
7. Provide gamepad-friendly library with cover art supplied by user or properly licensed sources, clear missing-media fallbacks, recent/favorite filters. No giant animation cost.
Tests and gates
- Unit tests for library parsing, path boundary, metadata, file deletion and launch argument safety.
- Launch a legal test ROM/demo or available game in VM; if no legal sample is available, mark actual gameplay UNTESTED even if emulator starts.
- Controller navigation tested with available input; record type.
- Streaming client startup and pairing on authorized host only when credentials/host available.
- No false claims about FPS, video hardware acceleration, Steam compatibility, Switch/PS2 emulation or tablet performance.

## PHASE 08 — SECURITY, DEVELOPER AND HOME LAB MODULES
Depends on 06. Split 08A/08B/08C if model context is small; each has its own report.

### 08A — Authorized security toolkit
Build optional Debian package groups. Resolve actual APT package names and architecture availability for Nmap, tcpdump, tshark or Wireshark, OpenSSH, OpenSSL, curl, DNS tools, iproute2, Python, Git and other legitimate utilities. Avoid unmaintained binaries.

Implement a network diagnostics panel: actual interfaces, IP addresses shown to the local user, route and DNS status, VPN status when available, manually configured lab targets, selected capture files, and tool availability. Use typed launch actions with user-provided scope and explicit confirmation for active tests. Do not automatically discover or attack networks.

For packet analysis, operate on a small legally generated local capture fixture or offline file. Use privilege separation for live capture, dedicated capture directory, bounded log and capture size, clear stop controls, and no default broad root privileges. Never expose capture contents or credential material in CI logs. Record external Wi-Fi monitor-mode/injection as untested unless actual authorized hardware validation exists; virtual Wi-Fi does not prove it.

Gate: local tool invocation, benign loopback/offline tests, invalid target input, missing binary, cancellation and file permissions. Do not perform unsolicited external traffic.

### 08B — Developer workstation
Provide optional tool groups Rust/Cargo, Go, C/C++, Python, Git, Neovim, Make and compatible dependency tools. Use package manager for trusted installed packages. Add project listing filtered to user-configured directories and safe native editor/terminal launch. Provide project templates only when genuinely usable. Offload large compilation to user-configured remote SSH builder.

Gate: build and run a tiny C or Rust example plus a Python example with installed tools. Report unavailable packages. Test paths with spaces, project import, exit codes and log size. Verify each Linux binary against the target Debian glibc ABI.

### 08C — Home lab client
Define explicit SSH host records: display name, configured hostname, port, username, key reference, expected host-key policy. Use OpenSSH's known_hosts and key-agent support. Never disable host key checking or store raw passwords. Do not auto-discover production servers or run privileged changes.

Show server status from safe read-only remote commands or a documented metrics endpoint only after an authorized host is configured. Use bounded timeouts, structured parsing, unknown/stale status for unavailable metrics. Optional Docker status uses authorized read-only commands; Docker socket access is privileged and must not be granted automatically. Native SSH terminal is launched as a separate user action; no web-based arbitrary command API.

Gate: unit test parsing, unavailable host, timeout, unknown host key and wrong credentials; use a controlled local/authorized server for actual connection. Without a host, mark remote integration UNTESTED and keep user configuration ready.

## PHASE 09 — VIRTUAL EDITION RELEASE, PERFORMANCE AND REGRESSION
Depends on 05–08 features intended for the release; optional packages can be explicitly omitted.

### Agent prompt
Prepare CyberDeck virtual v0.1 as a reproducible OS distribution. Freeze the verified VM feature set. Build artifacts fresh from pinned inputs, document both Windows-native QEMU and later Linux/WSL testing. Do not imply tablet compatibility.
Work items
- Create console, desktop, gaming, security, developer, home-lab and full profiles. Record each Debian package list and installed size. Keep optional groups out of the minimal base.
- Build clean, verify checksums, scan dependencies for known issues using available tools (document scanner database date and limits), run all unit/integration/VM tests and retain logs.
- Measure guest RAM, CPU, boot time, app startup time, filesystem size; report environment (QEMU accelerator, RAM, CPU cores, host, build ID), several runs and median/range. Report unavailable metrics as null. First RAM targets: console under 200 MB; graphical idle under 350 MB; shell RSS under 80 MB where achievable. These are optimization goals, not automatic pass values. If exceeded, report measurements and bottlenecks.
- Use bounded telemetry polling (e.g. 1–2 seconds active, slower when hidden), on-demand service start, bounded cache/log sizes, and optional ZRAM only if kernel supports it. No dangerous overclock, voltage or thermal changes.
- Document the external kernel, initramfs and rootfs paths. Offer a separate bootable disk or ISO only after integrating a real bootloader and passing an independent firmware boot test.
- Test two fresh QEMU boots, bad digest, wrong target, missing file and interrupted build. Verify original hashes afterward. Repeat the systemd, D-Bus, udev, Rust service, Cage focus, Slint interaction and PipeWire stream checks against the release profile. Keep test-only units disabled during normal boots.
- Provide versioned RELEASE_NOTES.md, BUILD.md, RUN_VM.md, SECURITY.md and compatibility.json, stating exactly what is tested.
- Release only after explicit authorization to publish. Otherwise deliver local or CI artifacts privately.
Windows launch example for a verified direct boot bundle, adapt to actual QEMU binary path and generated boot arguments:

```powershell
$qemu = (Get-Command qemu-system-x86_64.exe -ErrorAction Stop).Source
# Use a verified test copy of the image; do not point a VM at a physical drive.
& $qemu -machine q35 -accel tcg -m 2048 -smp 2 -kernel .\kernel -initrd .\initramfs -drive "file=test-rootfs.ext4,format=raw,if=virtio" -append "root=/dev/vda rw rootwait console=tty0 console=ttyS0" -vga std -serial stdio -monitor none -nic none
```

A missing command or unsupported option is an explicit dependency error; do not auto-install drivers or Windows features. For normal interactive networking enable only a documented, user-approved QEMU network mode. WSL is optional later.

Gate: version v0.1 corresponds to VM-tested functionality; no hardware-tested claims.

## PHASE 10 — READ-ONLY TB-X304L HARDWARE DISCOVERY
Independent of Phase 05–09, but do not allow tablet issues to stop virtual development. Requires physical device and user cooperation.

### Agent prompt
Collect read-only evidence about the actual Lenovo TB-X304L and its current state. The device was reported in a LineageOS bootloop. Do not fix, format, flash, reboot-loop, or alter the tablet without explicit approval. Record which Android/recovery/fastboot interfaces can be accessed and prepare a separate recovery assessment. All raw diagnostics remain local.
Windows tools

```powershell
$tools = "D:\tab\platform-tools-latest-windows\platform-tools"
$adb = Join-Path $tools "adb.exe"
$fb = Join-Path $tools "fastboot.exe"
& $adb devices -l
& $fb devices
```

For actual queries, select exactly one intended device. If none or multiple devices are detected, stop the device operation. Use serial-specific routing within scripts; redact serials from shareable logs. Do not issue a reboot until the user approves switching mode.

Where accessible, read (no root escalation):
- ro.product.model, ro.product.device, ro.build.display.id, ro.product.cpu.abilist, ro.board.platform.
- uname -a, /proc/cpuinfo, /proc/meminfo, /proc/partitions, /proc/cmdline.
- Device tree model/compatible if exposed.
- Verified partition symlinks and sizes, mount table; treat inaccessible paths as unknown.
- Display, USB controller, touch input, Wi-Fi/BT, PMIC info and logs only when permitted.
- Fastboot product, partition limits where supported, device unlock status using verified read-only queries. Not all commands are implemented; timeout rather than waiting indefinitely.
- Record exact recovery and ROM image filenames from user's local files; verify hashes and provenance rather than trusting filenames.
Create scripts/windows/Collect-DeviceDiagnostics.ps1 and a sanitization step. Do not collect getprop/dumpsys indiscriminately into public logs. Remove serials, IMEI, MACs, network names/addresses and account values. Do not assume Android shell has root.

Gate: confirm model and actual accessible mode, or report BLOCKED. Unknown partition layout blocks all flash-related work. If bootloop remains, report recovery options separately and ask before changes. Do not automatically erase userdata. Preserve current boot/recovery images if technically possible only through separate safe, authorized read-only acquisition; do not fake a backup.

## PHASE 11 — UPSTREAM PORT RESEARCH AND BOOT CHAIN
Depends on 10 or explicitly documented offline research only. No device writes.

### Agent prompt
Research the specific Qualcomm MSM8917 platform and Lenovo TBX304 family. Find or implement a proper mainline device port rather than using a generic ARM64 VM kernel. Treat lk2nd as a secondary bootloader; its family support does not imply display or Linux kernel support.
Baseline sources to inspect (verify current branch and commit)
- https://github.com/msm8916-mainline/lk2nd
- https://github.com/msm8916-mainline/lk2nd/blob/main/Documentation/devices.md
- https://github.com/msm89x7-mainline/linux
- https://gitlab.postmarketos.org/postmarketOS/pmaports (hardware research only)
- Treat external port trees as evidence for drivers and board details only. Keep the distribution and packaging Debian-native.
- https://postmarketos.org/porting/
- https://github.com/SevenMaxs/android_device_lenovo_tb_x304l (historical reference; verify variant and branch)
Investigate actual HighwayStar TBX304 LineageOS sources and Lenovo downstream kernel, stock boot image and TWRP configuration. Record license, repository, branch, commit, relevant file paths and exact evidence. Do not assume TB-X304F and TB-X304L share all components. Review MSM8917 SoC support and upstream lk2nd device recognition; lk2nd-msm8952 is a candidate, not an unconditional flash command. Check current upstream build instructions and device quirks.
Boot research required
- Stock boot image header, page size, kernel/ramdisk/DTB organization, offsets, command line, partition size. Use vetted boot image inspection utilities and available verified current images.
- Does stock fastboot support temporary boot? Prior TWRP temporary boot was reported, but repeat compatibility checks for experimental image format; no assumption lk2nd can load a second stage without writing.
- Secondary payload placement and safety rules for the chosen lk2nd version. Never hardcode a historical offset or flash an lk2nd image into primary bootloader partitions.
- CPU architecture, board identifiers, bootloader model matching.
- DTB compatibility, reserved-memory, regulator, PMIC, clocks, GPIO, interrupt, display and storage evidence.
- Possible safe early console stages: UART only if known/accessible, verified kernel console, USB gadget if supported. Do not promise ADB in native Linux.
- Potential read-only or RAM-resident root filesystem; microSD only if driver and boot path are proven.
Create docs/BOOT_CHAIN.md, docs/HARDWARE_RESEARCH.md, docs/PARTITIONS.md, device/lenovo-tbx304l/board/hardware.json with field-level verified/unverified evidence. Every guessed field remains null. Record exact blockers. If no ready-made device tree exists, build minimal supported SoC description and board additions based on actual source, never copy another tablet's panel/regulator values.

Gate: reviewed boot plan, source pins and clearly identified missing hardware information. Research PASS does not imply a boot image exists.

## PHASE 12 — ARM64 BUILD AND MINIMAL NATIVE TABLET BOOT CANDIDATE
Depends on 11 plus verified Linux builder. Compilation only until gate 13. Virtual OS remains independent.

### Agent prompt
Compile a custom MSM8917 ARM64 kernel, matching TB-X304L DTB, minimal diagnostic initramfs and any verified required secondary bootloader. Keep this RAM diagnostic separate from the final Debian 13 system. Do not write a partition or claim installability.

### Implementation tasks
- If Phase 11 selects lk2nd, verify the actual target, build procedure, toolchain, commit and output format. Otherwise record the verified alternative boot path.
- Cross-compile ARM64 Linux with verified aarch64 toolchain; document compiler triple and version. Select a kernel config from the verified upstream platform plus minimal reviewed config fragment. Use established kernel build conventions; check actual config symbols rather than inventing them.
- Device tree: start with exact compatible existing SoC definitions. Add only verified board nodes and reserved-memory/clock/regulator/gpio data. Build DTBs and run dtc/available schema checks; inspect model, compatible and key nodes. Treat warnings meaningfully. Do not enable unverified charger/regulator sequencing.
- Minimal initramfs: include trusted ARM64 BusyBox/static equivalent and verified /init. Mount /proc, /sys, /dev, /run; log kernel version, arch, memory, device tree model, detected storage, available console. Keep eMMC unmounted or read-only. No auto mount read-write, firmware update, partitioning or data format.
- Configure boot logging using a demonstrated supported channel. Init must be PID-1-aware, fail clearly and never loop silently. Make a diagnostic mode capable of safe shutdown if supported.
- Package using exact verified boot image format and kernel/DTB arrangement. Inspect with the landed tooling, compare headers and sizes to partition limits. If packaging format is unknown, produce raw build outputs only and mark final packaging BLOCKED.
- Check kernel configuration against the chosen Debian 13 arm64 userspace and systemd requirements. Validate shared Rust binaries for the arm64 GNU ABI. Optional QEMU virt tests cover userspace only.
- Generate manifest, checksums, source commits, config and build logs. Set hardware_boot to NOT_STARTED. Do not execute or enable flashing.
Gate: compiler exits successfully; file/readelf/DTB checks verify actual aarch64 targets; boot image metadata validated where possible; no x86_64 artefacts in tablet bundle; all unknowns explicit. A kernel compilation PASS can coexist with image packaging BLOCKED.

## PHASE 13 — SAFE PHYSICAL BOOT TEST AND DRIVER BRING-UP
Depends on 10–12 and explicit user authorization for each hardware operation.

### Agent prompt
Perform a staged TB-X304L test only after providing the exact proposed operation and verified recovery strategy. Prefer temporary boot when validated for this specific image and stock bootloader. If not safely supported, stop rather than guessing. Do not erase Android for the first experiment.
Preflight gate (all required)
- Exactly one verified target device; correct mode and unlocked state.
- User understands current Android/LineageOS state, data risk and recovery path.
- A known good recovery route, verified image or other demonstrated return path is accessible. Preserve current boot image if recoverable. Do not treat unverified LineageOS as a guaranteed restore.
- Artifact model, architecture, hash, header, image size and location verified.
- Known power/battery state and stable USB cable.
- Proposed commands generated from verified upstream/device evidence, reviewed before execution.
- Exact destination partitions listed; initial test must be non-destructive where proven. Permanent changes require separate explicit confirmation.
Test sequence
1. Attempt only one approved reversible boot method. Collect actual output, observed screen and accessible logs. A blank display does not automatically prove boot failure; a logo does not prove Linux boot.
2. Verify native kernel arch, device-tree model and CPU/RAM; establish debug channel.
3. Enumerate storage read-only; check for errors.
4. Bring up display, then touchscreen; use verified panel timing, controller, regulators, orientation and input mapping. Test repeatability.
5. Bring up USB/OTG, Wi-Fi, Bluetooth using verified drivers/firmware. Firmware licensing matters; where redistribution is restricted, extract only from authorized device locally.
6. Enable graphics only if confirmed. Investigate Mesa/Freedreno, software fallback, actual KMS, input and rendering. No invented Vulkan support.
7. Audio, battery, charging, safe CPU/thermal controls, screen timeout, suspend/resume, and LTE last. No overclock or thermal override. Avoid stress workloads until charging and thermal monitoring are reliable.
8. After each change, record new kernel/DTB commit, image hash, log and test result. Modify one driver subsystem at a time. Revert to previously verified boot candidate if a change regresses.
Hardware matrix statuses: WORKING, PARTIAL, BROKEN, UNTESTED, NOT_SUPPORTED. Each status includes real evidence, build ID, date, test and limitations. Native shell alone is not a completed device port.

Gate for progressing: verified native boot, stable diagnostic channel, storage recognition, and documented safe return path. Graphical and network milestones get independent statuses.

## PHASE 14 — TABLET USERSPACE, NATIVE SHELL AND HARDWARE OPTIMIZATION
Depends on 13 for essential hardware and 09 for available shared modules.

### Agent prompt
Integrate minimal Debian 13 arm64 with the custom kernel and DTB proven in Phase 13. Reuse shared Rust services and shell sources. Keep the tested diagnostic image available for recovery.

### Implementation
- Resolve the separate signed arm64 source lock. Reuse the minimal Debian bootstrap from 02 with a verified arm64 builder or tested cross-build method. Package the custom kernel, modules, board files and permitted firmware as versioned .deb packages. Check initramfs contents and boot format against actual device evidence. Exclude the VM kernel.
- Generate ARM64 packages and binaries using the actual target ABI. Check ELF architecture and dependencies. Test portable core, daemon API and selected native GUI backend.
- Preserve user data and initially use an experimentally proven RAM/removable-media path if feasible. Internal storage install is a separate approved operation with verified partition layout.
- Verify systemd PID 1, D-Bus, udev, seat access and DRM/KMS on the device. Start Cage and the Wayland Slint shell as cyber. Test touch orientation, app launch, focus return, PipeWire streams and actual audio separately. Record unsupported drivers without substituting another stack.
- Build only required modules and optional package groups. Monitor actual RAM and CPU; reduce features if necessary. Use low-overhead renderer and hardware video acceleration only if proven.
- Test package manager, user credentials, file permissions, uptime, network, non-root GUI, suspend, safe shutdown and restore/recovery.
- Gaming: simple retro emulation and remote streaming; measure actual playback/latency. Security/developer: selective packages on-demand. External Wi-Fi support depends on verified USB power and kernel driver; not guaranteed.
- Record realistic memory targets and actual hardware results with build ID. Do not use virtualization benchmark as tablet performance.
Gate: tablet boots into native user session and required hardware matrix includes display, touch, stable storage, safe power and at least one usable debugging/network interface. Missing LTE/audio/GPU can be disclosed if not required by selected release; severe power/boot failures block release.

## PHASE 15 — VERIFIED TABLET RELEASE, UPDATES AND RECOVERY
Depends on 14 and separate user approval for permanent installation.

### Agent prompt
Prepare a model-specific release, not a generic recovery ZIP. Persistently install only after verified test boot and recoverability. Keep release and recovery instructions auditable.
Release tasks
- Package exact validated boot files, rootfs and installer format chosen from real device evidence; a TWRP zip is optional and only if verified safe/compatible.
- Create manifest with exact target, allowed board identifiers, architecture, format, destination partition constraints, size limits, digests, tested kernel/DTB commits, required hardware and recovery steps.
- Installer is fail-closed: refuses the wrong device, unsupported mode, disconnected/multiple devices, locked bootloader, missing/corrupted image, too-large partition image, lack of verification, missing approved recovery plan, stale consent, and unexpected command failure. Every destructive command individually reviewed.
- No automatic primary bootloader, modem, EFS or partition-table writes. No relock. Stop immediately on flash error; do not continue blindly.
- Provide clear, actually verified restoration steps using appropriate known-good compatible images. Retain tested recovery path. Never invent a stock image location or claim personal data backup exists when it does not.
- Use authenticated APT repositories and signed repository metadata for updates. Test upgrades on a disposable root copy. Keep boot and kernel changes behind separate approval and verified recovery. Never assume A/B support.
- Fresh install and cold boot testing must use actual physical device with authorization. Test wrong-target refusal and digest corruption offline, without touching the tablet.
- Mark documented limitations; no label "stable" while essential hardware remains unreliable. Final build reports identify physical vs VM evidence precisely.

## RESUME / RECOVERY PROMPTS FOR A SMALL CODING MODEL

### Start next phase
Read AGENTS.md, STATE.json, this playbook's requested phase, the previous report, and relevant source files only. Check git status. Confirm prerequisites. Implement Phase <NN> only. Execute its required gates. If an external dependency is blocked, complete independent local portions, record the blocker, and stop rather than marking PASS. Return the actual report.

### Fix a failed test
Do not rewrite the whole subsystem. Read the failing test, exact log, configuration, manifest and relevant implementation. Reproduce the failure with the smallest case. Explain the root cause with evidence. Make the smallest justified fix, add a regression test, run the failing test then relevant suite, update phase report. If hardware or runner is missing, mark BLOCKED. Do not delete or disable the test.

### Continue after context reset
Read AGENTS.md, STATE.json, latest phase report, git status and git diff. Determine current implementation from repository, not memory. Resume only incomplete tasks in the active phase. Preserve existing working tests and code. Document any conflicts. Never make a phase PASS based on a previous model's summary alone.

### Review before release
Act as reviewer, not feature developer. Validate manifests, checksums, source locks, target architecture, build results, test logs, permissions, secrets, launch argument handling, disk write guards, recovery evidence and user-facing docs. List severity and reproduce issues. Block release for unsafe writes, false claims, missing integrity checks or failed mandatory tests. Fix one issue at a time and re-run gates. Never flash to prove a code review.

## PHASE REPORT TEMPLATE

```text
# Phase NN — title
Status: PASS | FAIL | BLOCKED
Target:
Source commit:
Environment:
What changed:
Files changed:
Actual commands and results:
  - command, environment, exit code, evidence path, outcome
Negative/regression tests:
Artifact names and verified digests:
Runtime evidence:
Known limitations and untested claims:
Safety review:
Decisions and tradeoffs:
Next exact action:
```

## DELIVERY CHECKLIST
Virtual v0.1 (first achievable release):
- Minimal Debian 13 amd64 root image, generic Debian kernel and matching initramfs.
- Reproducible source and Linux builder scripts.
- Automated serial boot evidence.
- Verified systemd, D-Bus, udev and Rust telemetry, launcher, power and network modules.
- Non-root Rust + Slint session under Cage with Wayland interaction evidence and a verified PipeWire stream.
- Functional terminal/settings/app integration.
- Optional verified module packages and honest unavailable statuses.
- Windows-native QEMU and future Linux/WSL test instructions.
- SHA-256 manifest, package list, logs, release notes, licenses.
Tablet experimental release (later):
- Correct model and hardware evidence.
- Debian 13 arm64 userspace, custom MSM8917 kernel, matching DTB and verified boot format.
- Native boot proven on actual TB-X304L.
- Driver matrix and real power/graphics/network results.
- Safe installation and verified recovery documentation.
- Explicit approval before any persistent hardware write.

## REFERENCE DOCUMENTATION (VERIFY AT THE SELECTED VERSIONS)
Official sources to inspect, not permission to assume hardware support:
- QEMU direct Linux boot: https://www.qemu.org/docs/master/system/linuxboot.html
- QEMU options: https://www.qemu.org/docs/master/system/qemu-manpage.html
- Debian 13 release information and package catalog: https://www.debian.org/releases/trixie/ and https://packages.debian.org/trixie/
- Debian archive snapshots and manuals: https://snapshot.debian.org/ and https://manpages.debian.org/trixie/
- systemd and logind: https://systemd.io/ and https://www.freedesktop.org/software/systemd/man/latest/org.freedesktop.login1.html
- Cage and PipeWire: https://github.com/cage-kiosk/cage and https://docs.pipewire.org/
- GitHub Actions: https://docs.github.com/en/actions
- Slint backend documentation: https://docs.slint.dev/latest/docs/slint/guide/backends-and-renderers/backend_winit/
- lk2nd device list: https://github.com/msm8916-mainline/lk2nd/blob/main/Documentation/devices.md
- lk2nd upstream: https://github.com/msm8916-mainline/lk2nd
- Qualcomm MSM89x7 kernel development: https://github.com/msm89x7-mainline/linux
- postmarketOS porting: https://postmarketos.org/porting/
The master rule: compile what can be compiled, test what can be tested, and never pretend a missing hardware test passed.
