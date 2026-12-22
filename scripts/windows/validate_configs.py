#!/usr/bin/env python3
"""Validate CyberDeck OS STATE.json and config/targets/*.toml files."""

from __future__ import annotations

import argparse
import datetime
import json
import pathlib
import re
import sys
import tomllib
from typing import Any

VALID_PHASE_STATES = {
    "NOT_STARTED",
    "IN_PROGRESS",
    "PASS",
    "FAIL",
    "BLOCKED",
    "NOT_APPLICABLE",
}

VALID_TEST_RESULTS = {
    "PASS",
    "FAIL",
    "SKIP",
    "BLOCKED",
    "NOT_APPLICABLE",
}

EXPECTED_TARGETS: dict[str, dict[str, Any]] = {
    "virtual-x86_64": {
        "architecture": "x86_64",
        "debian_arch": "amd64",
        "gnu_triple": "x86_64-linux-gnu",
        "kernel_strategy": "generic",
        "physical_hardware_target": False,
        "allow_flash": False,
    },
    "tablet-tbx304l": {
        "architecture": "aarch64",
        "debian_arch": "arm64",
        "gnu_triple": "aarch64-linux-gnu",
        "kernel_strategy": "custom",
        "physical_hardware_target": True,
        "allow_flash": False,
    },
    "virtual-aarch64": {
        "architecture": "aarch64",
        "debian_arch": "arm64",
        "gnu_triple": "aarch64-linux-gnu",
        "kernel_strategy": "generic",
        "physical_hardware_target": False,
        "allow_flash": False,
    },
}

REQUIRED_TARGET_FILES = ("virtual-x86_64", "tablet-tbx304l")

PLACEHOLDER_STRINGS = {"tbd", "todo", "latest", "placeholder", "unknown", "changeme", "xxx"}

HEX_COMMIT_RE = re.compile(r"^[0-9a-fA-F]{7,40}$")
PHASE_KEY_RE = re.compile(r"^(0[0-9]|1[0-5])(\.[0-9]+[A-Z]?)?$")


def is_safe_relative_path(value: str) -> bool:
    if not value or value.startswith(("/", "\\")):
        return False
    if re.match(r"^[A-Za-z]:", value):
        return False
    parts = pathlib.PurePosixPath(value.replace("\\", "/")).parts
    return ".." not in parts


def parse_utc_timestamp(value: Any) -> bool:
    if not isinstance(value, str) or not value:
        return False
    candidate = value[:-1] + "+00:00" if value.endswith("Z") else value
    try:
        parsed = datetime.datetime.fromisoformat(candidate)
    except ValueError:
        return False
    return parsed.tzinfo is not None


