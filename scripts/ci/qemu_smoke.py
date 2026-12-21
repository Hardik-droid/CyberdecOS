#!/usr/bin/env python3
"""CyberDeck OS Phase 03 QEMU direct-boot verification harness.

Stdlib-only (Python 3.11+). Validates a virtual-x86_64 artifact bundle before
launching qemu-system-x86_64 on a disposable copy or QCOW2 overlay, captures a
bounded serial log, classifies boot outcome from the guest serial stream, and
verifies release payload hashes remain unchanged afterward.

All subprocess invocations use fixed argument lists (never shell=True).
"""

from __future__ import annotations

import argparse
from dataclasses import dataclass
from datetime import datetime, timezone
import hashlib
import io
import json
import os
from pathlib import Path, PurePosixPath, PureWindowsPath
import queue
import re
import shutil
import socket
import subprocess
import sys
import tempfile
import threading
import time
from typing import Any, Callable, Sequence

EXPECTED_SCHEMA_VERSION = 1
EXPECTED_TARGET = "virtual-x86_64"
EXPECTED_ARCHITECTURE = "x86_64"
EXPECTED_DEBIAN_ARCH = "amd64"
EXPECTED_DISTRIBUTION = "debian"
EXPECTED_DEBIAN_RELEASE = "13"
EXPECTED_SUITE = "trixie"
EXPECTED_BOOT_METHOD = "qemu-direct-linux"

REQUIRED_PAYLOAD_FILES: tuple[str, ...] = (
    "kernel",
    "initramfs",
    "rootfs.ext4",
)
REQUIRED_METADATA_FILES: tuple[str, ...] = (
    "manifest.json",
    "SHA256SUMS",
    "boot-instructions.md",
    "build.log",
    "package-manifest.txt",
)
REQUIRED_BUNDLE_FILES: frozenset[str] = frozenset(
    REQUIRED_PAYLOAD_FILES + REQUIRED_METADATA_FILES
)
ALLOWED_OPTIONAL_FILES: frozenset[str] = frozenset({"vm-serial.log"})
ALLOWED_MANIFEST_FILE_ENTRIES: frozenset[str] = frozenset(
    REQUIRED_PAYLOAD_FILES
    + ("boot-instructions.md", "build.log", "package-manifest.txt")
)
ALLOWED_SHA256SUMS_ENTRIES: frozenset[str] = frozenset(
    REQUIRED_PAYLOAD_FILES
    + ("manifest.json", "boot-instructions.md", "build.log", "package-manifest.txt")
)
ALLOWED_ACCELS: frozenset[str] = frozenset({"tcg", "kvm", "whpx"})
ALLOWED_PROFILES: frozenset[str] = frozenset({"console", "desktop"})
ALLOWED_GRAPHICS_DEVICES: frozenset[str] = frozenset({"none", "std", "virtio-vga"})
MARKER_PREFIX_TO_FAIL: dict[str, str] = {
    "CYBERDECK_BOOT_OK": "CYBERDECK_BOOT_FAIL",
    "CYBERDECK_PHASE04_OK": "CYBERDECK_PHASE04_FAIL",
    "CYBERDECK_PHASE05_OK": "CYBERDECK_PHASE05_FAIL",
    "CYBERDECK_PHASE06_OK": "CYBERDECK_PHASE06_FAIL",
}

DEFAULT_TIMEOUT_SECONDS = 180.0
DEFAULT_MEMORY_MB = 2048
DEFAULT_SMP = 2
DEFAULT_ACCEL = "tcg"
DEFAULT_GRAPHICS_DEVICE = "none"
DEFAULT_MARKER_PREFIX = "CYBERDECK_BOOT_OK"
DEFAULT_MAX_LOG_BYTES = 2 * 1024 * 1024
DEFAULT_SMOKE_ARG = "cyberdeck.smoke=1"
DEFAULT_SCREENDUMP_DELAY_SECONDS = 1.0
VIRTIO_VGA_DEVICE_SPEC = "virtio-vga,edid=on,xres=1280,yres=800"
HASH_CHUNK_BYTES = 1024 * 1024
TAIL_WINDOW_BYTES = 8192

EXIT_PASS = 0
EXIT_BOOT_FAILURE = 1
EXIT_BAD_ARTIFACT = 2
EXIT_QEMU_MISSING = 3

STATUS_PASS = "PASS"
STATUS_KERNEL_PANIC = "KERNEL_PANIC"
STATUS_EMERGENCY_SHELL = "EMERGENCY_SHELL"
STATUS_ROOT_MOUNT_FAIL = "ROOT_MOUNT_FAIL"
STATUS_EARLY_EXIT = "EARLY_EXIT"
STATUS_TIMEOUT = "TIMEOUT"
STATUS_BAD_ARTIFACT = "BAD_ARTIFACT"
STATUS_QEMU_NOT_FOUND = "QEMU_NOT_FOUND"

_HEX64_RE = re.compile(r"^[0-9a-f]{64}$")
_BUILD_ID_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$")
_SMOKE_ARG_RE = re.compile(r"^[A-Za-z0-9._=-]{1,128}$")
_SHA256_LINE_RE = re.compile(r"^([0-9a-f]{64}) [ *](.+)$")
_PRINTK_TS = r"\[\s*\d+\.\d+\]"
_INCOMPLETE_PRINTK_TS_RE = re.compile(r"^\[\s*\d*(?:\.\d*)?$")
_MARKER_END = rf"(?:[\r\n\s\x1b]|{_PRINTK_TS})"
_BOOT_OK_RE = re.compile(rf"CYBERDECK_BOOT_OK:([^\r\n\s\x1b]+?)(?=$|{_MARKER_END})")
_BOOT_OK_LIVE_RE = re.compile(rf"CYBERDECK_BOOT_OK:([^\r\n\s\x1b]+?)(?={_MARKER_END})")
_BOOT_FAIL_RE = re.compile(rf"CYBERDECK_BOOT_FAIL:([^\r\n\s\x1b]+?)(?=$|{_MARKER_END})")
_BOOT_FAIL_LIVE_RE = re.compile(rf"CYBERDECK_BOOT_FAIL:([^\r\n\s\x1b]+?)(?={_MARKER_END})")


def _compile_marker_patterns(
    marker_prefix: str,
) -> tuple[re.Pattern[str], re.Pattern[str], re.Pattern[str], re.Pattern[str], str]:
    if marker_prefix not in MARKER_PREFIX_TO_FAIL:
        allowed = ", ".join(sorted(MARKER_PREFIX_TO_FAIL))
        raise ValueError(
            f"Unsupported marker_prefix: {marker_prefix!r} (expected one of: {allowed})"
        )
    fail_prefix = MARKER_PREFIX_TO_FAIL[marker_prefix]
    ok_esc = re.escape(marker_prefix)
    fail_esc = re.escape(fail_prefix)
    ok_re = re.compile(rf"{ok_esc}:([^\r\n\s\x1b]+?)(?=$|{_MARKER_END})")
    ok_live_re = re.compile(rf"{ok_esc}:([^\r\n\s\x1b]+?)(?={_MARKER_END})")
    fail_re = re.compile(rf"{fail_esc}:([^\r\n\s\x1b]+?)(?=$|{_MARKER_END})")
    fail_live_re = re.compile(rf"{fail_esc}:([^\r\n\s\x1b]+?)(?={_MARKER_END})")
    return ok_re, ok_live_re, fail_re, fail_live_re, fail_prefix


def _extract_markers(pattern: re.Pattern[str], text: str, *, stream_eof: bool) -> list[str]:
    found: list[str] = []
    for match in pattern.finditer(text):
        token = match.group(1)
        if not stream_eof and token.endswith("["):
            rest = text[match.end() - 1 :]
            if _INCOMPLETE_PRINTK_TS_RE.match(rest):
                continue
        found.append(token)
    return found

