#!/usr/bin/env python3
"""Unit tests for CyberDeck OS Phase 06 app descriptors and settings validator."""

from __future__ import annotations

import importlib.util
import json
import os
import pathlib
import re
import shutil
import subprocess
import sys
import tempfile
import tomllib
import unittest
from unittest import mock

REPO_ROOT = pathlib.Path(__file__).resolve().parents[3]
VALIDATOR_PATH = REPO_ROOT / "scripts" / "windows" / "validate_app_configs.py"
APPS_DIR = REPO_ROOT / "config" / "apps"
SETTINGS_EXAMPLE = REPO_ROOT / "config" / "settings.example.toml"
FIXTURES_DIR = pathlib.Path(__file__).resolve().parent


def _load_validator():
    spec = importlib.util.spec_from_file_location("validate_app_configs", VALIDATOR_PATH)
    assert spec is not None and spec.loader is not None
    module = importlib.util.module_from_spec(spec)
    sys.modules["validate_app_configs"] = module
    spec.loader.exec_module(module)
    return module


VAC = _load_validator()


def _base_descriptor(**overrides):
    data = {
        "schema_version": 1,
        "id": "sample-app",
        "name": "Sample App",
        "exec_path": "/usr/bin/sample",
        "args": [],
        "categories": ["utility"],
        "architectures": ["x86_64", "aarch64"],
    }
    data.update(overrides)
    return data


def _base_settings_text() -> str:
    return SETTINGS_EXAMPLE.read_text(encoding="utf-8")


class TestBaselineRepositoryFiles(unittest.TestCase):
    def test_app_schema_json_is_valid(self) -> None:
        schema = json.loads((APPS_DIR / "schema.json").read_text(encoding="utf-8"))
        self.assertEqual(schema["properties"]["schema_version"]["const"], 1)
        self.assertIs(schema["additionalProperties"], False)

    def test_settings_schema_json_is_valid(self) -> None:
        schema = json.loads((REPO_ROOT / "config" / "settings.schema.json").read_text(encoding="utf-8"))
        self.assertEqual(schema["properties"]["schema_version"]["const"], 1)
        self.assertIs(schema["additionalProperties"], False)

    def test_baseline_app_descriptors_validate(self) -> None:
        errors, apps = VAC.validate_descriptors_dir(APPS_DIR)
        self.assertEqual(errors, [])
        ids = {app["id"] for app in apps}
        self.assertEqual(ids, {"terminal", "files", "settings", "network", "gaming"})
        for app in apps:
            self.assertEqual(app["availability"]["status"], "candidate_unverified")
            self.assertIs(app["availability"]["run_as_root"], False)
            self.assertIsInstance(app["args"], list)

    def test_settings_example_validates_and_has_no_hardcoded_home(self) -> None:
        raw_text = _base_settings_text()
        self.assertNotIn("/home/cyber", raw_text)
        errors, parsed = VAC.validate_settings_file(SETTINGS_EXAMPLE)
        self.assertEqual(errors, [])
        assert parsed is not None
        self.assertEqual(parsed["schema_version"], 1)
        self.assertIs(parsed["launcher"]["allow_shell_strings"], False)
        self.assertIs(parsed["power"]["require_confirmation"], True)


