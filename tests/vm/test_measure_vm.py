"""Unit tests for scripts/ci/measure_vm.py.

IMPORTANT: All fixtures in this test module are explicitly labeled
SYNTHETIC_UNIT_TEST. They test aggregator logic only and are NOT evidence of
real QEMU VM boots, guest RAM/CPU measurements, or Phase 09 pass status.
"""

from __future__ import annotations

import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

REPO_ROOT = Path(__file__).resolve().parents[2]
SCRIPT_PATH = REPO_ROOT / "scripts" / "ci" / "measure_vm.py"
sys.path.insert(0, str(REPO_ROOT / "scripts" / "ci"))

import measure_vm  # noqa: E402


def _make_run_payload(
    *,
    build_id: str = "build-synthetic-001",
    qemu_accel: str = "tcg",
    ram_mb: int = 2048,
    vcpus: int = 2,
    host_os: str = "SYNTHETIC_UNIT_TEST host",
    metrics: dict | None = None,
    run_id: str | None = "synthetic-run-1",
    data_origin: str = "SYNTHETIC_UNIT_TEST",
) -> dict:
    return {
        "schema_version": 1,
        "run_id": run_id,
        "timestamp_utc": "2026-12-21T00:00:00Z",
        "data_origin": data_origin,
        "environment": {
            "qemu_accel": qemu_accel,
            "ram_mb": ram_mb,
            "vcpus": vcpus,
            "host_os": host_os,
            "build_id": build_id,
        },
        "metrics": metrics if metrics is not None else {},
    }


def _write_json(path: Path, payload: dict) -> Path:
    path.write_text(json.dumps(payload, indent=2) + "\n", encoding="utf-8", newline="\n")
    return path


def _run_cli(*args: str) -> subprocess.CompletedProcess[str]:
    return subprocess.run(
        [sys.executable, str(SCRIPT_PATH), *args],
        capture_output=True,
        text=True,
        timeout=30,
        check=False,
    )