_KERNEL_PANIC_PATTERNS: tuple[re.Pattern[str], ...] = (
    re.compile(r"Kernel panic\s*-\s*not syncing", re.IGNORECASE),
    re.compile(r"---\s*\[\s*end Kernel panic", re.IGNORECASE),
    re.compile(r"Attempted to kill init!", re.IGNORECASE),
    re.compile(r"\bOops:\s*(?:SMP|PREEMPT|[0-9a-fA-F]{4})\b"),
    re.compile(r"\bBUG:\s+unable to handle\b", re.IGNORECASE),
)
_ROOT_MOUNT_FAIL_PATTERNS: tuple[re.Pattern[str], ...] = (
    re.compile(r"VFS:\s*Cannot open root device", re.IGNORECASE),
    re.compile(r"Unable to mount root fs", re.IGNORECASE),
    re.compile(
        r"ALERT!\s*.*\bdoes not exist\.\s*Dropping to a shell", re.IGNORECASE
    ),
    re.compile(r"Failed to mount\s+/sysroot\b", re.IGNORECASE),
    re.compile(r"Timed out waiting for device\s+/dev/", re.IGNORECASE),
    re.compile(r"No root device specified", re.IGNORECASE),
    re.compile(r"EXT4-fs\s*\([^)]*\):\s*mount failed", re.IGNORECASE),
)
_EMERGENCY_SHELL_PATTERNS: tuple[re.Pattern[str], ...] = (
    re.compile(r"You are in emergency mode", re.IGNORECASE),
    re.compile(r"Give root password for maintenance", re.IGNORECASE),
    re.compile(r"Press Enter for maintenance", re.IGNORECASE),
    re.compile(r"Dropping to a shell", re.IGNORECASE),
    re.compile(r"Entering emergency shell", re.IGNORECASE),
    re.compile(r"(?:Reached target|Starting)\s+emergency\.target\b", re.IGNORECASE),
    re.compile(r"^\(initramfs\)\s*$", re.MULTILINE),
    re.compile(r"sh:\s*can't access tty;\s*job control turned off", re.IGNORECASE),
)


class ArtifactValidationError(ValueError):
    """Raised when an artifact bundle fails pre-flight validation."""


@dataclass(frozen=True)
class VerifiedArtifact:
    artifact_dir: Path
    build_id: str
    manifest: dict[str, Any]
    file_hashes: dict[str, str]
    file_sizes: dict[str, int]


@dataclass(frozen=True)
class Classification:
    status: str
    reason: str
    observed_build_id: str | None = None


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


def _reject_duplicate_json_keys(pairs: list[tuple[str, Any]]) -> dict[str, Any]:
    obj: dict[str, Any] = {}
    for key, value in pairs:
        if key in obj:
            raise ArtifactValidationError(f"Duplicate JSON key in manifest.json: {key!r}")
        obj[key] = value
    return obj


def _validate_safe_filename(name: Any, context: str) -> str:
    if not isinstance(name, str) or not name:
        raise ArtifactValidationError(f"{context}: filename must be a non-empty string")
    if name != name.strip():
        raise ArtifactValidationError(f"{context}: filename has leading/trailing whitespace: {name!r}")
    if any(ord(ch) < 32 or ord(ch) == 127 for ch in name):
        raise ArtifactValidationError(f"{context}: filename contains control characters: {name!r}")
    if "/" in name or "\\" in name:
        raise ArtifactValidationError(f"{context}: path separators not allowed: {name!r}")
    if name in (".", ".."):
        raise ArtifactValidationError(f"{context}: path traversal entry rejected: {name!r}")
    posix = PurePosixPath(name)
    win = PureWindowsPath(name)
    if posix.is_absolute() or win.is_absolute() or win.drive or win.root:
        raise ArtifactValidationError(f"{context}: absolute path rejected: {name!r}")
    if ":" in name:
        raise ArtifactValidationError(f"{context}: colon not allowed in bundle filename: {name!r}")
    return name


def _validate_non_placeholder_str(value: Any, field_name: str) -> str:
    if not isinstance(value, str) or not value.strip():
        raise ArtifactValidationError(f"manifest.json field {field_name!r} must be a non-empty string")
    if any(ord(ch) < 32 or ord(ch) == 127 for ch in value):
        raise ArtifactValidationError(f"manifest.json field {field_name!r} contains control characters")
    if "<" in value or ">" in value:
        raise ArtifactValidationError(
            f"manifest.json field {field_name!r} appears to contain a placeholder: {value!r}"
        )
    return value


def parse_sha256sums(sums_path: Path) -> dict[str, str]:
    try:
        raw_text = sums_path.read_text(encoding="utf-8", errors="strict")
    except (OSError, UnicodeDecodeError) as exc:
        raise ArtifactValidationError(f"Unable to read SHA256SUMS as UTF-8: {exc}") from exc

    entries: dict[str, str] = {}
    seen_lower: set[str] = set()
    for line_no, line in enumerate(raw_text.splitlines(), start=1):
        if not line:
            continue
        match = _SHA256_LINE_RE.match(line)
        if not match:
            raise ArtifactValidationError(f"Malformed SHA256SUMS entry at line {line_no}")
        digest, raw_name = match.group(1), match.group(2)
        name = _validate_safe_filename(raw_name, f"SHA256SUMS:{line_no}")
        lower = name.lower()
        if lower in seen_lower:
            raise ArtifactValidationError(f"Duplicate entry in SHA256SUMS: {name!r}")
        if name not in ALLOWED_SHA256SUMS_ENTRIES:
            raise ArtifactValidationError(
                f"Unexpected file listed in SHA256SUMS: {name!r}"
            )
        seen_lower.add(lower)
        entries[name] = digest

    if not entries:
        raise ArtifactValidationError("SHA256SUMS is empty")
    return entries


def _snapshot_directory_files(artifact_dir: Path) -> dict[str, Path]:
    if not artifact_dir.exists():
        raise ArtifactValidationError(f"Artifact directory does not exist: {artifact_dir}")
    if artifact_dir.is_symlink() or not artifact_dir.is_dir():
        raise ArtifactValidationError(f"Artifact path is not a regular directory: {artifact_dir}")

    resolved_root = artifact_dir.resolve()
    files: dict[str, Path] = {}
    seen_lower: set[str] = set()
    for entry in sorted(artifact_dir.iterdir(), key=lambda p: p.name):
        name = _validate_safe_filename(entry.name, "artifact_dir")
        lower = name.lower()
        if lower in seen_lower:
            raise ArtifactValidationError(f"Case-colliding filename in artifact directory: {name!r}")
        seen_lower.add(lower)
        if entry.is_symlink():
            raise ArtifactValidationError(f"Symlinks are not permitted in artifact directory: {name!r}")
        if not entry.is_file():
            raise ArtifactValidationError(
                f"Unexpected non-file entry (directory or special file) in artifact directory: {name!r}"
            )
        if entry.resolve().parent != resolved_root:
            raise ArtifactValidationError(f"Entry escapes artifact directory: {name!r}")
        files[name] = entry
    return files


