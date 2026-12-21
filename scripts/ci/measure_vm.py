#!/usr/bin/env python3
"""CyberDeck OS Phase 09 offline VM measurement aggregator.

Stdlib-only (Python 3.11+). Reads one or more JSON run-record files produced by
real future QEMU VM runs (plus optional artifact directory sizes), verifies
required environment metadata and single-build consistency, computes exact
count/min/median/max statistics, and compares RAM metrics against the
playbook's informational optimization goals.

Strict honesty rules:
  - Missing or null metrics in all runs stay JSON null (never 0 or fake values).
  - Optimization goals (console_ram_mb < 200, gui_idle_ram_mb < 350,
    shell_rss_mb < 80) are informational only, NOT pass/fail release gates
    unless the caller explicitly passes --strict-goals.
  - Rejects empty inputs, negative values, out-of-range percentages, NaN/Inf,
    numeric overflow, booleans posing as numbers, duplicate JSON keys, path
    traversal, symlinks, missing required metadata, and mixed build_id or
    environment values with an explicit nonzero exit code.

Expected run-record JSON schema (schema_version = 1):
{
  "schema_version": 1,
  "run_id": "optional-string",
  "timestamp_utc": "optional-iso-8601-string",
  "data_origin": "optional-string (e.g. VM_RUN or SYNTHETIC_UNIT_TEST)",
  "notes": "optional-string",
  "environment": {
    "qemu_accel": "tcg | kvm | whpx",
    "ram_mb": 2048,
    "vcpus": 2,
    "host_os": "Linux 6.12 x86_64",
    "build_id": "build-20261221-01"
  },
  "metrics": {
    "boot_time_seconds": 12.4,
    "console_ram_mb": 148.5,
    "gui_idle_ram_mb": null,
    "shell_rss_mb": null,
    "cpu_idle_percent": 1.2,
    "app_startup_seconds": null,
    "rootfs_size_bytes": 536870912
  }
}
"""

from __future__ import annotations

import argparse
from dataclasses import dataclass
from datetime import datetime, timezone
from decimal import Decimal
import hashlib
import json
import math
import os
from pathlib import Path, PurePosixPath, PureWindowsPath
import re
import sys
import tempfile
from typing import Any, Callable, Sequence

SCHEMA_VERSION = 1

EXIT_OK = 0
EXIT_GOAL_EXCEEDED = 1
EXIT_INVALID_INPUT = 2
EXIT_IO_ERROR = 3

GOAL_WITHIN = "WITHIN_GOAL"
GOAL_EXCEEDS = "EXCEEDS_GOAL"
GOAL_NOT_MEASURED = "NOT_MEASURED"
GOALS_POLICY = "INFORMATIONAL_OPTIMIZATION_GOALS_NOT_RELEASE_GATES"

MEASUREMENT_STATUS_MEASURED = "MEASURED"
MEASUREMENT_STATUS_NONE = "NO_METRICS_MEASURED"

ALLOWED_ACCELS: frozenset[str] = frozenset({"tcg", "kvm", "whpx"})
REQUIRED_ENV_FIELDS: tuple[str, ...] = (
    "qemu_accel",
    "ram_mb",
    "vcpus",
    "host_os",
    "build_id",
)
OPTIONAL_ENV_FIELDS: tuple[str, ...] = (
    "target",
    "profile",
    "qemu_version",
    "kernel_version",
)
ALLOWED_ENV_FIELDS: frozenset[str] = frozenset(REQUIRED_ENV_FIELDS + OPTIONAL_ENV_FIELDS)

ALLOWED_TOP_LEVEL_FIELDS: frozenset[str] = frozenset(
    {
        "schema_version",
        "environment",
        "metrics",
        "run_id",
        "timestamp_utc",
        "data_origin",
        "notes",
    }
)