class TestMeasureVmMediansAndHonesty(unittest.TestCase):
    def test_odd_count_exact_stats(self) -> None:
        with tempfile.TemporaryDirectory(prefix="cyberdeck-measure-odd-") as tmp:
            tmp_dir = Path(tmp)
            runs = [
                _write_json(
                    tmp_dir / "r1.json",
                    _make_run_payload(
                        run_id="r1",
                        metrics={
                            "boot_time_seconds": 14.5,
                            "console_ram_mb": 160.0,
                            "gui_idle_ram_mb": 310.0,
                            "shell_rss_mb": 62.5,
                            "cpu_idle_percent": 2.1,
                            "app_startup_seconds": 0.9,
                            "rootfs_size_bytes": 500000000,
                        },
                    ),
                ),
                _write_json(
                    tmp_dir / "r2.json",
                    _make_run_payload(
                        run_id="r2",
                        metrics={
                            "boot_time_seconds": 10.2,
                            "console_ram_mb": 148.0,
                            "gui_idle_ram_mb": 295.0,
                            "shell_rss_mb": 58.0,
                            "cpu_idle_percent": 1.0,
                            "app_startup_seconds": 0.5,
                            "rootfs_size_bytes": 500000000,
                        },
                    ),
                ),
                _write_json(
                    tmp_dir / "r3.json",
                    _make_run_payload(
                        run_id="r3",
                        metrics={
                            "boot_time_seconds": 12.0,
                            "console_ram_mb": 152.0,
                            "gui_idle_ram_mb": 300.0,
                            "shell_rss_mb": 60.0,
                            "cpu_idle_percent": 1.5,
                            "app_startup_seconds": 0.7,
                            "rootfs_size_bytes": 500000000,
                        },
                    ),
                ),
            ]
            report = measure_vm.aggregate_runs(runs)
            self.assertEqual(report["measurement_status"], "MEASURED")
            self.assertEqual(report["run_count"], 3)
            self.assertTrue(report["contains_synthetic_data"])
            self.assertEqual(
                report["metrics"]["boot_time_seconds"],
                {"count": 3, "min": 10.2, "median": 12.0, "max": 14.5},
            )
            self.assertEqual(
                report["metrics"]["console_ram_mb"],
                {"count": 3, "min": 148.0, "median": 152.0, "max": 160.0},
            )
            self.assertEqual(
                report["metrics"]["rootfs_size_bytes"],
                {"count": 3, "min": 500000000, "median": 500000000, "max": 500000000},
            )
            self.assertEqual(report["goals"]["console_ram_mb"]["goal_status"], "WITHIN_GOAL")
            self.assertEqual(report["goals"]["gui_idle_ram_mb"]["goal_status"], "WITHIN_GOAL")
            self.assertEqual(report["goals"]["shell_rss_mb"]["goal_status"], "WITHIN_GOAL")

    def test_even_count_decimal_exact_median(self) -> None:
        with tempfile.TemporaryDirectory(prefix="cyberdeck-measure-even-") as tmp:
            tmp_dir = Path(tmp)
            runs = [
                _write_json(
                    tmp_dir / "r1.json",
                    _make_run_payload(
                        run_id="r1",
                        metrics={
                            "boot_time_seconds": 0.1,
                            "console_ram_mb": 100.0,
                            "rootfs_size_bytes": 100,
                        },
                    ),
                ),
                _write_json(
                    tmp_dir / "r2.json",
                    _make_run_payload(
                        run_id="r2",
                        metrics={
                            "boot_time_seconds": 0.2,
                            "console_ram_mb": 105.0,
                            "rootfs_size_bytes": 101,
                        },
                    ),
                ),
                _write_json(
                    tmp_dir / "r3.json",
                    _make_run_payload(
                        run_id="r3",
                        metrics={
                            "boot_time_seconds": 0.4,
                            "console_ram_mb": 115.0,
                            "rootfs_size_bytes": 104,
                        },
                    ),
                ),
                _write_json(
                    tmp_dir / "r4.json",
                    _make_run_payload(
                        run_id="r4",
                        metrics={
                            "boot_time_seconds": 0.9,
                            "console_ram_mb": 130.0,
                            "rootfs_size_bytes": 110,
                        },
                    ),
                ),
            ]
            report = measure_vm.aggregate_runs(runs)
            # Sorted boot times: [0.1, 0.2, 0.4, 0.9] -> exact median 0.3 (not 0.30000000000000004)
            self.assertEqual(report["metrics"]["boot_time_seconds"]["median"], 0.3)
            self.assertEqual(report["metrics"]["console_ram_mb"]["median"], 110.0)
            self.assertEqual(report["metrics"]["rootfs_size_bytes"]["median"], 102.5)
            # Unspecified metrics remain strictly None.
            self.assertIsNone(report["metrics"]["gui_idle_ram_mb"])
            self.assertIsNone(report["metrics"]["shell_rss_mb"])

    def test_even_count_int_exact_integer_median(self) -> None:
        with tempfile.TemporaryDirectory(prefix="cyberdeck-measure-int-") as tmp:
            tmp_dir = Path(tmp)
            runs = [
                _write_json(tmp_dir / "r1.json", _make_run_payload(metrics={"rootfs_size_bytes": 100})),
                _write_json(tmp_dir / "r2.json", _make_run_payload(metrics={"rootfs_size_bytes": 102})),
            ]
            report = measure_vm.aggregate_runs(runs)
            median = report["metrics"]["rootfs_size_bytes"]["median"]
            self.assertEqual(median, 101)
            self.assertIs(type(median), int)

    def test_mixed_null_and_present_metrics(self) -> None:
        with tempfile.TemporaryDirectory(prefix="cyberdeck-measure-mixed-") as tmp:
            tmp_dir = Path(tmp)
            runs = [
                _write_json(
                    tmp_dir / "r1.json",
                    _make_run_payload(
                        run_id="r1",
                        metrics={
                            "boot_time_seconds": 11.0,
                            "console_ram_mb": None,
                            "shell_rss_mb": 90.0,
                        },
                    ),
                ),
                _write_json(
                    tmp_dir / "r2.json",
                    _make_run_payload(
                        run_id="r2",
                        metrics={
                            "boot_time_seconds": None,
                            "console_ram_mb": 175.0,
                        },
                    ),
                ),
                _write_json(
                    tmp_dir / "r3.json",
                    _make_run_payload(
                        run_id="r3",
                        metrics={
                            "boot_time_seconds": 13.0,
                            "console_ram_mb": 185.0,
                            "shell_rss_mb": 84.0,
                        },
                    ),
                ),
            ]
            report = measure_vm.aggregate_runs(runs)
            self.assertEqual(
                report["metrics"]["boot_time_seconds"],
                {"count": 2, "min": 11.0, "median": 12.0, "max": 13.0},
            )
            self.assertEqual(
                report["metrics"]["console_ram_mb"],
                {"count": 2, "min": 175.0, "median": 180.0, "max": 185.0},
            )
            self.assertEqual(
                report["metrics"]["shell_rss_mb"],
                {"count": 2, "min": 84.0, "median": 87.0, "max": 90.0},
            )
            self.assertIsNone(report["metrics"]["gui_idle_ram_mb"])
            self.assertEqual(report["goals"]["console_ram_mb"]["goal_status"], "WITHIN_GOAL")
            self.assertEqual(report["goals"]["gui_idle_ram_mb"]["goal_status"], "NOT_MEASURED")
            self.assertEqual(report["goals"]["shell_rss_mb"]["goal_status"], "EXCEEDS_GOAL")

    def test_all_null_metrics_stay_null(self) -> None:
        with tempfile.TemporaryDirectory(prefix="cyberdeck-measure-null-") as tmp:
            tmp_dir = Path(tmp)
            runs = [
                _write_json(
                    tmp_dir / "r1.json",
                    _make_run_payload(
                        metrics={name: None for name in measure_vm.ALL_METRICS}
                    ),
                ),
                _write_json(tmp_dir / "r2.json", _make_run_payload(metrics={})),
            ]
            report = measure_vm.aggregate_runs(runs)
            self.assertEqual(report["measurement_status"], "NO_METRICS_MEASURED")
            for metric_name in measure_vm.ALL_METRICS:
                self.assertIsNone(report["metrics"][metric_name], metric_name)
            for goal_name in ("console_ram_mb", "gui_idle_ram_mb", "shell_rss_mb"):
                goal = report["goals"][goal_name]
                self.assertEqual(goal["goal_status"], "NOT_MEASURED")
                self.assertIsNone(goal["measured_value"])
                self.assertTrue(goal["informational_only"])
                self.assertFalse(goal["release_gate"])

    def test_goal_boundary_strict_less_than(self) -> None:
        with tempfile.TemporaryDirectory(prefix="cyberdeck-measure-goal-") as tmp:
            tmp_dir = Path(tmp)
            run_file = _write_json(
                tmp_dir / "r1.json",
                _make_run_payload(
                    metrics={
                        "console_ram_mb": 200.0,  # Exact boundary -> EXCEEDS_GOAL (< 200)
                        "gui_idle_ram_mb": 349.9,  # Strictly below -> WITHIN_GOAL (< 350)
                        "shell_rss_mb": 80,  # Exact boundary -> EXCEEDS_GOAL (< 80)
                    }
                ),
            )
            report = measure_vm.aggregate_runs([run_file])
            self.assertEqual(report["goals"]["console_ram_mb"]["goal_status"], "EXCEEDS_GOAL")
            self.assertEqual(report["goals"]["gui_idle_ram_mb"]["goal_status"], "WITHIN_GOAL")
            self.assertEqual(report["goals"]["shell_rss_mb"]["goal_status"], "EXCEEDS_GOAL")
            self.assertEqual(
                report["goals_policy"],
                "INFORMATIONAL_OPTIMIZATION_GOALS_NOT_RELEASE_GATES",
            )