def verify_artifact_bundle(artifact_dir: Path) -> VerifiedArtifact:
    """Strictly verify a virtual-x86_64 direct-boot artifact bundle.

    Fails closed by raising ArtifactValidationError on any schema, target,
    architecture, path-safety, extra-payload, size, or SHA-256 mismatch.
    """
    resolved_dir = artifact_dir.resolve()
    dir_files = _snapshot_directory_files(resolved_dir)

    missing_required = sorted(REQUIRED_BUNDLE_FILES - set(dir_files))
    if missing_required:
        raise ArtifactValidationError(
            f"Missing required artifact file(s): {', '.join(missing_required)}"
        )

    allowed_on_disk = REQUIRED_BUNDLE_FILES | ALLOWED_OPTIONAL_FILES
    extra_files = sorted(set(dir_files) - allowed_on_disk)
    if extra_files:
        raise ArtifactValidationError(
            f"Unexpected extra file(s) or boot payload(s) in artifact directory: {', '.join(extra_files)}"
        )

    manifest_path = dir_files["manifest.json"]
    try:
        manifest_text = manifest_path.read_text(encoding="utf-8", errors="strict")
        manifest = json.loads(manifest_text, object_pairs_hook=_reject_duplicate_json_keys)
    except ArtifactValidationError:
        raise
    except (OSError, UnicodeDecodeError, json.JSONDecodeError) as exc:
        raise ArtifactValidationError(f"Invalid manifest.json: {exc}") from exc

    if not isinstance(manifest, dict):
        raise ArtifactValidationError("manifest.json root value must be a JSON object")

    schema_version = manifest.get("schema_version")
    if not _is_strict_int(schema_version) or schema_version != EXPECTED_SCHEMA_VERSION:
        raise ArtifactValidationError(
            f"Unsupported manifest schema_version: {schema_version!r} (expected {EXPECTED_SCHEMA_VERSION})"
        )

    expected_eq_fields = (
        ("target", EXPECTED_TARGET),
        ("architecture", EXPECTED_ARCHITECTURE),
        ("debian_arch", EXPECTED_DEBIAN_ARCH),
        ("distribution", EXPECTED_DISTRIBUTION),
        ("debian_release", EXPECTED_DEBIAN_RELEASE),
        ("suite", EXPECTED_SUITE),
        ("boot_method", EXPECTED_BOOT_METHOD),
    )
    for field_name, expected in expected_eq_fields:
        actual = manifest.get(field_name)
        if actual != expected:
            raise ArtifactValidationError(
                f"manifest.json field {field_name!r} mismatch: expected {expected!r}, got {actual!r}"
            )

    build_id = manifest.get("build_id")
    if not isinstance(build_id, str) or not _BUILD_ID_RE.match(build_id):
        raise ArtifactValidationError(f"Invalid manifest.json build_id: {build_id!r}")

    source_lock_sha = manifest.get("source_lock_sha256")
    if (
        not isinstance(source_lock_sha, str)
        or not _HEX64_RE.match(source_lock_sha)
        or len(set(source_lock_sha)) == 1
    ):
        raise ArtifactValidationError(
            f"Invalid manifest.json source_lock_sha256: {source_lock_sha!r}"
        )

    if "profile" in manifest:
        profile = manifest["profile"]
        if not isinstance(profile, str) or profile not in ALLOWED_PROFILES:
            raise ArtifactValidationError(
                f"Unsupported manifest.json field 'profile': {profile!r} "
                f"(expected one of {sorted(ALLOWED_PROFILES)})"
            )

    if "standalone_iso" in manifest:
        if type(manifest["standalone_iso"]) is not bool or manifest["standalone_iso"] is not False:
            raise ArtifactValidationError("manifest.json field 'standalone_iso' must be boolean false")

    _validate_non_placeholder_str(manifest.get("source_commit"), "source_commit")
    _validate_non_placeholder_str(manifest.get("kernel_version"), "kernel_version")

    if "verification" in manifest:
        verification = manifest["verification"]
        if not isinstance(verification, dict):
            raise ArtifactValidationError("manifest.json field 'verification' must be an object")
        hw_boot = verification.get("hardware_boot")
        if hw_boot is not None and hw_boot != "NOT_APPLICABLE":
            raise ArtifactValidationError(
                f"virtual-x86_64 verification.hardware_boot must be 'NOT_APPLICABLE', got {hw_boot!r}"
            )

    raw_files = manifest.get("files")
    if not isinstance(raw_files, list) or not raw_files:
        raise ArtifactValidationError("manifest.json field 'files' must be a non-empty array")

    manifest_entries: dict[str, tuple[int, str]] = {}
    seen_lower: set[str] = set()
    for idx, entry in enumerate(raw_files):
        if not isinstance(entry, dict):
            raise ArtifactValidationError(f"manifest.json files[{idx}] must be an object")
        name = _validate_safe_filename(entry.get("name"), f"manifest.files[{idx}]")
        lower = name.lower()
        if lower in seen_lower:
            raise ArtifactValidationError(f"Duplicate filename in manifest.json files[]: {name!r}")
        if name not in ALLOWED_MANIFEST_FILE_ENTRIES:
            raise ArtifactValidationError(
                f"Unexpected file entry in manifest.json files[]: {name!r}"
            )
        size_bytes = entry.get("size_bytes")
        if not _is_strict_int(size_bytes) or size_bytes <= 0:
            raise ArtifactValidationError(
                f"Invalid size_bytes for {name!r} in manifest.json: {size_bytes!r}"
            )
        digest = entry.get("sha256")
        if not isinstance(digest, str) or not _HEX64_RE.match(digest) or len(set(digest)) == 1:
            raise ArtifactValidationError(
                f"Invalid sha256 for {name!r} in manifest.json: {digest!r}"
            )
        seen_lower.add(lower)
        manifest_entries[name] = (size_bytes, digest)

    missing_manifest_payloads = sorted(set(REQUIRED_PAYLOAD_FILES) - set(manifest_entries))
    if missing_manifest_payloads:
        raise ArtifactValidationError(
            f"manifest.json files[] missing required boot payload(s): {', '.join(missing_manifest_payloads)}"
        )

    sums_entries = parse_sha256sums(dir_files["SHA256SUMS"])
    missing_sums_payloads = sorted(set(REQUIRED_PAYLOAD_FILES) - set(sums_entries))
    if missing_sums_payloads:
        raise ArtifactValidationError(
            f"SHA256SUMS missing required boot payload(s): {', '.join(missing_sums_payloads)}"
        )

    # Cross-check manifest digests against SHA256SUMS wherever both include a file.
    for name, (_expected_size, manifest_sha) in manifest_entries.items():
        if name in sums_entries and sums_entries[name] != manifest_sha:
            raise ArtifactValidationError(
                f"Digest mismatch between manifest.json and SHA256SUMS for {name!r}"
            )

    # Compute actual sizes and digests for every required bundle file (plus manifest.json).
    computed_hashes: dict[str, str] = {}
    computed_sizes: dict[str, int] = {}
    for name in sorted(REQUIRED_BUNDLE_FILES):
        path = dir_files[name]
        size = path.stat().st_size
        computed_sizes[name] = size
        computed_hashes[name] = sha256_file(path)

    for name, (expected_size, expected_sha) in manifest_entries.items():
        actual_size = computed_sizes[name]
        if actual_size != expected_size:
            raise ArtifactValidationError(
                f"Size mismatch for {name!r}: manifest={expected_size}, actual={actual_size}"
            )
        actual_sha = computed_hashes[name]
        if actual_sha != expected_sha:
            raise ArtifactValidationError(
                f"SHA-256 mismatch for {name!r}: manifest={expected_sha}, actual={actual_sha}"
            )

    for name, expected_sha in sums_entries.items():
        actual_sha = computed_hashes[name]
        if actual_sha != expected_sha:
            raise ArtifactValidationError(
                f"SHA-256 mismatch against SHA256SUMS for {name!r}: expected={expected_sha}, actual={actual_sha}"
            )

    return VerifiedArtifact(
        artifact_dir=resolved_dir,
        build_id=build_id,
        manifest=manifest,
        file_hashes=computed_hashes,
        file_sizes=computed_sizes,
    )


