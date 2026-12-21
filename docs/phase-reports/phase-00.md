# Phase 00 — Repository, host doctor, guardrails
Status: PASS
Target: Host orchestration / repository scaffold (`virtual-x86_64` and `tablet-tbx304l` configs validated; no OS build, boot, or GUI executed)
Source commit: null (Git initialized with 0 commits; no commit or push performed)
Environment: Microsoft Windows 11 Home Single Language (10.0.26300, 64-bit), Windows PowerShell 5.1.26100.10248 (Desktop), Python 3.13.7 (via `py -3`), Drive D: total 1,024,192,409,600 bytes / free 111,583,068,160 bytes (103.92 GiB). WSL and Docker Desktop are not required and were not started or installed. No tablet interaction performed.

What changed:
- Verified the Phase 00 scaffold, permanent agent rules (`AGENTS.md`), ignore and line-ending rules (`.gitignore`, `.gitattributes`), target configs (`config/targets/virtual-x86_64.toml`, `config/targets/tablet-tbx304l.toml`), host doctor (`scripts/windows/Doctor.ps1`), state/config validator (`scripts/windows/Validate-Project.ps1`, `scripts/windows/validate_configs.py`), and CLI entrypoint (`cyberdeck.ps1`).
- Confirmed the prior `[AllowEmptyCollection()]` fix on `Find-ToolBinary` and `Test-ToolProbe` in `scripts/windows/Doctor.ps1` resolves empty-collection binding under `Set-StrictMode -Version Latest` in PowerShell 5.1.
- Re-ran the full 14-check Phase 00 validation suite, including negative tests (missing required tool, invalid subcommand, unimplemented subcommand, swapped architecture, `allow_flash = true`, placeholder version) and spaces-in-path positive tests (`doctor -Json -OutputPath` and `status -RepoRoot` using `Copy-Item -Path`).
- Fixed no further script defects because all 14/14 checks passed with zero PowerShell AST errors and zero Python compile errors. (The earlier failure in step 12 was caused by invoking `Copy-Item -LiteralPath` with a `*.toml` wildcard in the test harness, not by a repository script bug.)
- Updated `STATE.json` phase `"00"` with `status: "PASS"`, UTC timestamp, changed paths, and all 14 Wave 1 + 5 Wave 2 recorded test entries while keeping `active_phase: "00"`, `last_verified_commit: null`, and target `build`/`boot`/`gui` states at `NOT_STARTED`.
- Wave 2 follow-up (#17/#36): tightened `scripts/windows/validate_configs.py` to enforce `tests[].result` in `{PASS, FAIL, SKIP, BLOCKED, NOT_APPLICABLE}` and `tests[].log_path` as `null` or a safe relative path, added 5 Wave 2 regression/compile checks, and recorded the approved offline Phase reports (`01`, `02`, `03`, `04`, `05`, `06`, `07`, `08`, `10`, `11`) honestly in `STATE.json` as `BLOCKED` with their `report_path` and real blocker summaries (plus top-level `blockers` array).
- Removed temporary fixture directories (`work/phase00-fixtures`, `work/phase00-wave2-fixtures`, and `work/space test dir`) after verification while preserving logs under `work/phase00-logs/`.

Files changed:
- `STATE.json` — recorded Phase 00 `PASS` (19 real test records), offline-approved Phases `01`-`08`/`10`-`11` as `BLOCKED` with real blocker summaries, and top-level external `blockers`.
- `scripts/windows/validate_configs.py` — Wave 2 validation rules for `tests[].result` enum and `tests[].log_path` safety (`null` or safe relative path).
- `docs/phase-reports/phase-00.md` — this closeout report (updated in Wave 2).
- Existing Phase 00 files verified in place (no edits made in closeout/Wave 2): `.gitattributes`, `.gitignore`, `AGENTS.md`, `README.md`, `config/targets/tablet-tbx304l.toml`, `config/targets/virtual-x86_64.toml`, `cyberdeck.ps1`, `scripts/windows/Doctor.ps1`, `scripts/windows/Validate-Project.ps1`.

Host capabilities observed by `cyberdeck.ps1 doctor` (2026-12-21T01:26:09Z / 2026-12-21T01:26:15Z):
- Available: `git` 2.51.1.windows.1, `ssh` OpenSSH_for_Windows_9.5p2 (LibreSSL 3.8.2), `scp`, `adb` 1.0.41 (version check only), `fastboot` 37.0.3-16887417 (version check only), `rustc` 1.97.1 (`8bab26f4f 2026-07-14`), `cargo` 1.97.1 (`c980f4866 2026-06-30`), `rustup` 1.29.0 (`28d1352db 2026-03-05`), `python3` 3.13.7 (via `py_launcher`), `powershell` 5.1.26100.10248, `tar` (bsdtar 3.8.9), `curl` 8.23.0.
- Optional / absent: `gh`, `qemu-system-x86_64`, `qemu-system-aarch64`, `qemu-img`, `pwsh`, `shellcheck`.
- WSL read-only query (`wsl.exe --status`, exit 0): `Default Distribution: docker-desktop; Default Version: 2`. CyberDeck OS does not install, launch, repair, or require WSL or Docker Desktop.
- Workspace: `D:\tab\CyberDeckOS` (`exists=True`, `git_repo=True`).

Actual commands and results:
All executed in `Windows 11 Home Single Language 10.0.26300 (64-bit), Windows PowerShell 5.1.26100.10248, Python 3.13.7` (see `work/phase00-logs/test-summary.json`).
- `Parser::ParseFile on cyberdeck.ps1, scripts/windows/Doctor.ps1, scripts/windows/Validate-Project.ps1` | exit 0 | `work/phase00-logs/ps-ast-check.txt` | PASS (0 parse errors: 1211, 3042, and 283 tokens)
- `py -3 -m py_compile scripts/windows/validate_configs.py` | exit 0 | `work/phase00-logs/py-compile.txt` | PASS
- `powershell -NoProfile -File .\cyberdeck.ps1 doctor` | exit 0 | `work/phase00-logs/doctor-readable.txt` | PASS (`Result: OK`)
- `powershell -NoProfile -File .\cyberdeck.ps1 doctor -Json -OutputPath "work\space test dir\doctor report.json"` | exit 0 | `work/phase00-logs/doctor-json-spaces.json` (copy of output file at `work/phase00-logs/doctor-json-spaces-outputfile.json`) | PASS (both stdout and file parsed via `ConvertFrom-Json`, `schema_version=1`, `ok=true`)
- `powershell -NoProfile -File .\cyberdeck.ps1 doctor -Require git,qemu-system-x86_64` | exit 2 (expected 2) | `work/phase00-logs/doctor-require-missing.txt` | PASS (stderr reports missing `qemu-system-x86_64`)
- `powershell -NoProfile -File .\cyberdeck.ps1 status` | exit 0 | `work/phase00-logs/status-readable.txt` | PASS (`Validation: OK`)
- `Get-Content .\STATE.json -Raw | ConvertFrom-Json` | exit 0 | `work/phase00-logs/state-convertfrom-json.txt` | PASS (re-verified after final `STATE.json` update)
- `powershell -NoProfile -File .\cyberdeck.ps1 help` | exit 0 | `work/phase00-logs/help.txt` | PASS
- `powershell -NoProfile -File .\cyberdeck.ps1 bogus` | exit 2 (expected 2) | `work/phase00-logs/invalid-subcommand-bogus.txt` | PASS (stderr: `Unknown subcommand 'bogus'.`)
- `powershell -NoProfile -File .\cyberdeck.ps1 build` | exit 2 (expected 2) | `work/phase00-logs/unimplemented-subcommand-build.txt` | PASS (stderr: `Subcommand 'build' is not implemented in Phase 00.`)
- `powershell -NoProfile -File .\cyberdeck.ps1 status -RepoRoot "<temp>/swapped-arch"` | exit 1 (expected 1) | `work/phase00-logs/neg-swapped-arch.txt` | PASS (rejected `architecture='aarch64'` and `debian_arch='arm64'` for `virtual-x86_64`)
- `powershell -NoProfile -File .\cyberdeck.ps1 status -RepoRoot "<temp>/allow-flash"` | exit 1 (expected 1) | `work/phase00-logs/neg-allow-flash.txt` | PASS (rejected `safety.allow_flash must be False` for `tablet-tbx304l`)
- `powershell -NoProfile -File .\cyberdeck.ps1 status -RepoRoot "<temp>/placeholder-version"` | exit 1 (expected 1) | `work/phase00-logs/neg-placeholder-version.txt` | PASS (rejected `kernel.version: placeholder or empty value 'TBD' is not allowed`)
- `powershell -NoProfile -File .\cyberdeck.ps1 status -RepoRoot "<temp>/space fixture dir"` | exit 0 | `work/phase00-logs/pos-spaces-status.txt` | PASS (`Validation: OK` using `Copy-Item -Path`)
- `py -3 -m py_compile scripts/windows/validate_configs.py` (Wave 2) | exit 0 | `work/phase00-logs/wave2-py-compile.txt` | PASS
- `powershell -NoProfile -File .\cyberdeck.ps1 status -RepoRoot "<temp>/bad-result"` (Wave 2) | exit 1 (expected 1) | `work/phase00-logs/wave2-neg-bad-test-result.txt` | PASS (rejected `result 'BOGUS'`)
- `powershell -NoProfile -File .\cyberdeck.ps1 status -RepoRoot "<temp>/traversal-log-path"` (Wave 2) | exit 1 (expected 1) | `work/phase00-logs/wave2-neg-traversal-log-path.txt` | PASS (rejected `../secret.txt`)
- `powershell -NoProfile -File .\cyberdeck.ps1 status -RepoRoot "<temp>/abs-log-path"` (Wave 2) | exit 1 (expected 1) | `work/phase00-logs/wave2-neg-abs-log-path.txt` | PASS (rejected `C:\Windows\win.ini`)
- `powershell -NoProfile -File .\cyberdeck.ps1 status -RepoRoot "<temp>/null-log-path"` (Wave 2) | exit 0 | `work/phase00-logs/wave2-pos-null-log-path.txt` | PASS (`log_path: null` allowed)
- `git diff --check` | exit 0 | stdout (empty) | PASS (note: repository has 0 commits, so untracked files are not covered by `git diff --check`)

Negative/regression tests:
- `[AllowEmptyCollection()]` regression covered by `cyberdeck.ps1 doctor` (which invokes `Test-ToolProbe` for `powershell` with `-CommandNames @()` and for `git` with default `-ExplicitPaths @()`).
- Missing required tool fails nonzero (`exit 2`): `doctor -Require git,qemu-system-x86_64`.
- Unknown subcommand (`bogus`) and unimplemented subcommand (`build`) fail nonzero (`exit 2`) with usage output on stderr.
- Swapped architecture on `virtual-x86_64.toml` fails nonzero (`exit 1`).
- `safety.allow_flash = true` on `tablet-tbx304l.toml` fails nonzero (`exit 1`).
- Placeholder `kernel.version = "TBD"` fails nonzero (`exit 1`).
- Wave 2 `validate_configs.py` tests: invalid `tests[].result = "BOGUS"` (`exit 1`), traversal `tests[].log_path = "../secret.txt"` (`exit 1`), absolute `tests[].log_path = "C:\Windows\win.ini"` (`exit 1`), and valid `tests[].log_path = null` (`exit 0`).
- Paths containing spaces tested positively for both `doctor -Json -OutputPath` and `status -RepoRoot`.

Artifact names and verified digests:
- None. Phase 00 produces repository scaffolding and host checks only; no OS images, rootfs, kernel, initramfs, or binaries were built.

Runtime evidence:
- Host-side PowerShell 5.1 and Python 3.13.7 execution only (logs under `work/phase00-logs/`, ignored by `.gitignore`).
- No Linux rootfs build, QEMU boot, GUI launch, or physical tablet runtime test has occurred.

Known limitations and untested claims:
- `cyberdeck.ps1`, `scripts/windows/Doctor.ps1`, and `scripts/windows/Validate-Project.ps1` currently have LF endings on disk (PowerShell 5.1 parsed all 3 cleanly; `.gitattributes` sets `*.ps1 text eol=crlf` for Git normalization on commit).
- `git diff --check` reports exit 0 because there are 0 commits and no staged/tracked edits; line-ending/whitespace checks will apply more strictly once an initial commit exists.
- `validate_configs.py` was compiled (`py_compile`) and exercised via `cyberdeck.ps1 status` plus temporary fixture negative/positive tests, not packaged as a standalone `unittest` suite. Wave 2 closed the prior `tests[].result` and `tests[].log_path` validation gap.
- Upcoming phases require external prerequisites not yet present on this host: `gh` CLI (if using GitHub Actions dispatch), `qemu-system-x86_64` (for local Windows QEMU runs), `shellcheck` (for Linux bash linting), and an authorized Linux builder/verified Debian 13 lock (Phase 01).
- `last_verified_commit` remains `null` until an initial Git commit is authorized.

Safety review:
- Zero tablet commands executed (`adb`/`fastboot` were queried strictly for version strings by `Doctor.ps1`).
- Zero flash, erase, unlock, relock, reboot, or partition operations exist in Phase 00 scripts.
- `safety.allow_flash = false` is enforced by `validate_configs.py` for both targets, and `tablet-tbx304l` forbids `qemu-direct-linux`.
- Zero emails, tokens, passwords, IMEIs, MAC addresses, device serials, or home-network IPs were written to `STATE.json`, `docs/phase-reports/phase-00.md`, or `work/phase00-logs/`. (Local `Doctor.ps1` output under gitignored `work/phase00-logs/` records local executable paths on the workstation, including the cargo/python install prefix under the user profile.)
- WSL and Docker Desktop were neither installed, repaired, nor launched.

Decisions and tradeoffs:
- Left `.ps1` line endings unchanged during closeout to avoid unnecessary churn across scripts already validated with `.gitattributes` handling CRLF normalization.
- Recorded top-level `STATE.json` `blockers` and each approved offline phase (`01`-`08`, `10`, `11`) as `BLOCKED` in Wave 2 so `cyberdeck.ps1 status` honestly reflects external blockers across the repo; Phase 00 itself remains `PASS`.
- Kept `active_phase: "00"` and targets `virtual-x86_64` / `tablet-tbx304l` at `NOT_STARTED` pending independent review and explicit phase transition.

Next exact action:
- Independent review of Phase 00 deliverables by `@reviewer`, then (if approved) authorize an initial Git commit if desired and advance to Phase 01 (`config/sources.lock.json`, `scripts/linux/doctor.sh`, CI workflows, and remote/GitHub build backend) using a verified Linux runner.