class TestMeasureVmValidationRejections(unittest.TestCase):
    def test_rejects_empty_input_list(self) -> None:
        with self.assertRaises(measure_vm.MeasurementValidationError):
            measure_vm.aggregate_runs([])

    def test_rejects_mismatched_build_id(self) -> None:
        with tempfile.TemporaryDirectory(prefix="cyberdeck-measure-bid-") as tmp:
            tmp_dir = Path(tmp)
            r1 = _write_json(tmp_dir / "r1.json", _make_run_payload(build_id="build-a"))
            r2 = _write_json(tmp_dir / "r2.json", _make_run_payload(build_id="build-b"))
            proc = _run_cli("--runs", str(r1), str(r2))
            self.assertEqual(proc.returncode, measure_vm.EXIT_INVALID_INPUT)
            self.assertIn("build_id", proc.stderr)

    def test_rejects_mismatched_environment_metadata(self) -> None:
        with tempfile.TemporaryDirectory(prefix="cyberdeck-measure-env-") as tmp:
            tmp_dir = Path(tmp)
            r1 = _write_json(tmp_dir / "r1.json", _make_run_payload(ram_mb=2048))
            r2 = _write_json(tmp_dir / "r2.json", _make_run_payload(ram_mb=4096))
            with self.assertRaisesRegex(measure_vm.MeasurementValidationError, "ram_mb"):
                measure_vm.aggregate_runs([r1, r2])

    def test_rejects_missing_required_metadata(self) -> None:
        with tempfile.TemporaryDirectory(prefix="cyberdeck-measure-meta-") as tmp:
            tmp_dir = Path(tmp)
            for field in measure_vm.REQUIRED_ENV_FIELDS:
                payload = _make_run_payload()
                del payload["environment"][field]
                path = _write_json(tmp_dir / f"missing_{field}.json", payload)
                with self.assertRaisesRegex(measure_vm.MeasurementValidationError, field):
                    measure_vm.aggregate_runs([path])

    def test_rejects_negative_metric_values(self) -> None:
        with tempfile.TemporaryDirectory(prefix="cyberdeck-measure-neg-") as tmp:
            tmp_dir = Path(tmp)
            for name in measure_vm.ALL_METRICS:
                payload = _make_run_payload(metrics={name: -1})
                path = _write_json(tmp_dir / f"neg_{name}.json", payload)
                proc = _run_cli("--runs", str(path))
                self.assertEqual(proc.returncode, measure_vm.EXIT_INVALID_INPUT, name)
                self.assertIn("negative", proc.stderr.lower())

    def test_rejects_cpu_percent_over_100(self) -> None:
        with tempfile.TemporaryDirectory(prefix="cyberdeck-measure-cpu-") as tmp:
            path = _write_json(
                Path(tmp) / "cpu.json",
                _make_run_payload(metrics={"cpu_idle_percent": 100.1}),
            )
            with self.assertRaisesRegex(measure_vm.MeasurementValidationError, "100"):
                measure_vm.aggregate_runs([path])

    def test_rejects_nan_and_infinity_and_overflow(self) -> None:
        with tempfile.TemporaryDirectory(prefix="cyberdeck-measure-nan-") as tmp:
            tmp_dir = Path(tmp)
            for token in ("NaN", "Infinity", "-Infinity", "1e9999"):
                raw = (
                    '{"schema_version": 1, "environment": {'
                    '"qemu_accel": "tcg", "ram_mb": 2048, "vcpus": 2, '
                    '"host_os": "SYNTHETIC_UNIT_TEST", "build_id": "b1"}, '
                    f'"metrics": {{"boot_time_seconds": {token}}}}}'
                )
                path = tmp_dir / f"bad_{token}.json"
                path.write_text(raw, encoding="utf-8", newline="\n")
                proc = _run_cli("--runs", str(path))
                self.assertEqual(proc.returncode, measure_vm.EXIT_INVALID_INPUT, token)

    def test_rejects_booleans_posing_as_numbers(self) -> None:
        with tempfile.TemporaryDirectory(prefix="cyberdeck-measure-bool-") as tmp:
            tmp_dir = Path(tmp)
            for metric_name in ("console_ram_mb", "rootfs_size_bytes"):
                path = _write_json(
                    tmp_dir / f"bool_{metric_name}.json",
                    _make_run_payload(metrics={metric_name: True}),
                )
                with self.assertRaisesRegex(measure_vm.MeasurementValidationError, "boolean"):
                    measure_vm.aggregate_runs([path])

            payload = _make_run_payload()
            payload["environment"]["ram_mb"] = True
            ram_path = _write_json(tmp_dir / "bool_ram.json", payload)
            with self.assertRaises(measure_vm.MeasurementValidationError):
                measure_vm.aggregate_runs([ram_path])

            payload_v = _make_run_payload()
            payload_v["schema_version"] = True
            ver_path = _write_json(tmp_dir / "bool_ver.json", payload_v)
            with self.assertRaises(measure_vm.MeasurementValidationError):
                measure_vm.aggregate_runs([ver_path])

    def test_rejects_float_for_rootfs_size_bytes(self) -> None:
        with tempfile.TemporaryDirectory(prefix="cyberdeck-measure-rfs-") as tmp:
            path = _write_json(
                Path(tmp) / "rfs.json",
                _make_run_payload(metrics={"rootfs_size_bytes": 1024.5}),
            )
            with self.assertRaisesRegex(measure_vm.MeasurementValidationError, "integer"):
                measure_vm.aggregate_runs([path])

    def test_rejects_duplicate_json_keys(self) -> None:
        with tempfile.TemporaryDirectory(prefix="cyberdeck-measure-dup-") as tmp:
            path = Path(tmp) / "dup.json"
            path.write_text(
                '{"schema_version": 1, "environment": {'
                '"qemu_accel": "tcg", "ram_mb": 2048, "vcpus": 2, '
                '"host_os": "SYNTHETIC_UNIT_TEST", "build_id": "b1"}, '
                '"metrics": {"console_ram_mb": 100, "console_ram_mb": 120}}',
                encoding="utf-8",
                newline="\n",
            )
            proc = _run_cli("--runs", str(path))
            self.assertEqual(proc.returncode, measure_vm.EXIT_INVALID_INPUT)
            self.assertIn("duplicate", proc.stderr.lower())

    def test_rejects_unknown_metric_and_duplicate_run_file(self) -> None:
        with tempfile.TemporaryDirectory(prefix="cyberdeck-measure-unk-") as tmp:
            tmp_dir = Path(tmp)
            bad = _write_json(
                tmp_dir / "bad.json",
                _make_run_payload(metrics={"console_ram": 100}),
            )
            with self.assertRaisesRegex(measure_vm.MeasurementValidationError, "unknown metric"):
                measure_vm.aggregate_runs([bad])

            good = _write_json(tmp_dir / "good.json", _make_run_payload())
            with self.assertRaisesRegex(measure_vm.MeasurementValidationError, "Duplicate run-record"):
                measure_vm.aggregate_runs([good, good])

    def test_rejects_path_traversal_cli(self) -> None:
        proc_run = _run_cli("--runs", "../secret.json")
        self.assertEqual(proc_run.returncode, measure_vm.EXIT_INVALID_INPUT)
        self.assertIn("traversal", proc_run.stderr.lower())

        with tempfile.TemporaryDirectory(prefix="cyberdeck-measure-trav-") as tmp:
            good = _write_json(Path(tmp) / "good.json", _make_run_payload())
            proc_out = _run_cli("--runs", str(good), "--out", str(Path(tmp) / "sub" / ".." / "out.json"))
            self.assertEqual(proc_out.returncode, measure_vm.EXIT_INVALID_INPUT)
            self.assertIn("traversal", proc_out.stderr.lower())