def verify_original_integrity(artifact: VerifiedArtifact) -> tuple[bool, list[str]]:
    """Verify none of the original release bundle files changed during the run."""
    errors: list[str] = []
    for name, expected_sha in sorted(artifact.file_hashes.items()):
        path = artifact.artifact_dir / name
        if not path.exists() or path.is_symlink() or not path.is_file():
            errors.append(f"Original file missing or replaced: {name}")
            continue
        actual_size = path.stat().st_size
        expected_size = artifact.file_sizes[name]
        if actual_size != expected_size:
            errors.append(f"Original file size changed for {name}: expected={expected_size}, actual={actual_size}")
            continue
        actual_sha = sha256_file(path)
        if actual_sha != expected_sha:
            errors.append(f"Original file SHA-256 changed for {name}: expected={expected_sha}, actual={actual_sha}")
    return (len(errors) == 0, errors)


def escape_qemu_drive_path(path: Path) -> str:
    text = str(path)
    if "\n" in text or "\r" in text or "\x00" in text:
        raise ValueError(f"Unsafe control character in drive path: {text!r}")
    return text.replace(",", ",,")


def build_qemu_command(
    *,
    qemu_bin: str,
    kernel_path: Path,
    initrd_path: Path,
    drive_path: Path,
    drive_format: str = "raw",
    memory_mb: int = DEFAULT_MEMORY_MB,
    smp: int = DEFAULT_SMP,
    accel: str = DEFAULT_ACCEL,
    smoke_arg: str = DEFAULT_SMOKE_ARG,
    graphics_device: str = DEFAULT_GRAPHICS_DEVICE,
    qmp_arg: str | None = None,
) -> list[str]:
    """Construct a fixed QEMU argument list without invoking a shell."""
    if not qemu_bin or "\x00" in qemu_bin:
        raise ValueError("Invalid QEMU binary path")
    if drive_format not in ("raw", "qcow2"):
        raise ValueError(f"Unsupported drive format: {drive_format!r}")
    if not _is_strict_int(memory_mb) or memory_mb < 256 or memory_mb > 16384:
        raise ValueError(f"memory_mb out of safe range (256..16384): {memory_mb!r}")
    if not _is_strict_int(smp) or smp < 1 or smp > 16:
        raise ValueError(f"smp out of safe range (1..16): {smp!r}")
    if accel not in ALLOWED_ACCELS:
        raise ValueError(f"Unsupported accelerator: {accel!r}")
    if not _SMOKE_ARG_RE.match(smoke_arg):
        raise ValueError(f"Unsafe smoke kernel argument: {smoke_arg!r}")
    if graphics_device not in ALLOWED_GRAPHICS_DEVICES:
        raise ValueError(f"Unsupported graphics_device: {graphics_device!r}")
    if qmp_arg is not None and (not qmp_arg or any(ch in qmp_arg for ch in "\r\n\x00")):
        raise ValueError(f"Unsafe qmp_arg value: {qmp_arg!r}")

    escaped_drive = escape_qemu_drive_path(drive_path)
    cmd = [
        qemu_bin,
        "-machine",
        "q35",
        "-accel",
        accel,
        "-m",
        str(memory_mb),
        "-smp",
        str(smp),
        "-kernel",
        str(kernel_path),
        "-initrd",
        str(initrd_path),
        "-drive",
        f"file={escaped_drive},format={drive_format},if=virtio",
        "-append",
        f"root=/dev/vda rw rootwait console=ttyS0 {smoke_arg}",
    ]
    if graphics_device == "virtio-vga":
        cmd.extend(["-device", VIRTIO_VGA_DEVICE_SPEC])
    elif graphics_device == "std":
        cmd.extend(["-vga", "std"])
    cmd.extend(["-display", "none", "-serial", "stdio"])
    if qmp_arg is not None:
        cmd.extend(["-qmp", qmp_arg])
    cmd.extend(["-monitor", "none", "-nic", "none", "-no-reboot"])
    return cmd


def _match_any(patterns: Sequence[re.Pattern[str]], text: str) -> str | None:
    for pattern in patterns:
        match = pattern.search(text)
        if match:
            return match.group(0)
    return None


def classify_serial_output(
    text: str,
    expected_build_id: str,
    *,
    timed_out: bool = False,
    exit_code: int | None = None,
    stream_eof: bool = True,
    marker_prefix: str = DEFAULT_MARKER_PREFIX,
) -> Classification:
    """Classify captured guest serial text against expected build_id.

    When stream_eof=False (live streaming), OK/FAIL markers must be followed by
    whitespace, newline, ESC, or an exact Linux printk timestamp so chunk-split
    tokens do not trigger false mismatches.
    """
    ok_re_eof, ok_re_live, fail_re_eof, fail_re_live, fail_prefix = _compile_marker_patterns(
        marker_prefix
    )

    panic_hit = _match_any(_KERNEL_PANIC_PATTERNS, text)
    if panic_hit is not None:
        return Classification(STATUS_KERNEL_PANIC, f"Detected kernel panic indicator: {panic_hit!r}")

    root_hit = _match_any(_ROOT_MOUNT_FAIL_PATTERNS, text)
    if root_hit is not None:
        return Classification(STATUS_ROOT_MOUNT_FAIL, f"Detected root mount failure: {root_hit!r}")

    shell_hit = _match_any(_EMERGENCY_SHELL_PATTERNS, text)
    if shell_hit is not None:
        return Classification(STATUS_EMERGENCY_SHELL, f"Detected emergency shell indicator: {shell_hit!r}")

    fail_re = fail_re_eof if stream_eof else fail_re_live
    fail_markers = _extract_markers(fail_re, text, stream_eof=stream_eof)
    if fail_markers:
        return Classification(
            STATUS_EARLY_EXIT,
            f"Guest smoke check reported failure ({fail_prefix}): {fail_markers[0]}",
        )

    ok_re = ok_re_eof if stream_eof else ok_re_live
    markers = _extract_markers(ok_re, text, stream_eof=stream_eof)
    if markers:
        for observed in markers:
            if observed != expected_build_id:
                return Classification(
                    STATUS_BAD_ARTIFACT,
                    f"Mismatched boot marker build_id: expected {expected_build_id!r}, observed {observed!r}",
                    observed_build_id=observed,
                )
        return Classification(
            STATUS_PASS,
            f"Verified guest marker {marker_prefix}:{expected_build_id}",
            observed_build_id=expected_build_id,
        )

    if timed_out:
        return Classification(STATUS_TIMEOUT, f"Timed out before observing {marker_prefix} marker")

    exit_note = f" (exit_code={exit_code})" if exit_code is not None else ""
    return Classification(
        STATUS_EARLY_EXIT,
        f"QEMU exited before emitting {marker_prefix} marker{exit_note}",
    )


def _find_executable(explicit: str | None, candidates: Sequence[str]) -> str | None:
    if explicit:
        path = Path(explicit)
        if path.is_file():
            return str(path.resolve())
        return None
    for name in candidates:
        found = shutil.which(name)
        if found:
            return found
    if os.name == "nt":
        for base in (r"C:\Program Files\qemu", r"C:\Program Files (x86)\qemu", r"D:\qemu"):
            for name in candidates:
                candidate = Path(base) / name
                if candidate.is_file():
                    return str(candidate)
    return None