def validate_state(state_path: pathlib.Path) -> tuple[list[str], dict[str, Any] | None]:
    errors: list[str] = []
    if not state_path.is_file():
        return [f"Missing state file: {state_path}"], None

    try:
        data = json.loads(state_path.read_text(encoding="utf-8-sig"))
    except (OSError, json.JSONDecodeError) as exc:
        return [f"Invalid JSON in {state_path}: {exc}"], None

    if not isinstance(data, dict):
        return [f"{state_path}: root must be a JSON object"], None

    if data.get("schema_version") != 1 or isinstance(data.get("schema_version"), bool):
        errors.append("STATE.json: schema_version must be integer 1")
    if data.get("project") != "cyberdeck-os":
        errors.append("STATE.json: project must be 'cyberdeck-os'")

    active_phase = data.get("active_phase")
    if not isinstance(active_phase, str) or not PHASE_KEY_RE.match(active_phase):
        errors.append(
            "STATE.json: active_phase must be a phase string ('00'..'15', optional sub-phase like '09.5A')"
        )

    phases = data.get("phases")
    if not isinstance(phases, dict):
        errors.append("STATE.json: phases must be an object")
    else:
        for key, entry in phases.items():
            if not PHASE_KEY_RE.match(str(key)):
                errors.append(f"STATE.json: invalid phase key '{key}'")
            if not isinstance(entry, dict):
                errors.append(f"STATE.json: phase '{key}' must be an object")
                continue
            status = entry.get("status")
            if status not in VALID_PHASE_STATES:
                errors.append(
                    f"STATE.json: phase '{key}' has invalid status '{status}'"
                )
            if "updated_at" in entry and not parse_utc_timestamp(entry["updated_at"]):
                errors.append(
                    f"STATE.json: phase '{key}' updated_at must be ISO-8601 with timezone"
                )
            if "report_path" in entry and entry["report_path"] is not None:
                rp = entry["report_path"]
                if not isinstance(rp, str) or not is_safe_relative_path(rp):
                    errors.append(
                        f"STATE.json: phase '{key}' report_path must be a safe relative path"
                    )
            if "changed_paths" in entry:
                cp = entry["changed_paths"]
                if not isinstance(cp, list) or not all(
                    isinstance(p, str) and is_safe_relative_path(p) for p in cp
                ):
                    errors.append(
                        f"STATE.json: phase '{key}' changed_paths must be safe relative path strings"
                    )
            if "tests" in entry:
                tests = entry["tests"]
                if not isinstance(tests, list):
                    errors.append(f"STATE.json: phase '{key}' tests must be an array")
                else:
                    required_test_keys = {
                        "name",
                        "command",
                        "environment",
                        "exit_code",
                        "timestamp",
                        "log_path",
                        "result",
                    }
                    for idx, test in enumerate(tests):
                        if not isinstance(test, dict):
                            errors.append(
                                f"STATE.json: phase '{key}' tests[{idx}] must be an object"
                            )
                            continue
                        missing = sorted(required_test_keys - set(test.keys()))
                        if missing:
                            errors.append(
                                f"STATE.json: phase '{key}' tests[{idx}] missing keys: {', '.join(missing)}"
                            )
                        if "timestamp" in test and not parse_utc_timestamp(test["timestamp"]):
                            errors.append(
                                f"STATE.json: phase '{key}' tests[{idx}] timestamp must be ISO-8601 with timezone"
                            )
                        if "result" in test:
                            res_val = test["result"]
                            if not isinstance(res_val, str) or res_val not in VALID_TEST_RESULTS:
                                errors.append(
                                    f"STATE.json: phase '{key}' tests[{idx}] result '{res_val}' must be one of {sorted(VALID_TEST_RESULTS)}"
                                )
                        if "log_path" in test and test["log_path"] is not None:
                            lp_val = test["log_path"]
                            if not isinstance(lp_val, str) or not is_safe_relative_path(lp_val):
                                errors.append(
                                    f"STATE.json: phase '{key}' tests[{idx}] log_path must be null or a safe relative path"
                                )

    targets = data.get("targets")
    if not isinstance(targets, dict):
        errors.append("STATE.json: targets must be an object")
    else:
        for req_target in REQUIRED_TARGET_FILES:
            if req_target not in targets:
                errors.append(f"STATE.json: missing required target '{req_target}'")
        for target_id, tstate in targets.items():
            if target_id not in EXPECTED_TARGETS:
                errors.append(f"STATE.json: unknown target '{target_id}'")
                continue
            if not isinstance(tstate, dict):
                errors.append(f"STATE.json: target '{target_id}' must be an object")
                continue
            for field in ("build", "boot", "gui"):
                if tstate.get(field) not in VALID_PHASE_STATES:
                    errors.append(
                        f"STATE.json: target '{target_id}'.{field} has invalid state '{tstate.get(field)}'"
                    )

    if not isinstance(data.get("blockers"), list):
        errors.append("STATE.json: blockers must be an array")

    last_commit = data.get("last_verified_commit")
    if last_commit is not None and (
        not isinstance(last_commit, str) or not HEX_COMMIT_RE.match(last_commit)
    ):
        errors.append("STATE.json: last_verified_commit must be null or a git hex hash")

    return errors, data


def check_no_placeholder(value: Any, label: str, errors: list[str]) -> None:
    if isinstance(value, str):
        if value.strip().lower() in PLACEHOLDER_STRINGS or value.strip() == "":
            errors.append(f"{label}: placeholder or empty value '{value}' is not allowed")


