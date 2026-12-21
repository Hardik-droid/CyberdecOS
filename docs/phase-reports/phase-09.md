# Phase 09 — Virtual Edition Release, Performance and Regression

Status: `BLOCKED` (`release_status: "BLOCKED_NOT_RELEASED"`; benchmarks, 4/4 negative artifact tests, 200/200 regression tests, and release documentation `PASS`; CVE scan `NOT_RUN`, root `LICENSE` vs Slint `GPL-3.0-only` unresolved, and optional Phases 07–08 VM gates `BLOCKED`)
Target: `virtual-x86_64` (`phase09-release` branch; `tablet-tbx304l` `NOT_SUPPORTED`)
Verified Artifact Baseline: `virtual-build-011` (GitHub Actions run `50803039673`, commit `e2461d3d1cf0`)

## Measured QEMU 11.2.0 Performance (2 vCPUs, 2048 MiB, `-accel tcg`, `-nic none`)

| Metric | Console (`virtual-x86_64-20261221T124305Z-e2461d3d1cf0`) | Desktop (`virtual-x86_64-20261221T125227Z-e2461d3d1cf0`) | Goal |
| --- | --- | --- | --- |
| Guest boot time (median) | `39.345s` (`37.98s`–`40.71s`) | `69.0045s` (`68.568s`–`69.441s`, incl. smoke checks) | Measured |
| Pre-GUI / Console RAM (median) | `150.28 MiB` (`149.25`–`151.31 MiB`) | `180.25 MiB` (`178.52`–`181.97 MiB`) | `< 200 MB` (`PASS`) |
| Desktop idle RAM (median) | `null` | `230.48 MiB` (`229.81`–`231.15 MiB`) | `< 350 MB` (`PASS`) |
| `cyberdeck-shell` `VmRSS` (median) | `null` | `23.86 MiB` (`23.859`–`23.863 MiB`) | `< 80 MB` (`PASS`) |
| Cumulative CPU idle % | `null` | `38.05%` (`37.01%`–`39.09%`) | Measured |
| `rootfs.ext4` size | `1,073,741,824` B (`1024 MiB`, `106` `.deb`s) | `1,543,503,872` B (`1472 MiB`, `274` `.deb`s) | Measured |
| `app_startup_seconds` | `null` | `null` | Not measured separately |

## Negative & Regression Verification
- **Negative Artifact Tests (4/4 `PASS`, exit `2`, `BAD_ARTIFACT`, `qemu_launched: false`):**
  - Tampered size (`work/phase09-bench/neg-tampered.json`)
  - Tampered SHA-256 1-byte flip (`work/phase09-bench/neg-tampered-digest.json`)
  - Missing `initramfs` (`work/phase09-bench/neg-missing-file.json`)
  - Wrong target `tablet-tbx304l` (`work/phase09-bench/neg-wrong-target.json`)
- **Full Regression Suite (`200 passed, 0 failed`, `3` honest Windows skips):**
  - Root Rust workspace (`fmt`, `clippy -D warnings`, `test`): `23/23 PASS`
  - `crates/shell` (`fmt`, `clippy -D warnings`, `test`, after removing duplicate `phase08_security_dev_and_homelab_safety_and_parsers` at `src/lib.rs:681-752`): `17/17 PASS`
  - Python 5-module suite (`test_measure_vm.py`, `test_qemu_smoke.py`, `test_verify_artifacts.py`, `test_pipeline_integration.py`, `test_app_configs.py`): `160/160 PASS` (`skipped=3`)

## Release Documentation Updated
- `RELEASE_NOTES.md`, `BUILD.md`, `SECURITY.md`, `compatibility.json` (audited by `qa-debug` and `qa-review` with exact parity to `work/phase09-bench/{console,desktop}-summary.json`).

## Remaining Release Blockers
1. Automated CVE/vulnerability scan (`security_scanning: NOT_RUN`, `cve_db_date: null`).
2. Repository root `LICENSE` vs `crates/shell` `GPL-3.0-only` compatibility decision before publishing binaries.
3. Optional Phase 07/08 live VM gates and `crates/shell/src/lib.rs` CI rebuild.