def _prepare_disposable_inputs(
    artifact: VerifiedArtifact,
    temp_dir: Path,
    *,
    disk_mode: str,
    qemu_img_bin: str | None,
    run_cmd: Callable[..., subprocess.CompletedProcess[Any]] = subprocess.run,
) -> tuple[Path, Path, Path, str]:
    kernel_copy = temp_dir / "kernel"
    initrd_copy = temp_dir / "initramfs"
    shutil.copy2(artifact.artifact_dir / "kernel", kernel_copy)
    shutil.copy2(artifact.artifact_dir / "initramfs", initrd_copy)

    # QEMU 11.2.0 accepts raw -b path with spaces and commas; verify qemu-img errors fail closed.
    original_rootfs = artifact.artifact_dir / "rootfs.ext4"
    effective_mode = disk_mode
    if effective_mode == "auto":
        effective_mode = "overlay" if qemu_img_bin else "copy"

    if effective_mode == "overlay":
        if not qemu_img_bin:
            raise FileNotFoundError("Requested --disk-mode overlay but qemu-img was not found")
        overlay_path = temp_dir / "rootfs-overlay.qcow2"
        cmd = [
            qemu_img_bin,
            "create",
            "-f",
            "qcow2",
            "-F",
            "raw",
            "-b",
            str(original_rootfs),
            str(overlay_path),
        ]
        result = run_cmd(cmd, capture_output=True, text=True, timeout=60, check=False)
        if result.returncode != 0:
            err = (result.stderr or result.stdout or "").strip()
            raise RuntimeError(f"qemu-img overlay creation failed (exit {result.returncode}): {err}")
        return kernel_copy, initrd_copy, overlay_path, "qcow2"

    if effective_mode == "copy":
        rootfs_copy = temp_dir / "rootfs.ext4"
        shutil.copy2(original_rootfs, rootfs_copy)
        return kernel_copy, initrd_copy, rootfs_copy, "raw"

    raise ValueError(f"Unsupported disk_mode: {disk_mode!r}")


def _terminate_process(proc: Any, grace_seconds: float = 5.0) -> None:
    if proc.poll() is not None:
        return
    try:
        proc.terminate()
    except (ProcessLookupError, OSError):
        return
    try:
        proc.wait(timeout=grace_seconds)
        return
    except subprocess.TimeoutExpired:
        pass
    try:
        proc.kill()
    except (ProcessLookupError, OSError):
        return
    try:
        proc.wait(timeout=5.0)
    except (subprocess.TimeoutExpired, OSError):
        pass


def _stream_reader(stream: Any, out_queue: "queue.Queue[bytes | None]") -> None:
    try:
        while True:
            chunk = stream.read(4096)
            if not chunk:
                break
            out_queue.put(chunk)
    except (OSError, ValueError):
        pass
    finally:
        out_queue.put(None)


def _qmp_read_response(sock_file: Any, deadline: float, conn: socket.socket) -> dict[str, Any]:
    while True:
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            raise TimeoutError("Timed out waiting for QMP response")
        conn.settimeout(remaining)
        line = sock_file.readline()
        if not line:
            raise RuntimeError("QMP connection closed unexpectedly")
        msg = json.loads(line.decode("utf-8", errors="strict"))
        if not isinstance(msg, dict):
            raise RuntimeError(f"Unexpected non-object QMP message: {msg!r}")
        if "event" in msg:
            continue
        return msg


class _LocalQmpSession:
    """Local-only QMP transport (Unix socket on POSIX, loopback TCP on Windows)."""

    def __init__(self) -> None:
        self._qmp_dir: str | None = None
        self._sock_path: Path | None = None
        self._server_sock: socket.socket | None = None
        self.qmp_arg: str = ""

    def __enter__(self) -> "_LocalQmpSession":
        if os.name != "nt" and hasattr(socket, "AF_UNIX"):
            self._qmp_dir = tempfile.mkdtemp(prefix="cdqmp-")
            os.chmod(self._qmp_dir, 0o700)
            self._sock_path = Path(self._qmp_dir) / "qmp.sock"
            escaped = escape_qemu_drive_path(self._sock_path)
            self.qmp_arg = f"unix:{escaped},server=on,wait=off"
        else:
            server = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
            try:
                server.bind(("127.0.0.1", 0))
                server.listen(1)
                port = server.getsockname()[1]
            except OSError:
                server.close()
                raise
            self._server_sock = server
            self.qmp_arg = f"tcp:127.0.0.1:{port},server=off"
        return self

    def __exit__(self, exc_type: Any, exc: Any, tb: Any) -> None:
        if self._server_sock is not None:
            try:
                self._server_sock.close()
            except OSError:
                pass
            self._server_sock = None
        if self._qmp_dir is not None:
            shutil.rmtree(self._qmp_dir, ignore_errors=True)
            self._qmp_dir = None

    def capture_screendump(self, output_path: Path, timeout_seconds: float = 5.0) -> str:
        deadline = time.monotonic() + timeout_seconds
        conn: socket.socket | None = None
        try:
            if self._sock_path is not None:
                while True:
                    remaining = deadline - time.monotonic()
                    if remaining <= 0:
                        raise TimeoutError("Timed out connecting to local QMP Unix socket")
                    client = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
                    try:
                        client.settimeout(min(remaining, 0.5))
                        client.connect(str(self._sock_path))
                        conn = client
                        break
                    except OSError:
                        client.close()
                        time.sleep(0.1)
            elif self._server_sock is not None:
                remaining = deadline - time.monotonic()
                if remaining <= 0:
                    raise TimeoutError("Timed out waiting for QEMU loopback QMP connection")
                self._server_sock.settimeout(remaining)
                conn, _ = self._server_sock.accept()
            else:
                raise RuntimeError("QMP session is not initialized")

            output_path.parent.mkdir(parents=True, exist_ok=True)
            resolved_out = output_path.resolve()
            with conn.makefile("rb") as sock_file:
                greeting = _qmp_read_response(sock_file, deadline, conn)
                if "QMP" not in greeting:
                    raise RuntimeError(f"Unexpected QMP greeting: {greeting!r}")

                cap_cmd = json.dumps({"execute": "qmp_capabilities"}) + "\n"
                conn.settimeout(max(0.1, deadline - time.monotonic()))
                conn.sendall(cap_cmd.encode("utf-8"))
                cap_resp = _qmp_read_response(sock_file, deadline, conn)
                if "error" in cap_resp:
                    raise RuntimeError(f"qmp_capabilities failed: {cap_resp['error']!r}")

                dump_cmd = (
                    json.dumps(
                        {
                            "execute": "screendump",
                            "arguments": {"filename": str(resolved_out)},
                        }
                    )
                    + "\n"
                )
                conn.settimeout(max(0.1, deadline - time.monotonic()))
                conn.sendall(dump_cmd.encode("utf-8"))
                dump_resp = _qmp_read_response(sock_file, deadline, conn)
                if "error" in dump_resp:
                    raise RuntimeError(f"screendump failed: {dump_resp['error']!r}")

            if not resolved_out.is_file() or resolved_out.stat().st_size <= 0:
                raise RuntimeError(
                    f"QMP screendump reported success but file is missing or empty: {resolved_out}"
                )
            return str(resolved_out)
        finally:
            if conn is not None:
                try:
                    conn.close()
                except OSError:
                    pass


def _validate_screendump_path(path: Path) -> Path:
    text = str(path)
    if not text or any(ch in text for ch in "\r\n\x00"):
        raise ValueError(f"Unsafe capture_screendump path: {text!r}")
    return path


def _write_text_utf8(path: Path, text: str) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(text, encoding="utf-8", newline="\n")