class TestMeasureVmCliAndArtifactDir(unittest.TestCase):
    def test_cli_out_with_spaces_and_strict_goals_flag(self) -> None:
        with tempfile.TemporaryDirectory(prefix="cyberdeck measure spaces ") as tmp:
            spaced_dir = Path(tmp) / "run inputs"
            spaced_dir.mkdir()
            run_file = _write_json(
                spaced_dir / "run 1.json",
                _make_run_payload(
                    metrics={
                        "console_ram_mb": 215.0,  # Exceeds informational 200 MB goal
                        "gui_idle_ram_mb": None,
                        "shell_rss_mb": 72.0,
                    }
                ),
            )
            out_file = Path(tmp) / "report dir" / "phase 09 report.json"

            # Default (--strict-goals off): EXCEEDS_GOAL exits 0 (informational only).
            proc_default = _run_cli("--runs", str(run_file), "--out", str(out_file))
            self.assertEqual(proc_default.returncode, measure_vm.EXIT_OK, proc_default.stderr)
            self.assertTrue(out_file.is_file())
            raw_bytes = out_file.read_bytes()
            self.assertNotIn(b"\r\n", raw_bytes)
            report = json.loads(raw_bytes.decode("utf-8"))
            self.assertEqual(report["goals"]["console_ram_mb"]["goal_status"], "EXCEEDS_GOAL")
            self.assertEqual(report["goals"]["gui_idle_ram_mb"]["goal_status"], "NOT_MEASURED")
            self.assertEqual(report["goals"]["shell_rss_mb"]["goal_status"], "WITHIN_GOAL")

            # --strict-goals on: EXCEEDS_GOAL exits 1.
            proc_strict = _run_cli(
                "--runs", str(run_file), "--out", str(out_file), "--strict-goals"
            )
            self.assertEqual(proc_strict.returncode, measure_vm.EXIT_GOAL_EXCEEDED)

    def test_cli_stdout_json_and_artifact_dir_sizes(self) -> None:
        with tempfile.TemporaryDirectory(prefix="cyberdeck-measure-art-") as tmp:
            tmp_dir = Path(tmp)
            artifact_dir = tmp_dir / "bundle"
            artifact_dir.mkdir()
            (artifact_dir / "kernel").write_bytes(b"k" * 128)
            (artifact_dir / "initramfs").write_bytes(b"i" * 256)
            (artifact_dir / "rootfs.ext4").write_bytes(b"r" * 1024)
            _write_json(artifact_dir / "manifest.json", {"build_id": "build-art-01"})

            run_file = _write_json(
                tmp_dir / "run.json",
                _make_run_payload(
                    build_id="build-art-01",
                    metrics={"rootfs_size_bytes": 2048},
                ),
            )
            proc = _run_cli("--runs", str(run_file), "--artifact-dir", str(artifact_dir))
            self.assertEqual(proc.returncode, measure_vm.EXIT_OK, proc.stderr)
            report = json.loads(proc.stdout)
            self.assertEqual(report["artifact_sizes"]["rootfs_size_bytes"], 1024)
            self.assertEqual(report["artifact_sizes"]["files"]["kernel"], 128)
            self.assertEqual(report["artifact_sizes"]["manifest_build_id"], "build-art-01")
            # Run-record metric is preserved separately and discrepancy is flagged.
            self.assertEqual(report["metrics"]["rootfs_size_bytes"]["median"], 2048)
            self.assertTrue(any("differs" in w for w in report["warnings"]))

            # Mismatched manifest build_id inside artifact_dir is rejected.
            bad_run = _write_json(
                tmp_dir / "bad_run.json",
                _make_run_payload(build_id="build-other-99"),
            )
            proc_bad = _run_cli("--runs", str(bad_run), "--artifact-dir", str(artifact_dir))
            self.assertEqual(proc_bad.returncode, measure_vm.EXIT_INVALID_INPUT)
            self.assertIn("build_id", proc_bad.stderr)

    def test_cli_missing_runs_flag_exits_nonzero(self) -> None:
        proc = _run_cli()
        self.assertNotEqual(proc.returncode, 0)

    def test_scripts_use_lf_endings(self) -> None:
        self.assertNotIn(b"\r\n", SCRIPT_PATH.read_bytes())
        self.assertNotIn(b"\r\n", Path(__file__).read_bytes())


if __name__ == "__main__":
    unittest.main()