class TestDescriptorFixturesAndNegatives(unittest.TestCase):
    def test_valid_terminal_fixture(self) -> None:
        errors, parsed = VAC.validate_descriptor_file(FIXTURES_DIR / "valid_terminal.toml")
        self.assertEqual(errors, [])
        assert parsed is not None
        self.assertEqual(parsed["id"], "fixture-terminal")

    def test_duplicate_id_rejected(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = pathlib.Path(tmp)
            shutil.copy2(FIXTURES_DIR / "dup_id_a.toml", tmp_path / "dup_id_a.toml")
            shutil.copy2(FIXTURES_DIR / "dup_id_b.toml", tmp_path / "dup_id_b.toml")
            errors, _ = VAC.validate_descriptors_dir(tmp_path)
            self.assertTrue(any("duplicate application id 'dup-app'" in e for e in errors), errors)

    def test_shell_injection_fixture_rejected(self) -> None:
        errors, _ = VAC.validate_descriptor_file(FIXTURES_DIR / "shell_injection.toml")
        self.assertTrue(any("forbidden key 'command'" in e for e in errors), errors)

    def test_missing_command_path_on_disk_rejected(self) -> None:
        errors, _ = VAC.validate_descriptor_file(
            FIXTURES_DIR / "missing_command_path.toml",
            check_exec_exists=True,
        )
        self.assertTrue(any("does not exist" in e for e in errors), errors)

    def test_missing_exec_path_field_rejected(self) -> None:
        data = _base_descriptor()
        del data["exec_path"]
        errors = VAC.validate_descriptor_data(data, "missing_exec_field")
        self.assertTrue(any("missing required key" in e and "exec_path" in e for e in errors), errors)

    def test_corrupted_toml_rejected(self) -> None:
        errors, _ = VAC.validate_descriptor_file(FIXTURES_DIR / "corrupted.toml")
        self.assertTrue(any("failed to parse TOML" in e for e in errors), errors)

    def test_bad_architecture_fixture_rejected(self) -> None:
        errors, _ = VAC.validate_descriptor_file(FIXTURES_DIR / "bad_architecture.toml")
        self.assertTrue(any("invalid architecture tag 'mips64'" in e for e in errors), errors)

    def test_target_arch_mismatch_rejected(self) -> None:
        errors, _ = VAC.validate_descriptor_file(
            FIXTURES_DIR / "dup_id_a.toml",
            target_arch="aarch64",
        )
        self.assertTrue(any("incompatible with target_arch 'aarch64'" in e for e in errors), errors)

    def test_relative_and_traversal_exec_paths_rejected(self) -> None:
        for bad in ("usr/bin/foot", "../bin/foot", "/usr/bin/../bin/foot", "/usr/bin/./foot", "/usr/bin/foot bar", "/"):
            with self.subTest(bad=bad):
                errors = VAC.validate_descriptor_data(_base_descriptor(exec_path=bad), "rel")
                self.assertTrue(any("exec_path" in e for e in errors), errors)

    def test_non_string_and_nul_args_rejected(self) -> None:
        for bad_args in ([123], [True], [["nested"]], ["ok", "bad\x00arg"], "--single-string"):
            with self.subTest(bad_args=bad_args):
                errors = VAC.validate_descriptor_data(_base_descriptor(args=bad_args), "args")
                self.assertTrue(any("args" in e for e in errors), errors)

    def test_shell_interpreter_dash_c_rejected(self) -> None:
        for interp in ("/bin/sh", "/usr/bin/bash"):
            for flag in ("-c", "-lc", "-xc"):
                with self.subTest(interp=interp, flag=flag):
                    errors = VAC.validate_descriptor_data(
                        _base_descriptor(exec_path=interp, args=[flag, "echo nope"]),
                        "sh_c",
                    )
                    self.assertTrue(any("shell command-string execution" in e for e in errors), errors)

    def test_invalid_schema_versions_rejected(self) -> None:
        for bad_ver in (0, 2, True, "1"):
            with self.subTest(bad_ver=bad_ver):
                errors = VAC.validate_descriptor_data(_base_descriptor(schema_version=bad_ver), "sv")
                self.assertTrue(any("schema_version" in e for e in errors), errors)

    def test_run_as_root_true_rejected(self) -> None:
        errors = VAC.validate_descriptor_data(
            _base_descriptor(
                availability={
                    "status": "candidate_unverified",
                    "verification_required": "test",
                    "run_as_root": True,
                }
            ),
            "root",
        )
        self.assertTrue(any("run_as_root" in e for e in errors), errors)

    def test_benign_metacharacters_kept_literal(self) -> None:
        errors, parsed = VAC.validate_descriptor_file(FIXTURES_DIR / "benign_metachars.toml")
        self.assertEqual(errors, [])
        assert parsed is not None
        demo = VAC.demonstrate_literal_arg_safety(parsed)
        self.assertIs(demo["shell_used"], False)
        self.assertIs(demo["execution_performed"], False)
        self.assertEqual(demo["argv"][0], "/usr/bin/foot")
        self.assertEqual(demo["argv"][1], "--title")
        self.assertEqual(demo["argv"][2], "notes; $(echo literal) && | `safe` 'quoted'")
        self.assertEqual(demo["literal_metachar_arg_indices"], [1])
        self.assertTrue(all(t == "str" for t in demo["arg_types"]))


class TestSettingsValidationAndAtomicWrite(unittest.TestCase):
    def test_invalid_range_settings_fixture_rejected(self) -> None:
        errors, _ = VAC.validate_settings_file(FIXTURES_DIR / "invalid_range_settings.toml")
        self.assertTrue(any("scale_percent" in e for e in errors), errors)
        self.assertTrue(any("brightness_percent" in e for e in errors), errors)
        self.assertTrue(any("screen_timeout_seconds" in e for e in errors), errors)
        self.assertTrue(any("hidden_poll_interval_ms" in e for e in errors), errors)
        self.assertTrue(any("max_restart_attempts" in e for e in errors), errors)
        self.assertTrue(any("max_log_files" in e for e in errors), errors)

    def test_corrupted_settings_toml_rejected(self) -> None:
        errors, _ = VAC.validate_settings_file(FIXTURES_DIR / "corrupted.toml")
        self.assertTrue(any("failed to parse settings TOML" in e for e in errors), errors)

    def test_hardcoded_home_and_sensitive_values_rejected(self) -> None:
        bad_home = _base_settings_text().replace('apps_system_dir = "/etc/cyberdeck/apps.d"', 'apps_system_dir = "/home/exampleuser/apps"')
        self.assertTrue(
            any("/home/<user>" in e for e in VAC.validate_settings_data(tomllib.loads(bad_home), "home"))
        )

        # Build synthetic address strings at runtime so no literal IP/MAC sits in repo source.
        fake_ip = ".".join(["192", "0", "2", "1"])
        fake_mac = ":".join(["02", "00", "00", "00", "00", "01"])
        bad_data = tomllib.loads(_base_settings_text())
        bad_data["network"]["ssid"] = "synthetic-test-network"
        bad_data["paths"]["projects_subdir"] = fake_ip
        bad_data["paths"]["games_subdir"] = fake_mac
        errors = VAC.validate_settings_data(bad_data, "sensitive")
        self.assertTrue(any("forbidden key 'network.ssid'" in e for e in errors), errors)
        self.assertTrue(any("IP address" in e for e in errors), errors)
        self.assertTrue(any("MAC address" in e for e in errors), errors)

    def test_allow_shell_strings_true_and_unconfirmed_power_rejected(self) -> None:
        bad_data = tomllib.loads(_base_settings_text())
        bad_data["launcher"]["allow_shell_strings"] = True
        bad_data["power"]["require_confirmation"] = False
        errors = VAC.validate_settings_data(bad_data, "unsafe")
        self.assertTrue(any("allow_shell_strings" in e for e in errors), errors)
        self.assertTrue(any("require_confirmation" in e for e in errors), errors)

    def test_atomic_write_succeeds_and_preserves_prior_on_error(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            target = pathlib.Path(tmp) / "settings.toml"
            original_text = _base_settings_text()
            VAC.atomic_write_settings(target, original_text)
            self.assertEqual(target.read_text(encoding="utf-8"), original_text)

            # Corrupted TOML leaves prior file intact.
            with self.assertRaises(ValueError):
                VAC.atomic_write_settings(target, "schema_version = [broken")
            self.assertEqual(target.read_text(encoding="utf-8"), original_text)

            # Invalid range leaves prior file intact.
            invalid_range_text = (FIXTURES_DIR / "invalid_range_settings.toml").read_text(encoding="utf-8")
            with self.assertRaises(ValueError):
                VAC.atomic_write_settings(target, invalid_range_text)
            self.assertEqual(target.read_text(encoding="utf-8"), original_text)

            # Simulated interruption before os.replace cleans up temp file & preserves prior file.
            updated_text = original_text.replace("brightness_percent = 70", "brightness_percent = 55")
            with self.assertRaises(OSError):
                VAC.atomic_write_settings(
                    target,
                    updated_text,
                    simulate_failure_before_replace=True,
                )
            self.assertEqual(target.read_text(encoding="utf-8"), original_text)
            leftovers = list(pathlib.Path(tmp).glob("*.tmp"))
            self.assertEqual(leftovers, [])

            # Valid atomic update replaces cleanly.
            VAC.atomic_write_settings(target, updated_text)
            self.assertIn("brightness_percent = 55", target.read_text(encoding="utf-8"))

    def test_managed_subpath_traversal_blocked(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            base = pathlib.Path(tmp) / "Games"
            base.mkdir()
            safe = VAC.validate_managed_subpath(base, "retro/demo.rom")
            self.assertTrue(safe.is_relative_to(base.resolve()))
            for bad in ("../secret", "/etc/passwd", "a/../../b", "C:\\Windows\\System32", "a\\b"):
                with self.subTest(bad=bad):
                    with self.assertRaises(ValueError):
                        VAC.validate_managed_subpath(base, bad)

    def test_provider_contracts_are_documented_without_fake_execution(self) -> None:
        contracts = VAC.PROVIDER_CONTRACTS
        self.assertEqual(contracts["runtime_status"], "NOT_EXECUTED_REQUIRES_LINUX_DBUS_VM")
        self.assertEqual(contracts["power"]["service"], "org.freedesktop.login1")
        self.assertEqual(contracts["power"]["interface"], "org.freedesktop.login1.Manager")
        self.assertTrue(len(contracts["network"]["candidate_providers"]) >= 1)

    def test_cyberdeck_shell_view_args_match_cli_contract(self) -> None:
        cli_rs = REPO_ROOT / "crates" / "shell" / "src" / "cli.rs"
        self.assertTrue(cli_rs.is_file(), "Expected crates/shell/src/cli.rs for cross-check")
        cli_text = cli_rs.read_text(encoding="utf-8")
        parsed_views = set(re.findall(r'"(overview|settings|network|files|gaming)"\s*=>\s*Ok\(', cli_text))
        self.assertEqual(parsed_views, set(VAC.VALID_SHELL_VIEWS))

        errors, apps = VAC.validate_descriptors_dir(APPS_DIR)
        self.assertEqual(errors, [])
        by_id = {app["id"]: app for app in apps}
        self.assertEqual(by_id["settings"]["exec_path"], "/usr/bin/cyberdeck-shell")
        self.assertEqual(by_id["settings"]["args"], ["--view", "settings"])
        self.assertEqual(by_id["network"]["exec_path"], "/usr/bin/cyberdeck-shell")
        self.assertEqual(by_id["network"]["args"], ["--view", "network"])
        self.assertEqual(by_id["files"]["exec_path"], "/usr/bin/cyberdeck-shell")
        self.assertEqual(by_id["files"]["args"], ["--view", "files"])

        for valid_args in (
            [],
            ["--view", "overview"],
            ["--view", "settings"],
            ["--view", "network"],
            ["--view=settings"],
            ["--help"],
            ["-h"],
        ):
            with self.subTest(valid_args=valid_args):
                errs = VAC.validate_descriptor_data(
                    _base_descriptor(exec_path="/usr/bin/cyberdeck-shell", args=valid_args),
                    "shell_valid",
                )
                self.assertEqual(errs, [])

        for bad_args in (
            ["--view"],
            ["--view", ""],
            ["--view", "--help"],
            ["--view", "bogus"],
            ["--view="],
            ["--view=bogus"],
            ["--view", "settings", "--view", "network"],
            ["--unknown-flag"],
        ):
            with self.subTest(bad_args=bad_args):
                errs = VAC.validate_descriptor_data(
                    _base_descriptor(exec_path="/usr/bin/cyberdeck-shell", args=bad_args),
                    "shell_invalid",
                )
                self.assertTrue(any("cyberdeck-shell" in e for e in errs), errs)

    def test_atomic_write_preserves_corrupted_existing_settings_on_failure(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            target = pathlib.Path(tmp) / "settings.toml"
            existing_corrupted = "schema_version = [corrupted_existing\n"
            target.write_text(existing_corrupted, encoding="utf-8")

            with self.assertRaises(ValueError):
                VAC.atomic_write_settings(target, "schema_version = [also_broken")
            self.assertEqual(target.read_text(encoding="utf-8"), existing_corrupted)

            invalid_range_text = (FIXTURES_DIR / "invalid_range_settings.toml").read_text(
                encoding="utf-8"
            )
            with self.assertRaises(ValueError):
                VAC.atomic_write_settings(target, invalid_range_text)
            self.assertEqual(target.read_text(encoding="utf-8"), existing_corrupted)

            with self.assertRaises(OSError):
                VAC.atomic_write_settings(
                    target,
                    _base_settings_text(),
                    simulate_failure_before_replace=True,
                )
            self.assertEqual(target.read_text(encoding="utf-8"), existing_corrupted)
            self.assertEqual(list(pathlib.Path(tmp).glob("*.tmp")), [])

    def test_atomic_write_permission_error_preserves_prior_and_cleans_tmp(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            target = pathlib.Path(tmp) / "settings.toml"
            original_text = _base_settings_text()
            VAC.atomic_write_settings(target, original_text)
            updated_text = original_text.replace("brightness_percent = 70", "brightness_percent = 45")

            with mock.patch.object(VAC.os, "replace", side_effect=PermissionError("denied")):
                with self.assertRaises(PermissionError):
                    VAC.atomic_write_settings(target, updated_text)

            self.assertEqual(target.read_text(encoding="utf-8"), original_text)
            self.assertEqual(list(pathlib.Path(tmp).glob("*.tmp")), [])

    def test_managed_subpath_extra_traversal_and_symlink_escape(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            base = root / "Games"
            outside = root / "Outside"
            base.mkdir()
            outside.mkdir()
            target_outside = outside / "secret.bin"
            target_outside.write_text("do-not-read", encoding="utf-8")

            for bad in (
                "",
                ".",
                "./demo.rom",
                "retro/",
                "retro//demo.rom",
                "retro/../secret.bin",
                "\\\\server\\share\\file",
                "retro\x00demo.rom",
                "retro\ndemo.rom",
            ):
                with self.subTest(bad=bad):
                    with self.assertRaises(ValueError):
                        VAC.validate_managed_subpath(base, bad)

            # Deterministic symlink-escape simulation (works on unprivileged Windows).
            orig_resolve = pathlib.Path.resolve

            def fake_resolve(self_path: pathlib.Path, strict: bool = False) -> pathlib.Path:
                if self_path.name == "escape_link":
                    return target_outside.resolve()
                return orig_resolve(self_path, strict=strict)

            with mock.patch.object(pathlib.Path, "resolve", fake_resolve):
                with self.assertRaises(ValueError) as ctx:
                    VAC.validate_managed_subpath(base, "escape_link")
            self.assertIn("escapes base directory", str(ctx.exception))

    def test_managed_subpath_real_symlink_escape(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            base = root / "Games"
            outside = root / "Outside"
            base.mkdir()
            outside.mkdir()
            target_outside = outside / "secret.bin"
            target_outside.write_text("synthetic", encoding="utf-8")
            link = base / "escape_link"
            try:
                os.symlink(target_outside, link)
            except (OSError, NotImplementedError) as exc:
                self.skipTest(f"Host does not allow unprivileged symlink creation: {exc}")

            with self.assertRaises(ValueError) as ctx:
                VAC.validate_managed_subpath(base, "escape_link")
            self.assertIn("escapes base directory", str(ctx.exception))


class TestValidatorCLI(unittest.TestCase):
    def _run_cli(self, *cli_args: str) -> subprocess.CompletedProcess[str]:
        return subprocess.run(
            [sys.executable, str(VALIDATOR_PATH), *cli_args],
            capture_output=True,
            text=True,
            timeout=15,
            check=False,
        )

    def test_cli_validates_repo_baselines(self) -> None:
        proc = self._run_cli(
            "--apps-dir", str(APPS_DIR),
            "--settings", str(SETTINGS_EXAMPLE),
            "--demo-literal-args", str(FIXTURES_DIR / "benign_metachars.toml"),
            "--print-contracts",
            "--json",
        )
        self.assertEqual(proc.returncode, 0, proc.stderr)
        payload = json.loads(proc.stdout)
        self.assertIs(payload["ok"], True)
        self.assertEqual(len(payload["apps"]), 5)
        self.assertIs(payload["literal_arg_demo"]["shell_used"], False)
        self.assertEqual(
            payload["provider_contracts"]["runtime_status"],
            "NOT_EXECUTED_REQUIRES_LINUX_DBUS_VM",
        )

    def test_cli_rejects_missing_binary_when_checked(self) -> None:
        proc = self._run_cli(
            "--demo-literal-args", str(FIXTURES_DIR / "missing_command_path.toml"),
            "--check-exec-exists",
            "--json",
        )
        self.assertEqual(proc.returncode, 1)
        payload = json.loads(proc.stdout)
        self.assertIs(payload["ok"], False)
        self.assertTrue(any("does not exist" in e for e in payload["errors"]))


if __name__ == "__main__":
    unittest.main()