def _build_base_result(
    *,
    artifact_dir: Path,
    status: str,
    reason: str,
    started_at: str,
    finished_at: str,
    exit_code: int,
    qemu_launched: bool,
    simulated: bool,
    build_id: str | None = None,
    observed_build_id: str | None = None,
    qemu_command: list[str] | None = None,
    disk_mode: str | None = None,
    drive_format: str | None = None,
    timeout_seconds: float | None = None,
    duration_seconds: float = 0.0,
    qemu_exit_code: int | None = None,
    log_bytes_captured: int = 0,
    log_bytes_total: int = 0,
    log_truncated: bool = False,
    serial_log_path: str | None = None,
    source_hashes_before: dict[str, str] | None = None,
    source_hashes_after: dict[str, str] | None = None,
    source_integrity_preserved: bool | None = None,
    integrity_errors: list[str] | None = None,
    marker_prefix: str = DEFAULT_MARKER_PREFIX,
    graphics_device: str = DEFAULT_GRAPHICS_DEVICE,
    screendump_path: str | None = None,
    screendump_error: str | None = None,
) -> dict[str, Any]:
    return {
        "schema_version": 1,
        "timestamp_started_utc": started_at,
        "timestamp_finished_utc": finished_at,
        "status": status,
        "reason": reason,
        "exit_code": exit_code,
        "artifact_dir": str(artifact_dir),
        "target": EXPECTED_TARGET,
        "build_id": build_id,
        "observed_build_id": observed_build_id,
        "marker_prefix": marker_prefix,
        "graphics_device": graphics_device,
        "qemu_launched": qemu_launched,
        "simulated": simulated,
        "qemu_command": qemu_command,
        "disk_mode": disk_mode,
        "drive_format": drive_format,
        "timeout_seconds": timeout_seconds,
        "duration_seconds": round(duration_seconds, 3),
        "qemu_exit_code": qemu_exit_code,
        "log_bytes_captured": log_bytes_captured,
        "log_bytes_total": log_bytes_total,
        "log_truncated": log_truncated,
        "serial_log_path": serial_log_path,
        "screendump_path": screendump_path,
        "screendump_error": screendump_error,
        "source_hashes_before": source_hashes_before,
        "source_hashes_after": source_hashes_after,
        "source_integrity_preserved": source_integrity_preserved,
        "integrity_errors": integrity_errors or [],
    }


def _status_to_exit_code(status: str) -> int:
    if status == STATUS_PASS:
        return EXIT_PASS
    if status == STATUS_BAD_ARTIFACT:
        return EXIT_BAD_ARTIFACT
    if status == STATUS_QEMU_NOT_FOUND:
        return EXIT_QEMU_MISSING
    return EXIT_BOOT_FAILURE