FLOAT_METRICS: tuple[str, ...] = (
    "boot_time_seconds",
    "console_ram_mb",
    "gui_idle_ram_mb",
    "shell_rss_mb",
    "cpu_idle_percent",
    "app_startup_seconds",
)
INT_METRICS: tuple[str, ...] = ("rootfs_size_bytes",)
ALL_METRICS: tuple[str, ...] = FLOAT_METRICS + INT_METRICS
ALLOWED_METRICS: frozenset[str] = frozenset(ALL_METRICS)

PERCENT_METRICS: frozenset[str] = frozenset({"cpu_idle_percent"})

# Informational optimization goals from CYBERDECK_PLAYBOOK.md Phase 09.
OPTIMIZATION_GOALS: tuple[tuple[str, int, str], ...] = (
    ("console_ram_mb", 200, "MB"),
    ("gui_idle_ram_mb", 350, "MB"),
    ("shell_rss_mb", 80, "MB"),
)

MAX_RUN_FILE_BYTES = 16 * 1024 * 1024
MAX_MANIFEST_FILE_BYTES = 4 * 1024 * 1024
HASH_CHUNK_BYTES = 1024 * 1024

_BUILD_ID_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$")
_SAFE_OPTIONAL_ID_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._:/+-]{0,127}$")

Number = int | Decimal


class MeasurementValidationError(ValueError):
    """Raised when any run record, artifact directory, or input path is invalid."""


@dataclass(frozen=True)
class RunEnvironment:
    qemu_accel: str
    ram_mb: int
    vcpus: int
    host_os: str
    build_id: str
    target: str | None = None
    profile: str | None = None
    qemu_version: str | None = None
    kernel_version: str | None = None

    def to_dict(self) -> dict[str, Any]:
        return {
            "qemu_accel": self.qemu_accel,
            "ram_mb": self.ram_mb,
            "vcpus": self.vcpus,
            "host_os": self.host_os,
            "build_id": self.build_id,
            "target": self.target,
            "profile": self.profile,
            "qemu_version": self.qemu_version,
            "kernel_version": self.kernel_version,
        }


@dataclass(frozen=True)
class RunRecord:
    source_name: str
    source_sha256: str
    environment: RunEnvironment
    metrics: dict[str, Number | None]
    run_id: str | None = None
    timestamp_utc: str | None = None
    data_origin: str | None = None
    notes: str | None = None


def utc_now_iso() -> str:
    return datetime.now(timezone.utc).isoformat().replace("+00:00", "Z")