def validate_targets(targets_dir: pathlib.Path) -> tuple[list[str], list[dict[str, Any]]]:
    errors: list[str] = []
    summaries: list[dict[str, Any]] = []

    if not targets_dir.is_dir():
        return [f"Missing targets directory: {targets_dir}"], summaries

    toml_files = sorted(targets_dir.glob("*.toml"))
    if not toml_files:
        return [f"No target TOML files found in {targets_dir}"], summaries

    seen_ids: set[str] = set()
    for path in toml_files:
        label = path.name
        try:
            with path.open("rb") as fh:
                cfg = tomllib.load(fh)
        except (OSError, tomllib.TOMLDecodeError) as exc:
            errors.append(f"{label}: failed to parse TOML: {exc}")
            continue

        if cfg.get("schema_version") != 1 or isinstance(cfg.get("schema_version"), bool):
            errors.append(f"{label}: schema_version must be integer 1")

        target_id = cfg.get("target_id")
        if not isinstance(target_id, str) or not target_id:
            errors.append(f"{label}: missing target_id")
            continue

        if target_id != path.stem:
            errors.append(
                f"{label}: target_id '{target_id}' must match filename stem '{path.stem}'"
            )

        if target_id in seen_ids:
            errors.append(f"{label}: duplicate target_id '{target_id}'")
            continue
        seen_ids.add(target_id)

        spec = EXPECTED_TARGETS.get(target_id)
        if spec is None:
            errors.append(f"{label}: unknown target_id '{target_id}'")
            continue

        for key in ("architecture", "debian_arch", "gnu_triple"):
            actual = cfg.get(key)
            expected = spec[key]
            if actual != expected:
                errors.append(
                    f"{label}: target '{target_id}' {key}='{actual}' does not match required '{expected}'"
                )

        os_cfg = cfg.get("os")
        if not isinstance(os_cfg, dict):
            errors.append(f"{label}: missing [os] table")
        else:
            expected_os = {
                "distribution": "debian",
                "release": "13",
                "suite": "trixie",
                "profile": "minimal",
                "libc": "glibc",
                "package_manager": "apt",
                "userspace": "gnu",
                "init_system": "systemd",
                "device_manager": "udev",
            }
            for k, v in expected_os.items():
                if os_cfg.get(k) != v:
                    errors.append(
                        f"{label}: os.{k}='{os_cfg.get(k)}' does not match required '{v}'"
                    )
            ipc = os_cfg.get("ipc")
            if not isinstance(ipc, list) or "dbus" not in ipc:
                errors.append(f"{label}: os.ipc must be a list containing 'dbus'")
            if "package_versions" in os_cfg:
                pv = os_cfg["package_versions"]
                if isinstance(pv, dict):
                    for pk, val in pv.items():
                        check_no_placeholder(val, f"{label}: os.package_versions.{pk}", errors)
                else:
                    errors.append(f"{label}: os.package_versions must be a table if set")

        kernel_cfg = cfg.get("kernel")
        if not isinstance(kernel_cfg, dict):
            errors.append(f"{label}: missing [kernel] table")
        else:
            actual_strategy = kernel_cfg.get("strategy")
            if actual_strategy != spec["kernel_strategy"]:
                errors.append(
                    f"{label}: kernel.strategy='{actual_strategy}' does not match required '{spec['kernel_strategy']}'"
                )
            for opt_key in ("version", "package_version", "commit", "dtb_path"):
                if opt_key in kernel_cfg:
                    check_no_placeholder(kernel_cfg[opt_key], f"{label}: kernel.{opt_key}", errors)

        boot_cfg = cfg.get("boot")
        if not isinstance(boot_cfg, dict):
            errors.append(f"{label}: missing [boot] table")
        else:
            if not isinstance(boot_cfg.get("method"), str) or not boot_cfg["method"]:
                errors.append(f"{label}: boot.method must be a non-empty string")
            if target_id == "tablet-tbx304l" and boot_cfg.get("method") == "qemu-direct-linux":
                errors.append(
                    f"{label}: tablet target must never use qemu-direct-linux boot method"
                )
            for opt_key in ("page_size", "partition_size", "cmdline", "header_version"):
                if opt_key in boot_cfg:
                    check_no_placeholder(boot_cfg[opt_key], f"{label}: boot.{opt_key}", errors)

        stack_cfg = cfg.get("planned_stack")
        if not isinstance(stack_cfg, dict):
            errors.append(f"{label}: missing [planned_stack] table")
        else:
            expected_stack = {
                "services_language": "rust",
                "shell": "rust-slint",
                "compositor": "cage",
                "display_server": "wayland",
                "media": "pipewire",
            }
            for k, v in expected_stack.items():
                if stack_cfg.get(k) != v:
                    errors.append(
                        f"{label}: planned_stack.{k}='{stack_cfg.get(k)}' does not match required '{v}'"
                    )

        safety_cfg = cfg.get("safety")
        if not isinstance(safety_cfg, dict):
            errors.append(f"{label}: missing [safety] table")
        else:
            if safety_cfg.get("physical_hardware_target") is not spec["physical_hardware_target"]:
                errors.append(
                    f"{label}: safety.physical_hardware_target must be {spec['physical_hardware_target']}"
                )
            if safety_cfg.get("allow_flash") is not spec["allow_flash"]:
                errors.append(
                    f"{label}: safety.allow_flash must be {spec['allow_flash']}"
                )

        summaries.append(
            {
                "target_id": target_id,
                "architecture": cfg.get("architecture"),
                "debian_arch": cfg.get("debian_arch"),
                "gnu_triple": cfg.get("gnu_triple"),
                "kernel_strategy": kernel_cfg.get("strategy") if isinstance(kernel_cfg, dict) else None,
                "boot_method": boot_cfg.get("method") if isinstance(boot_cfg, dict) else None,
            }
        )

    for req in REQUIRED_TARGET_FILES:
        if req not in seen_ids:
            errors.append(f"Missing required target config: {req}.toml")

    return errors, summaries


def main() -> int:
    parser = argparse.ArgumentParser(description="Validate CyberDeck OS state and target configs.")
    parser.add_argument("--state", required=True, help="Path to STATE.json")
    parser.add_argument("--targets-dir", required=True, help="Path to config/targets directory")
    parser.add_argument("--json", action="store_true", help="Print JSON output to stdout")
    args = parser.parse_args()

    state_errors, state_data = validate_state(pathlib.Path(args.state))
    target_errors, target_summaries = validate_targets(pathlib.Path(args.targets_dir))
    all_errors = state_errors + target_errors

    result = {
        "ok": len(all_errors) == 0,
        "errors": all_errors,
        "state": state_data,
        "targets": target_summaries,
    }

    if args.json:
        print(json.dumps(result, indent=2))
    else:
        if all_errors:
            for err in all_errors:
                print(f"ERROR: {err}", file=sys.stderr)
        else:
            print("Validation OK: STATE.json and target configs are valid.")

    return 0 if result["ok"] else 1


if __name__ == "__main__":
    raise SystemExit(main())