def run_smoke_test(
    *,
    artifact_dir: Path,
    qemu_bin: str | None = None,
    qemu_img_bin: str | None = None,
    timeout_seconds: float = DEFAULT_TIMEOUT_SECONDS,
    memory_mb: int = DEFAULT_MEMORY_MB,
    smp: int = DEFAULT_SMP,
    accel: str = DEFAULT_ACCEL,
    disk_mode: str = "auto",
    smoke_arg: str = DEFAULT_SMOKE_ARG,
    marker_prefix: str = DEFAULT_MARKER_PREFIX,
    graphics_device: str = DEFAULT_GRAPHICS_DEVICE,
    capture_screendump_path: Path | None = None,
    screendump_delay_seconds: float = DEFAULT_SCREENDUMP_DELAY_SECONDS,
    qmp_session_factory: Callable[[], Any] = _LocalQmpSession,
    max_log_bytes: int = DEFAULT_MAX_LOG_BYTES,
    serial_log_path: Path | None = None,
    json_out_path: Path | None = None,
    verify_only: bool = False,
    dry_run: bool = False,
    temp_parent: Path | None = None,
    popen_factory: Callable[..., Any] = subprocess.Popen,
    run_cmd: Callable[..., subprocess.CompletedProcess[Any]] = subprocess.run,
    simulated: bool = False,
) -> tuple[int, dict[str, Any]]:
    """Validate artifacts, optionally launch QEMU on a disposable disk, and classify boot."""
    started_at = utc_now_iso()
    start_mono = time.monotonic()

    if timeout_seconds <= 0:
        raise ValueError("timeout_seconds must be > 0")
    if max_log_bytes < 1024:
        raise ValueError("max_log_bytes must be >= 1024")
    if screendump_delay_seconds < 0:
        raise ValueError("screendump_delay_seconds must be >= 0")
    _compile_marker_patterns(marker_prefix)
    if graphics_device not in ALLOWED_GRAPHICS_DEVICES:
        raise ValueError(f"Unsupported graphics_device: {graphics_device!r}")
    if capture_screendump_path is not None:
        capture_screendump_path = _validate_screendump_path(capture_screendump_path)

    # Step 1: Fail closed before touching QEMU or creating temp copies.
    try:
        verified = verify_artifact_bundle(artifact_dir)
    except ArtifactValidationError as exc:
        result = _build_base_result(
            artifact_dir=artifact_dir,
            status=STATUS_BAD_ARTIFACT,
            reason=str(exc),
            started_at=started_at,
            finished_at=utc_now_iso(),
            exit_code=EXIT_BAD_ARTIFACT,
            qemu_launched=False,
            simulated=simulated,
            timeout_seconds=timeout_seconds,
            duration_seconds=time.monotonic() - start_mono,
            marker_prefix=marker_prefix,
            graphics_device=graphics_device,
        )
        if json_out_path is not None:
            _write_text_utf8(json_out_path, json.dumps(result, indent=2) + "\n")
        return EXIT_BAD_ARTIFACT, result

    if verify_only:
        result = _build_base_result(
            artifact_dir=verified.artifact_dir,
            status=STATUS_PASS,
            reason="Artifact bundle passed pre-flight verification (verify-only mode; QEMU not launched)",
            started_at=started_at,
            finished_at=utc_now_iso(),
            exit_code=EXIT_PASS,
            qemu_launched=False,
            simulated=simulated,
            build_id=verified.build_id,
            timeout_seconds=timeout_seconds,
            duration_seconds=time.monotonic() - start_mono,
            source_hashes_before=verified.file_hashes,
            source_hashes_after=verified.file_hashes,
            source_integrity_preserved=True,
            marker_prefix=marker_prefix,
            graphics_device=graphics_device,
        )
        if json_out_path is not None:
            _write_text_utf8(json_out_path, json.dumps(result, indent=2) + "\n")
        return EXIT_PASS, result

    resolved_qemu = _find_executable(
        qemu_bin, ("qemu-system-x86_64.exe", "qemu-system-x86_64")
    )
    resolved_qemu_img = _find_executable(qemu_img_bin, ("qemu-img.exe", "qemu-img"))

    if dry_run:
        placeholder = resolved_qemu or "qemu-system-x86_64"
        fmt = "qcow2" if (disk_mode == "overlay" or (disk_mode == "auto" and resolved_qemu_img)) else "raw"
        planned_qmp = None
        if capture_screendump_path is not None:
            planned_qmp = (
                "unix:<temp>/qmp.sock,server=on,wait=off"
                if os.name != "nt" and hasattr(socket, "AF_UNIX")
                else "tcp:127.0.0.1:<ephemeral-port>,server=off"
            )
        sample_cmd = build_qemu_command(
            qemu_bin=placeholder,
            kernel_path=Path("<temp>/kernel"),
            initrd_path=Path("<temp>/initramfs"),
            drive_path=Path("<temp>/" + ("rootfs-overlay.qcow2" if fmt == "qcow2" else "rootfs.ext4")),
            drive_format=fmt,
            memory_mb=memory_mb,
            smp=smp,
            accel=accel,
            smoke_arg=smoke_arg,
            graphics_device=graphics_device,
            qmp_arg=planned_qmp,
        )
        status = STATUS_PASS if resolved_qemu else STATUS_QEMU_NOT_FOUND
        exit_code = EXIT_PASS if resolved_qemu else EXIT_QEMU_MISSING
        reason = (
            "Dry run succeeded; artifact verified (QEMU not launched)"
            if resolved_qemu
            else "Artifact verified, but qemu-system-x86_64 was not found (dry run; not runnable)"
        )
        result = _build_base_result(
            artifact_dir=verified.artifact_dir,
            status=status,
            reason=reason,
            started_at=started_at,
            finished_at=utc_now_iso(),
            exit_code=exit_code,
            qemu_launched=False,
            simulated=simulated,
            build_id=verified.build_id,
            qemu_command=sample_cmd,
            disk_mode="overlay" if fmt == "qcow2" else "copy",
            drive_format=fmt,
            timeout_seconds=timeout_seconds,
            duration_seconds=time.monotonic() - start_mono,
            source_hashes_before=verified.file_hashes,
            source_hashes_after=verified.file_hashes,
            source_integrity_preserved=True,
            marker_prefix=marker_prefix,
            graphics_device=graphics_device,
        )
        if json_out_path is not None:
            _write_text_utf8(json_out_path, json.dumps(result, indent=2) + "\n")
        return exit_code, result

    if not resolved_qemu:
        result = _build_base_result(
            artifact_dir=verified.artifact_dir,
            status=STATUS_QEMU_NOT_FOUND,
            reason="qemu-system-x86_64 executable not found; refusing to install or launch",
            started_at=started_at,
            finished_at=utc_now_iso(),
            exit_code=EXIT_QEMU_MISSING,
            qemu_launched=False,
            simulated=simulated,
            build_id=verified.build_id,
            timeout_seconds=timeout_seconds,
            duration_seconds=time.monotonic() - start_mono,
            source_hashes_before=verified.file_hashes,
            marker_prefix=marker_prefix,
            graphics_device=graphics_device,
        )
        if json_out_path is not None:
            _write_text_utf8(json_out_path, json.dumps(result, indent=2) + "\n")
        return EXIT_QEMU_MISSING, result

    captured = bytearray()
    tail_buf = bytearray()
    total_bytes_seen = 0
    log_truncated = False
    qemu_command: list[str] | None = None
    drive_format: str | None = None
    effective_disk_mode: str | None = None
    qemu_exit_code: int | None = None
    qemu_launched = False
    classification: Classification | None = None
    screendump_saved_path: str | None = None
    screendump_error: str | None = None
    deadline = start_mono + timeout_seconds

    with tempfile.TemporaryDirectory(
        prefix="cyberdeck-qemu-smoke-",
        dir=str(temp_parent) if temp_parent is not None else None,
    ) as tmp_str:
        temp_dir = Path(tmp_str)
        kernel_tmp, initrd_tmp, drive_tmp, drive_format = _prepare_disposable_inputs(
            verified,
            temp_dir,
            disk_mode=disk_mode,
            qemu_img_bin=resolved_qemu_img,
            run_cmd=run_cmd,
        )
        effective_disk_mode = "overlay" if drive_format == "qcow2" else "copy"

        qmp_ctx: Any = qmp_session_factory() if capture_screendump_path is not None else None
        qmp_active: Any = None
        try:
            qmp_arg: str | None = None
            if qmp_ctx is not None:
                try:
                    qmp_active = qmp_ctx.__enter__()
                    qmp_arg = qmp_active.qmp_arg
                except (OSError, ValueError, RuntimeError) as exc:
                    screendump_error = f"QMP setup failed: {exc}"
                    qmp_active = None

            qemu_command = build_qemu_command(
                qemu_bin=resolved_qemu,
                kernel_path=kernel_tmp,
                initrd_path=initrd_tmp,
                drive_path=drive_tmp,
                drive_format=drive_format,
                memory_mb=memory_mb,
                smp=smp,
                accel=accel,
                smoke_arg=smoke_arg,
                graphics_device=graphics_device,
                qmp_arg=qmp_arg,
            )

            proc = popen_factory(
                qemu_command,
                stdin=subprocess.DEVNULL,
                stdout=subprocess.PIPE,
                stderr=subprocess.STDOUT,
                shell=False,
                bufsize=0,
            )
            qemu_launched = True
            chunk_queue: "queue.Queue[bytes | None]" = queue.Queue()
            reader = threading.Thread(
                target=_stream_reader,
                args=(proc.stdout, chunk_queue),
                daemon=True,
            )
            reader.start()

            eof_seen = False
            try:
                while not eof_seen:
                    remaining = deadline - time.monotonic()
                    if remaining <= 0:
                        _terminate_process(proc)
                        classification = classify_serial_output(
                            tail_buf.decode("utf-8", errors="replace"),
                            verified.build_id,
                            timed_out=True,
                            marker_prefix=marker_prefix,
                        )
                        if classification.status == STATUS_EARLY_EXIT:
                            classification = Classification(
                                STATUS_TIMEOUT,
                                f"Timed out before observing {marker_prefix} marker",
                            )
                        break
                    try:
                        item = chunk_queue.get(timeout=min(remaining, 0.25))
                    except queue.Empty:
                        if proc.poll() is not None and not reader.is_alive():
                            eof_seen = True
                        continue
                    if item is None:
                        eof_seen = True
                        continue

                    total_bytes_seen += len(item)
                    if len(captured) < max_log_bytes:
                        space = max_log_bytes - len(captured)
                        captured.extend(item[:space])
                        if len(item) > space:
                            log_truncated = True
                    else:
                        log_truncated = True

                    tail_buf.extend(item)
                    if len(tail_buf) > TAIL_WINDOW_BYTES:
                        del tail_buf[: len(tail_buf) - TAIL_WINDOW_BYTES]

                    live_check = classify_serial_output(
                        tail_buf.decode("utf-8", errors="replace"),
                        verified.build_id,
                        stream_eof=False,
                        marker_prefix=marker_prefix,
                    )
                    if live_check.status in (
                        STATUS_PASS,
                        STATUS_KERNEL_PANIC,
                        STATUS_ROOT_MOUNT_FAIL,
                        STATUS_EMERGENCY_SHELL,
                        STATUS_BAD_ARTIFACT,
                    ) or (
                        live_check.status == STATUS_EARLY_EXIT
                        and live_check.reason.startswith("Guest smoke check reported failure")
                    ):
                        classification = live_check
                        if (
                            live_check.status == STATUS_PASS
                            and capture_screendump_path is not None
                            and qmp_active is not None
                        ):
                            if screendump_delay_seconds > 0:
                                time.sleep(screendump_delay_seconds)
                            try:
                                screendump_saved_path = qmp_active.capture_screendump(
                                    capture_screendump_path
                                )
                            except (
                                OSError,
                                ValueError,
                                TimeoutError,
                                RuntimeError,
                                json.JSONDecodeError,
                            ) as exc:
                                screendump_error = f"QMP screendump failed: {exc}"
                        _terminate_process(proc)
                        break
            finally:
                _terminate_process(proc)
                if proc.stdout is not None:
                    try:
                        proc.stdout.close()
                    except OSError:
                        pass
                reader.join(timeout=2.0)
                qemu_exit_code = proc.poll()
        finally:
            if qmp_active is not None:
                qmp_active.__exit__(None, None, None)

    serial_text = captured.decode("utf-8", errors="replace")
    if classification is None:
        eof_text = (
            tail_buf.decode("utf-8", errors="replace")
            if log_truncated
            else serial_text
        )
        classification = classify_serial_output(
            eof_text,
            verified.build_id,
            timed_out=False,
            exit_code=qemu_exit_code,
            stream_eof=True,
            marker_prefix=marker_prefix,
        )

    integrity_ok, integrity_errors = verify_original_integrity(verified)
    hashes_after: dict[str, str] = {}
    for name in sorted(verified.file_hashes):
        path = verified.artifact_dir / name
        if path.exists() and not path.is_symlink() and path.is_file():
            hashes_after[name] = sha256_file(path)

    final_status = classification.status
    final_reason = classification.reason
    if not integrity_ok:
        final_status = STATUS_BAD_ARTIFACT
        final_reason = (
            f"Source artifact integrity violation after QEMU run: {'; '.join(integrity_errors)}"
        )

    serial_log_str: str | None = None
    if serial_log_path is not None:
        log_payload = serial_text
        if log_truncated:
            log_payload += (
                f"\n[cyberdeck-qemu-smoke: log truncated at {max_log_bytes} bytes; "
                f"total_bytes_seen={total_bytes_seen}]\n"
            )
        _write_text_utf8(serial_log_path, log_payload)
        serial_log_str = str(serial_log_path)

    exit_code = _status_to_exit_code(final_status)
    result = _build_base_result(
        artifact_dir=verified.artifact_dir,
        status=final_status,
        reason=final_reason,
        started_at=started_at,
        finished_at=utc_now_iso(),
        exit_code=exit_code,
        qemu_launched=qemu_launched,
        simulated=simulated,
        build_id=verified.build_id,
        observed_build_id=classification.observed_build_id,
        qemu_command=qemu_command,
        disk_mode=effective_disk_mode,
        drive_format=drive_format,
        timeout_seconds=timeout_seconds,
        duration_seconds=time.monotonic() - start_mono,
        qemu_exit_code=qemu_exit_code,
        log_bytes_captured=len(captured),
        log_bytes_total=total_bytes_seen,
        log_truncated=log_truncated,
        serial_log_path=serial_log_str,
        source_hashes_before=verified.file_hashes,
        source_hashes_after=hashes_after,
        source_integrity_preserved=integrity_ok,
        integrity_errors=integrity_errors,
        marker_prefix=marker_prefix,
        graphics_device=graphics_device,
        screendump_path=screendump_saved_path,
        screendump_error=screendump_error,
    )
    if json_out_path is not None:
        _write_text_utf8(json_out_path, json.dumps(result, indent=2) + "\n")
    return exit_code, result