def sha256_file(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as handle:
        while True:
            chunk = handle.read(HASH_CHUNK_BYTES)
            if not chunk:
                break
            digest.update(chunk)
    return digest.hexdigest()


def _is_strict_int(value: Any) -> bool:
    return isinstance(value, int) and not isinstance(value, bool)


def _has_control_chars(text: str) -> bool:
    return any(ord(ch) < 32 or ord(ch) == 127 for ch in text)


def _reject_duplicate_json_keys(context: str) -> Callable[[list[tuple[str, Any]]], dict[str, Any]]:
    def _hook(pairs: list[tuple[str, Any]]) -> dict[str, Any]:
        obj: dict[str, Any] = {}
        for key, value in pairs:
            if key in obj:
                raise MeasurementValidationError(f"{context}: duplicate JSON key {key!r}")
            obj[key] = value
        return obj

    return _hook


def _reject_json_constant(token: str) -> Any:
    raise MeasurementValidationError(f"Non-standard JSON numeric constant rejected: {token!r}")


def _validate_cli_path(raw: str, context: str) -> Path:
    if not isinstance(raw, str) or not raw.strip():
        raise MeasurementValidationError(f"{context}: path must be a non-empty string")
    if _has_control_chars(raw):
        raise MeasurementValidationError(f"{context}: path contains control characters")
    # Split on both POSIX and Windows separators to catch traversal cross-platform.
    segments = re.split(r"[/\\]", raw)
    if ".." in segments:
        raise MeasurementValidationError(f"{context}: path traversal ('..') rejected: {raw!r}")
    return Path(raw)


def _validate_safe_entry_name(name: str, context: str) -> str:
    if not name:
        raise MeasurementValidationError(f"{context}: empty filename rejected")
    if name != name.strip():
        raise MeasurementValidationError(
            f"{context}: filename has leading/trailing whitespace: {name!r}"
        )
    if _has_control_chars(name):
        raise MeasurementValidationError(
            f"{context}: filename contains control characters: {name!r}"
        )
    if "/" in name or "\\" in name or name in (".", "..") or ":" in name:
        raise MeasurementValidationError(f"{context}: unsafe filename rejected: {name!r}")
    posix = PurePosixPath(name)
    win = PureWindowsPath(name)
    if posix.is_absolute() or win.is_absolute() or win.drive or win.root:
        raise MeasurementValidationError(f"{context}: absolute filename rejected: {name!r}")
    return name


def _validate_non_empty_str(value: Any, field_name: str, context: str) -> str:
    if not isinstance(value, str):
        raise MeasurementValidationError(f"{context}: field {field_name!r} must be a string")
    if not value.strip():
        raise MeasurementValidationError(f"{context}: field {field_name!r} must not be empty")
    if value != value.strip():
        raise MeasurementValidationError(
            f"{context}: field {field_name!r} must not have leading/trailing whitespace"
        )
    if _has_control_chars(value):
        raise MeasurementValidationError(
            f"{context}: field {field_name!r} contains control characters"
        )
    return value


def _validate_optional_str(value: Any, field_name: str, context: str) -> str | None:
    if value is None:
        return None
    return _validate_non_empty_str(value, field_name, context)


def _validate_build_id(value: Any, context: str) -> str:
    build_id = _validate_non_empty_str(value, "environment.build_id", context)
    if "<" in build_id or ">" in build_id:
        raise MeasurementValidationError(
            f"{context}: environment.build_id appears to contain a placeholder: {build_id!r}"
        )
    if not _BUILD_ID_RE.match(build_id):
        raise MeasurementValidationError(
            f"{context}: invalid environment.build_id format: {build_id!r}"
        )
    return build_id


def _load_json_strict(path: Path, *, max_bytes: int, context: str) -> Any:
    if path.is_symlink():
        raise MeasurementValidationError(f"{context}: symlinks are not permitted: {path.name!r}")
    if not path.exists():
        raise MeasurementValidationError(f"{context}: file does not exist: {path}")
    if not path.is_file():
        raise MeasurementValidationError(f"{context}: path is not a regular file: {path}")

    size = path.stat().st_size
    if size == 0:
        raise MeasurementValidationError(f"{context}: JSON file is empty")
    if size > max_bytes:
        raise MeasurementValidationError(
            f"{context}: JSON file exceeds maximum size of {max_bytes} bytes ({size} bytes)"
        )

    try:
        raw_text = path.read_text(encoding="utf-8", errors="strict")
    except (OSError, UnicodeDecodeError) as exc:
        raise MeasurementValidationError(f"{context}: failed to read UTF-8 text: {exc}") from exc

    try:
        return json.loads(
            raw_text,
            parse_float=Decimal,
            parse_constant=_reject_json_constant,
            object_pairs_hook=_reject_duplicate_json_keys(context),
        )
    except MeasurementValidationError:
        raise
    except (json.JSONDecodeError, ValueError, ArithmeticError) as exc:
        raise MeasurementValidationError(f"{context}: malformed JSON: {exc}") from exc


def _validate_metric_value(name: str, value: Any, context: str) -> Number | None:
    if value is None:
        return None
    if isinstance(value, bool):
        raise MeasurementValidationError(
            f"{context}: metric {name!r} must be a number or null, not boolean"
        )
    if name in INT_METRICS:
        if not _is_strict_int(value):
            raise MeasurementValidationError(
                f"{context}: metric {name!r} must be a non-negative integer or null"
            )
        if value < 0:
            raise MeasurementValidationError(
                f"{context}: metric {name!r} must not be negative (got {value})"
            )
        return value

    if isinstance(value, int):
        dec = Decimal(value)
    elif isinstance(value, Decimal):
        dec = value
    else:
        raise MeasurementValidationError(
            f"{context}: metric {name!r} must be a finite non-negative number or null"
        )

    if not dec.is_finite():
        raise MeasurementValidationError(f"{context}: metric {name!r} must be finite")
    if dec < 0:
        raise MeasurementValidationError(
            f"{context}: metric {name!r} must not be negative (got {dec})"
        )
    # Reject exponents that overflow IEEE-754 float when serialized back to JSON.
    try:
        as_float = float(dec)
    except OverflowError as exc:
        raise MeasurementValidationError(
            f"{context}: metric {name!r} overflows finite float range"
        ) from exc
    if not math.isfinite(as_float):
        raise MeasurementValidationError(
            f"{context}: metric {name!r} overflows finite float range"
        )
    if name in PERCENT_METRICS and dec > 100:
        raise MeasurementValidationError(
            f"{context}: metric {name!r} must be within [0, 100] (got {dec})"
        )
    return value if isinstance(value, int) else dec


def _parse_environment(raw_env: Any, context: str) -> RunEnvironment:
    if not isinstance(raw_env, dict):
        raise MeasurementValidationError(f"{context}: 'environment' must be a JSON object")

    unknown = sorted(set(raw_env) - ALLOWED_ENV_FIELDS)
    if unknown:
        raise MeasurementValidationError(
            f"{context}: unknown field(s) in 'environment': {', '.join(unknown)}"
        )

    missing = [field for field in REQUIRED_ENV_FIELDS if field not in raw_env or raw_env[field] is None]
    if missing:
        raise MeasurementValidationError(
            f"{context}: missing required environment metadata: {', '.join(missing)}"
        )

    qemu_accel = _validate_non_empty_str(raw_env["qemu_accel"], "environment.qemu_accel", context)
    if qemu_accel not in ALLOWED_ACCELS:
        raise MeasurementValidationError(
            f"{context}: unsupported environment.qemu_accel {qemu_accel!r} "
            f"(allowed: {', '.join(sorted(ALLOWED_ACCELS))})"
        )

    ram_mb = raw_env["ram_mb"]
    if not _is_strict_int(ram_mb) or ram_mb <= 0:
        raise MeasurementValidationError(
            f"{context}: environment.ram_mb must be a positive integer (got {ram_mb!r})"
        )

    vcpus = raw_env["vcpus"]
    if not _is_strict_int(vcpus) or vcpus <= 0:
        raise MeasurementValidationError(
            f"{context}: environment.vcpus must be a positive integer (got {vcpus!r})"
        )

    host_os = _validate_non_empty_str(raw_env["host_os"], "environment.host_os", context)
    build_id = _validate_build_id(raw_env["build_id"], context)

    target = _validate_optional_str(raw_env.get("target"), "environment.target", context)
    profile = _validate_optional_str(raw_env.get("profile"), "environment.profile", context)
    qemu_version = _validate_optional_str(
        raw_env.get("qemu_version"), "environment.qemu_version", context
    )
    kernel_version = _validate_optional_str(
        raw_env.get("kernel_version"), "environment.kernel_version", context
    )

    return RunEnvironment(
        qemu_accel=qemu_accel,
        ram_mb=ram_mb,
        vcpus=vcpus,
        host_os=host_os,
        build_id=build_id,
        target=target,
        profile=profile,
        qemu_version=qemu_version,
        kernel_version=kernel_version,
    )


def _parse_metrics(raw_metrics: Any, context: str) -> dict[str, Number | None]:
    if not isinstance(raw_metrics, dict):
        raise MeasurementValidationError(f"{context}: 'metrics' must be a JSON object")

    unknown = sorted(set(raw_metrics) - ALLOWED_METRICS)
    if unknown:
        raise MeasurementValidationError(
            f"{context}: unknown metric field(s) in 'metrics': {', '.join(unknown)}"
        )

    parsed: dict[str, Number | None] = {}
    for name in ALL_METRICS:
        if name in raw_metrics:
            parsed[name] = _validate_metric_value(name, raw_metrics[name], context)
        else:
            parsed[name] = None
    return parsed


def load_run_record(path: Path) -> RunRecord:
    """Load and strictly validate a single JSON VM run-record file."""
    context = path.name or str(path)
    data = _load_json_strict(path, max_bytes=MAX_RUN_FILE_BYTES, context=context)
    if not isinstance(data, dict):
        raise MeasurementValidationError(f"{context}: root JSON value must be an object")

    unknown_top = sorted(set(data) - ALLOWED_TOP_LEVEL_FIELDS)
    if unknown_top:
        raise MeasurementValidationError(
            f"{context}: unknown top-level field(s): {', '.join(unknown_top)}"
        )

    schema_version = data.get("schema_version")
    if not _is_strict_int(schema_version) or schema_version != SCHEMA_VERSION:
        raise MeasurementValidationError(
            f"{context}: unsupported schema_version {schema_version!r} (expected {SCHEMA_VERSION})"
        )

    if "environment" not in data:
        raise MeasurementValidationError(f"{context}: missing required 'environment' object")
    if "metrics" not in data:
        raise MeasurementValidationError(f"{context}: missing required 'metrics' object")

    environment = _parse_environment(data["environment"], context)
    metrics = _parse_metrics(data["metrics"], context)

    run_id = _validate_optional_str(data.get("run_id"), "run_id", context)
    if run_id is not None and not _SAFE_OPTIONAL_ID_RE.match(run_id):
        raise MeasurementValidationError(f"{context}: invalid run_id format: {run_id!r}")
    timestamp_utc = _validate_optional_str(data.get("timestamp_utc"), "timestamp_utc", context)
    data_origin = _validate_optional_str(data.get("data_origin"), "data_origin", context)
    notes = _validate_optional_str(data.get("notes"), "notes", context)

    return RunRecord(
        source_name=path.name,
        source_sha256=sha256_file(path),
        environment=environment,
        metrics=metrics,
        run_id=run_id,
        timestamp_utc=timestamp_utc,
        data_origin=data_origin,
        notes=notes,
    )


def _to_decimal(value: Number) -> Decimal:
    return value if isinstance(value, Decimal) else Decimal(value)


def _to_json_number(value: Number) -> int | float:
    if isinstance(value, int):
        return value
    as_float = float(value)
    if not math.isfinite(as_float):
        raise MeasurementValidationError("Computed statistic overflows finite float range")
    return as_float


def _compute_median(sorted_values: Sequence[Number], *, is_int_metric: bool) -> int | float:
    count = len(sorted_values)
    mid = count // 2
    if count % 2 == 1:
        val = sorted_values[mid]
        return val if (is_int_metric and isinstance(val, int)) else _to_json_number(val)

    left = _to_decimal(sorted_values[mid - 1])
    right = _to_decimal(sorted_values[mid])
    avg = (left + right) / Decimal(2)
    if is_int_metric and avg == avg.to_integral_value():
        return int(avg)
    return _to_json_number(avg)


def compute_metric_summary(
    values: Sequence[Number | None], *, is_int_metric: bool
) -> dict[str, int | float] | None:
    """Return exact {count, min, median, max} for present values, or None if all null."""
    present = [v for v in values if v is not None]
    if not present:
        return None
    sorted_vals = sorted(present, key=_to_decimal)
    min_val = sorted_vals[0]
    max_val = sorted_vals[-1]
    return {
        "count": len(sorted_vals),
        "min": min_val if (is_int_metric and isinstance(min_val, int)) else _to_json_number(min_val),
        "median": _compute_median(sorted_vals, is_int_metric=is_int_metric),
        "max": max_val if (is_int_metric and isinstance(max_val, int)) else _to_json_number(max_val),
    }


def evaluate_goals(
    metric_summaries: dict[str, dict[str, int | float] | None],
) -> dict[str, dict[str, Any]]:
    """Compare measured medians against informational playbook optimization goals."""
    goals: dict[str, dict[str, Any]] = {}
    for metric_name, threshold, unit in OPTIMIZATION_GOALS:
        summary = metric_summaries.get(metric_name)
        if summary is None:
            goals[metric_name] = {
                "operator": "<",
                "threshold": threshold,
                "unit": unit,
                "statistic": "median",
                "measured_value": None,
                "goal_status": GOAL_NOT_MEASURED,
                "informational_only": True,
                "release_gate": False,
            }
            continue
        median_val = summary["median"]
        median_dec = Decimal(str(median_val))
        status = GOAL_WITHIN if median_dec < Decimal(threshold) else GOAL_EXCEEDS
        goals[metric_name] = {
            "operator": "<",
            "threshold": threshold,
            "unit": unit,
            "statistic": "median",
            "measured_value": median_val,
            "goal_status": status,
            "informational_only": True,
            "release_gate": False,
        }
    return goals


def inspect_artifact_sizes(
    artifact_dir: Path, *, expected_build_id: str
) -> dict[str, Any]:
    """Measure regular file byte sizes in an artifact directory safely."""
    if artifact_dir.is_symlink():
        raise MeasurementValidationError(
            f"Artifact directory symlink rejected: {artifact_dir.name!r}"
        )
    if not artifact_dir.exists():
        raise MeasurementValidationError(f"Artifact directory does not exist: {artifact_dir}")
    if not artifact_dir.is_dir():
        raise MeasurementValidationError(f"Artifact path is not a directory: {artifact_dir}")

    resolved_root = artifact_dir.resolve()
    files: dict[str, int] = {}
    seen_lower: set[str] = set()
    total_bytes = 0
    manifest_build_id: str | None = None

    for entry in sorted(artifact_dir.iterdir(), key=lambda p: p.name):
        name = _validate_safe_entry_name(entry.name, "artifact_dir")
        lower = name.lower()
        if lower in seen_lower:
            raise MeasurementValidationError(
                f"artifact_dir: case-colliding filename rejected: {name!r}"
            )
        seen_lower.add(lower)
        if entry.is_symlink():
            raise MeasurementValidationError(
                f"artifact_dir: symlink entry rejected: {name!r}"
            )
        if not entry.is_file():
            raise MeasurementValidationError(
                f"artifact_dir: non-file entry rejected: {name!r}"
            )
        if entry.resolve().parent != resolved_root:
            raise MeasurementValidationError(
                f"artifact_dir: entry escapes artifact directory: {name!r}"
            )
        size = entry.stat().st_size
        files[name] = size
        total_bytes += size

        if name == "manifest.json":
            manifest = _load_json_strict(
                entry,
                max_bytes=MAX_MANIFEST_FILE_BYTES,
                context="artifact_dir/manifest.json",
            )
            if not isinstance(manifest, dict):
                raise MeasurementValidationError(
                    "artifact_dir/manifest.json: root JSON value must be an object"
                )
            if "build_id" in manifest:
                manifest_build_id = _validate_build_id(
                    manifest["build_id"], "artifact_dir/manifest.json"
                )
                if manifest_build_id != expected_build_id:
                    raise MeasurementValidationError(
                        f"artifact_dir manifest.json build_id {manifest_build_id!r} "
                        f"does not match run records build_id {expected_build_id!r}"
                    )

    if not files:
        raise MeasurementValidationError("artifact_dir: directory contains no files")

    return {
        "artifact_dir_name": artifact_dir.name,
        "source": "artifact_dir_stat",
        "manifest_build_id": manifest_build_id,
        "file_count": len(files),
        "files": files,
        "rootfs_size_bytes": files.get("rootfs.ext4"),
        "total_bytes": total_bytes,
    }


def _check_environment_consistency(records: Sequence[RunRecord]) -> RunEnvironment:
    baseline = records[0].environment
    for rec in records[1:]:
        env = rec.environment
        if env.build_id != baseline.build_id:
            raise MeasurementValidationError(
                f"Mixed build_id values rejected: {baseline.build_id!r} "
                f"({records[0].source_name}) vs {env.build_id!r} ({rec.source_name})"
            )
        if env != baseline:
            diffs: list[str] = []
            for field in REQUIRED_ENV_FIELDS + OPTIONAL_ENV_FIELDS:
                base_val = getattr(baseline, field)
                cur_val = getattr(env, field)
                if base_val != cur_val:
                    diffs.append(f"{field}: {base_val!r} vs {cur_val!r}")
            raise MeasurementValidationError(
                f"Mixed environment metadata rejected between {records[0].source_name} "
                f"and {rec.source_name}: {'; '.join(diffs)}"
            )
    return baseline


def aggregate_runs(
    run_paths: Sequence[Path],
    *,
    artifact_dir: Path | None = None,
) -> dict[str, Any]:
    """Validate and aggregate one or more run-record JSON files into a report dict."""
    if not run_paths:
        raise MeasurementValidationError("At least one run-record JSON file is required")

    resolved_seen: set[Path] = set()
    records: list[RunRecord] = []
    for path in run_paths:
        if path.is_symlink():
            raise MeasurementValidationError(f"{path.name!r}: symlinks are not permitted")
        if not path.exists():
            raise MeasurementValidationError(f"Run-record file does not exist: {path}")
        if not path.is_file():
            raise MeasurementValidationError(f"Run-record path is not a regular file: {path}")
        resolved = path.resolve()
        if resolved in resolved_seen:
            raise MeasurementValidationError(
                f"Duplicate run-record file input rejected: {path.name!r}"
            )
        resolved_seen.add(resolved)
        records.append(load_run_record(path))

    common_env = _check_environment_consistency(records)

    artifact_sizes: dict[str, Any] | None = None
    if artifact_dir is not None:
        artifact_sizes = inspect_artifact_sizes(
            artifact_dir, expected_build_id=common_env.build_id
        )

    metric_summaries: dict[str, dict[str, int | float] | None] = {}
    for metric_name in ALL_METRICS:
        values = [rec.metrics[metric_name] for rec in records]
        metric_summaries[metric_name] = compute_metric_summary(
            values, is_int_metric=(metric_name in INT_METRICS)
        )

    goals = evaluate_goals(metric_summaries)
    any_measured = any(summary is not None for summary in metric_summaries.values())
    measurement_status = MEASUREMENT_STATUS_MEASURED if any_measured else MEASUREMENT_STATUS_NONE

    origins = sorted({rec.data_origin for rec in records if rec.data_origin is not None})
    contains_synthetic = any("SYNTHETIC" in origin.upper() for origin in origins)

    warnings: list[str] = []
    if contains_synthetic:
        warnings.append(
            "Input contains data marked synthetic; report must not be cited as real VM telemetry."
        )
    if (
        artifact_sizes is not None
        and artifact_sizes["rootfs_size_bytes"] is not None
        and metric_summaries["rootfs_size_bytes"] is not None
    ):
        stat_size = artifact_sizes["rootfs_size_bytes"]
        run_median = metric_summaries["rootfs_size_bytes"]["median"]
        if stat_size != run_median:
            warnings.append(
                f"artifact_dir rootfs.ext4 size ({stat_size} bytes) differs from "
                f"run-record rootfs_size_bytes median ({run_median} bytes)."
            )

    return {
        "schema_version": SCHEMA_VERSION,
        "generated_at_utc": utc_now_iso(),
        "measurement_status": measurement_status,
        "run_count": len(records),
        "run_files": [
            {
                "file": rec.source_name,
                "sha256": rec.source_sha256,
                "run_id": rec.run_id,
                "timestamp_utc": rec.timestamp_utc,
                "data_origin": rec.data_origin,
            }
            for rec in records
        ],
        "environment": common_env.to_dict(),
        "metrics": metric_summaries,
        "goals_policy": GOALS_POLICY,
        "goals": goals,
        "artifact_sizes": artifact_sizes,
        "data_origins": origins,
        "contains_synthetic_data": contains_synthetic,
        "warnings": warnings,
    }


def _atomic_write_utf8_lf(path: Path, content: str) -> None:
    if path.is_symlink():
        raise MeasurementValidationError(f"--out target must not be a symlink: {path.name!r}")
    if path.exists() and path.is_dir():
        raise MeasurementValidationError(f"--out target is a directory: {path}")
    path.parent.mkdir(parents=True, exist_ok=True)
    fd, tmp_name = tempfile.mkstemp(
        prefix=".measure-vm-",
        suffix=".tmp",
        dir=str(path.parent),
    )
    tmp_path = Path(tmp_name)
    try:
        with os.fdopen(fd, "w", encoding="utf-8", newline="\n") as handle:
            handle.write(content)
        os.replace(tmp_path, path)
    except Exception:
        try:
            tmp_path.unlink(missing_ok=True)
        except OSError:
            pass
        raise


def _has_exceeded_goal(report: dict[str, Any]) -> bool:
    return any(
        goal["goal_status"] == GOAL_EXCEEDS for goal in report["goals"].values()
    )


def _parse_args(argv: Sequence[str] | None) -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        description=(
            "Aggregate CyberDeck OS Phase 09 JSON VM run records into exact "
            "min/median/max statistics and informational optimization goal statuses."
        ),
        epilog=(
            "Goal comparisons are informational only by default (exit 0 even if "
            "EXCEEDS_GOAL or NOT_MEASURED). Pass --strict-goals to exit 1 when a "
            "measured optimization goal has goal_status EXCEEDS_GOAL."
        ),
    )
    parser.add_argument(
        "--runs",
        nargs="+",
        required=True,
        help="One or more JSON run-record file paths.",
    )
    parser.add_argument(
        "--artifact-dir",
        default=None,
        help="Optional artifact directory to inspect for file byte sizes.",
    )
    parser.add_argument(
        "--out",
        default=None,
        help="Optional output JSON report path (writes JSON to stdout when omitted).",
    )
    parser.add_argument(
        "--strict-goals",
        action="store_true",
        help="Exit with code 1 if any measured goal metric has goal_status EXCEEDS_GOAL.",
    )
    return parser.parse_args(argv)