def _parse_args(argv: Sequence[str] | None) -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        description="Validate CyberDeck OS virtual-x86_64 bundle and run QEMU serial smoke test."
    )
    parser.add_argument(
        "--artifact-dir",
        required=True,
        help="Path to artifacts/virtual-x86_64/<build-id> bundle directory.",
    )
    parser.add_argument(
        "--timeout",
        type=float,
        default=DEFAULT_TIMEOUT_SECONDS,
        help=f"Boot timeout in seconds (default: {DEFAULT_TIMEOUT_SECONDS}).",
    )
    parser.add_argument(
        "--memory-mb",
        type=int,
        default=DEFAULT_MEMORY_MB,
        help=f"Guest RAM in MiB (default: {DEFAULT_MEMORY_MB}).",
    )
    parser.add_argument(
        "--smp",
        type=int,
        default=DEFAULT_SMP,
        help=f"Guest vCPU count (default: {DEFAULT_SMP}).",
    )
    parser.add_argument(
        "--accel",
        choices=sorted(ALLOWED_ACCELS),
        default=DEFAULT_ACCEL,
        help=f"QEMU accelerator (default: {DEFAULT_ACCEL}).",
    )
    parser.add_argument(
        "--disk-mode",
        choices=("auto", "copy", "overlay"),
        default="auto",
        help="Disposable rootfs strategy: auto (overlay if qemu-img exists), copy, or overlay.",
    )
    parser.add_argument(
        "--smoke-arg",
        default=DEFAULT_SMOKE_ARG,
        help=f"Kernel cmdline flag enabling smoke check unit (default: {DEFAULT_SMOKE_ARG}).",
    )
    parser.add_argument(
        "--marker-prefix",
        choices=tuple(MARKER_PREFIX_TO_FAIL),
        default=DEFAULT_MARKER_PREFIX,
        help=f"Expected guest OK marker prefix (default: {DEFAULT_MARKER_PREFIX}).",
    )
    parser.add_argument(
        "--graphics-device",
        choices=sorted(ALLOWED_GRAPHICS_DEVICES),
        default=DEFAULT_GRAPHICS_DEVICE,
        help=f"Virtual display adapter (default: {DEFAULT_GRAPHICS_DEVICE}).",
    )
    parser.add_argument(
        "--capture-screendump",
        default=None,
        help="Optional local-only QMP screendump output path (PPM). Disabled unless passed.",
    )
    parser.add_argument(
        "--max-log-bytes",
        type=int,
        default=DEFAULT_MAX_LOG_BYTES,
        help=f"Maximum serial log bytes retained (default: {DEFAULT_MAX_LOG_BYTES}).",
    )
    parser.add_argument(
        "--qemu-bin",
        default=None,
        help="Optional explicit path to qemu-system-x86_64 executable.",
    )
    parser.add_argument(
        "--qemu-img-bin",
        default=None,
        help="Optional explicit path to qemu-img executable.",
    )
    parser.add_argument(
        "--serial-log",
        default=None,
        help="Optional output path for captured serial log.",
    )
    parser.add_argument(
        "--json-out",
        default=None,
        help="Optional output path for JSON result report.",
    )
    parser.add_argument(
        "--temp-parent",
        default=None,
        help="Optional parent directory for disposable disk copies/overlays.",
    )
    parser.add_argument(
        "--verify-only",
        action="store_true",
        help="Validate artifact bundle only; do not locate or launch QEMU.",
    )
    parser.add_argument(
        "--dry-run",
        action="store_true",
        help="Validate bundle and print planned QEMU arguments without launching.",
    )
    parser.add_argument(
        "--json",
        action="store_true",
        help="Print JSON result report to stdout.",
    )
    return parser.parse_args(argv)


def main(argv: Sequence[str] | None = None) -> int:
    args = _parse_args(argv)
    try:
        exit_code, result = run_smoke_test(
            artifact_dir=Path(args.artifact_dir),
            qemu_bin=args.qemu_bin,
            qemu_img_bin=args.qemu_img_bin,
            timeout_seconds=args.timeout,
            memory_mb=args.memory_mb,
            smp=args.smp,
            accel=args.accel,
            disk_mode=args.disk_mode,
            smoke_arg=args.smoke_arg,
            marker_prefix=args.marker_prefix,
            graphics_device=args.graphics_device,
            capture_screendump_path=Path(args.capture_screendump) if args.capture_screendump else None,
            max_log_bytes=args.max_log_bytes,
            serial_log_path=Path(args.serial_log) if args.serial_log else None,
            json_out_path=Path(args.json_out) if args.json_out else None,
            verify_only=args.verify_only,
            dry_run=args.dry_run,
            temp_parent=Path(args.temp_parent) if args.temp_parent else None,
        )
    except (ValueError, FileNotFoundError, RuntimeError, OSError) as exc:
        print(f"ERROR: {exc}", file=sys.stderr)
        return EXIT_BOOT_FAILURE

    if args.json:
        print(json.dumps(result, indent=2))
    else:
        print(f"Status: {result['status']}")
        print(f"Reason: {result['reason']}")
        if result["build_id"] is not None:
            print(f"Build ID: {result['build_id']}")
        if result["qemu_command"] is not None:
            print(f"Command: {result['qemu_command']}")
        if result["source_integrity_preserved"] is not None:
            print(f"Source integrity preserved: {result['source_integrity_preserved']}")
    return exit_code


if __name__ == "__main__":
    raise SystemExit(main())