def main(argv: Sequence[str] | None = None) -> int:
    args = _parse_args(argv)
    try:
        run_paths = [_validate_cli_path(raw, "--runs") for raw in args.runs]
        artifact_path = (
            _validate_cli_path(args.artifact_dir, "--artifact-dir")
            if args.artifact_dir is not None
            else None
        )
        out_path = _validate_cli_path(args.out, "--out") if args.out is not None else None
        report = aggregate_runs(run_paths, artifact_dir=artifact_path)
    except MeasurementValidationError as exc:
        print(f"ERROR: {exc}", file=sys.stderr)
        return EXIT_INVALID_INPUT

    serialized = json.dumps(report, indent=2, allow_nan=False) + "\n"
    if out_path is not None:
        try:
            _atomic_write_utf8_lf(out_path, serialized)
        except MeasurementValidationError as exc:
            print(f"ERROR: {exc}", file=sys.stderr)
            return EXIT_INVALID_INPUT
        except OSError as exc:
            print(f"ERROR: failed to write --out {out_path}: {exc}", file=sys.stderr)
            return EXIT_IO_ERROR

        print(
            f"Wrote measurement report for build_id={report['environment']['build_id']} "
            f"({report['run_count']} run(s), status={report['measurement_status']}) -> {out_path}"
        )
        for metric_name, goal in report["goals"].items():
            print(
                f"  goal {metric_name}: {goal['goal_status']} "
                f"(median={goal['measured_value']}, target < {goal['threshold']} {goal['unit']}, informational)"
            )
    else:
        print(serialized, end="")

    if args.strict_goals and _has_exceeded_goal(report):
        return EXIT_GOAL_EXCEEDED
    return EXIT_OK


if __name__ == "__main__":
    raise SystemExit(main())
