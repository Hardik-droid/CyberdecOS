#!/usr/bin/env bash
# CyberDeck OS artifact bundle verifier (Phase 02 / Artifact Contract).
# Usage: bash scripts/linux/verify-artifacts.sh [--skip-fs-checks] <artifact-directory>
set -euo pipefail
IFS=$'\n\t'

SKIP_FS_CHECKS=0
ARTIFACT_DIR=""

usage() {
    printf 'Usage: %s [--skip-fs-checks] <artifact-directory>\n' "$0" >&2
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --skip-fs-checks)
            SKIP_FS_CHECKS=1
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        --)
            shift
            break
            ;;
        -*)
            printf 'ERROR: Unknown option: %s\n' "$1" >&2
            usage
            exit 2
            ;;
        *)
            if [[ -n "${ARTIFACT_DIR}" ]]; then
                printf 'ERROR: Unexpected extra argument: %s\n' "$1" >&2
                usage
                exit 2
            fi
            ARTIFACT_DIR="$1"
            shift
            ;;
    esac
done

if [[ $# -gt 0 ]]; then
    if [[ -n "${ARTIFACT_DIR}" || $# -gt 1 ]]; then
        printf 'ERROR: Unexpected extra positional arguments.\n' >&2
        usage
        exit 2
    fi
    ARTIFACT_DIR="$1"
fi

if [[ -z "${ARTIFACT_DIR}" ]]; then
    printf 'ERROR: Missing required <artifact-directory> argument.\n' >&2
    usage
    exit 2
fi

if [[ ! -d "${ARTIFACT_DIR}" ]]; then
    printf 'ERROR: Artifact directory does not exist or is not a directory: %s\n' "${ARTIFACT_DIR}" >&2
    exit 1
fi

PYTHON_BIN="${CYBERDECK_PYTHON:-python3}"
if ! command -v "${PYTHON_BIN}" >/dev/null 2>&1; then
    printf 'ERROR: Python 3 interpreter not found: %s\n' "${PYTHON_BIN}" >&2
    exit 1
fi

if ! "${PYTHON_BIN}" -c 'import sys; raise SystemExit(0 if sys.version_info >= (3, 10) else 1)' >/dev/null 2>&1; then
    printf 'ERROR: Working Python 3.10+ interpreter required (got: %s).\n' "${PYTHON_BIN}" >&2
    exit 1
fi

"${PYTHON_BIN}" - "${ARTIFACT_DIR}" <<'PY'
# --- BEGIN CYBERDECK VERIFY PYTHON ---
from __future__ import annotations

import hashlib
import json
import os
import re
import stat
import sys
from pathlib import Path
from typing import Any

REQUIRED_FILES = (
    "kernel",
    "initramfs",
    "rootfs.ext4",
    "manifest.json",
    "SHA256SUMS",
    "boot-instructions.md",
    "build.log",
    "package-manifest.txt",
)
MANDATORY_MANIFEST_PAYLOADS = (
    "kernel",
    "initramfs",
    "rootfs.ext4",
    "boot-instructions.md",
    "build.log",
    "package-manifest.txt",
)
OPTIONAL_FILES = ("vm-serial.log",)
ALLOWED_FILES = frozenset(REQUIRED_FILES + OPTIONAL_FILES)
ALLOWED_MANIFEST_PAYLOADS = frozenset(MANDATORY_MANIFEST_PAYLOADS)
ALLOWED_SUMS_FILES = frozenset(MANDATORY_MANIFEST_PAYLOADS + ("manifest.json",))
METADATA_FILES = frozenset(("manifest.json", "SHA256SUMS"))
NONEMPTY_FILES = frozenset(MANDATORY_MANIFEST_PAYLOADS)

VALID_STATES = frozenset(
    ("NOT_STARTED", "IN_PROGRESS", "PASS", "FAIL", "BLOCKED", "NOT_APPLICABLE")
)
FORBIDDEN_KEYS = frozenset(
    (
        "exec",
        "command",
        "cmd",
        "flash_command",
        "script",
        "shell",
        "auto_exec",
        "autorun",
    )
)
SHA256_RE = re.compile(r"^[0-9a-f]{64}$")
SAFE_FILENAME_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._-]*$")
BUILD_ID_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$")
COMMIT_RE = re.compile(r"^[0-9a-f]{7,40}(-dirty)?$")
KERNEL_VER_RE = re.compile(r"^[0-9]+\.[0-9]+(\.[0-9]+)?[A-Za-z0-9._+-]*$")
SHA256SUMS_LINE_RE = re.compile(r"^([0-9a-f]{64})  ([^\s]+)$")
PLACEHOLDER_TOKENS = (
    "<",
    ">",
    "pending",
    "unverified",
    "todo",
    "changeme",
    "placeholder",
    "computed",
    "actual",
)


class VerificationError(Exception):
    """Raised when an artifact bundle fails validation."""


def _is_placeholder_hash(digest: str) -> bool:
    return len(set(digest)) == 1


def _has_placeholder(value: str) -> bool:
    lowered = value.lower()
    return any(tok in lowered for tok in PLACEHOLDER_TOKENS)


def _reject_duplicate_keys(pairs: list[tuple[str, Any]]) -> dict[str, Any]:
    obj: dict[str, Any] = {}
    for key, val in pairs:
        if key in obj:
            raise VerificationError(f"Duplicate JSON key in manifest.json: {key!r}")
        obj[key] = val
    return obj


def _validate_filename(name: Any, context: str) -> str:
    if not isinstance(name, str) or not name:
        raise VerificationError(f"Invalid filename in {context}: must be non-empty string")
    if name != name.strip():
        raise VerificationError(f"Invalid filename in {context}: leading/trailing whitespace: {name!r}")
    if "\x00" in name or "/" in name or "\\" in name or ":" in name:
        raise VerificationError(f"Unsafe path character in {context}: {name!r}")
    if name in (".", "..") or ".." in name:
        raise VerificationError(f"Path traversal detected in {context}: {name!r}")
    if os.path.isabs(name):
        raise VerificationError(f"Absolute path detected in {context}: {name!r}")
    if name.startswith(".") or not SAFE_FILENAME_RE.match(name):
        raise VerificationError(f"Disallowed filename format in {context}: {name!r}")
    return name


def _sha256_file(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as handle:
        while True:
            chunk = handle.read(1024 * 1024)
            if not chunk:
                break
            digest.update(chunk)
    return digest.hexdigest()


def _check_no_forbidden_keys(obj: Any, path: str = "manifest") -> None:
    if isinstance(obj, dict):
        for key, val in obj.items():
            if key.lower() in FORBIDDEN_KEYS:
                raise VerificationError(f"Forbidden executable field in {path}: {key!r}")
            _check_no_forbidden_keys(val, f"{path}.{key}")
    elif isinstance(obj, list):
        for idx, item in enumerate(obj):
            _check_no_forbidden_keys(item, f"{path}[{idx}]")


def verify_bundle(artifact_dir: str | os.PathLike[str]) -> dict[str, Any]:
    root = Path(artifact_dir)
    if not root.exists() or not root.is_dir():
        raise VerificationError(f"Artifact directory does not exist: {root}")

    entries: dict[str, Path] = {}
    with os.scandir(root) as it:
        for entry in it:
            name = entry.name
            if name in entries:
                raise VerificationError(f"Duplicate directory entry: {name!r}")
            _validate_filename(name, "artifact directory")
            try:
                st = entry.stat(follow_symlinks=False)
            except OSError as exc:
                raise VerificationError(f"Cannot stat {name!r}: {exc}") from exc
            if stat.S_ISLNK(st.st_mode):
                raise VerificationError(f"Symlinks are forbidden in artifact bundle: {name!r}")
            if stat.S_ISDIR(st.st_mode):
                raise VerificationError(f"Unexpected subdirectory in artifact bundle: {name!r}")
            if not stat.S_ISREG(st.st_mode):
                raise VerificationError(f"Non-regular file in artifact bundle: {name!r}")
            if name not in ALLOWED_FILES:
                raise VerificationError(f"Unexpected extra file or boot payload: {name!r}")
            entries[name] = Path(entry.path)

    for req in REQUIRED_FILES:
        if req not in entries:
            raise VerificationError(f"Missing required artifact file: {req}")

    # Parse manifest.json strictly.
    try:
        manifest_text = entries["manifest.json"].read_text(encoding="utf-8")
    except (OSError, UnicodeDecodeError) as exc:
        raise VerificationError(f"Failed to read manifest.json as UTF-8: {exc}") from exc

    try:
        manifest = json.loads(manifest_text, object_pairs_hook=_reject_duplicate_keys)
    except json.JSONDecodeError as exc:
        raise VerificationError(f"Malformed manifest.json: {exc}") from exc

    if not isinstance(manifest, dict):
        raise VerificationError("manifest.json root must be a JSON object")

    _check_no_forbidden_keys(manifest)

    # Validate fixed virtual-x86_64 schema fields.
    if type(manifest.get("schema_version")) is not int or manifest["schema_version"] != 1:
        raise VerificationError("manifest.json schema_version must be integer 1")

    expected_strings = {
        "target": "virtual-x86_64",
        "architecture": "x86_64",
        "debian_arch": "amd64",
        "distribution": "debian",
        "debian_release": "13",
        "suite": "trixie",
        "boot_method": "qemu-direct-linux",
    }
    for field, expected in expected_strings.items():
        actual = manifest.get(field)
        if actual != expected:
            raise VerificationError(
                f"manifest.json {field} must be {expected!r}, got {actual!r}"
            )

    if "profile" in manifest:
        profile_val = manifest.get("profile")
        if profile_val not in ("console", "desktop"):
            raise VerificationError(
                f"manifest.json profile must be 'console' or 'desktop', got {profile_val!r}"
            )

    if "standalone_iso" in manifest:
        if type(manifest["standalone_iso"]) is not bool or manifest["standalone_iso"] is not False:
            raise VerificationError("manifest.json standalone_iso must be boolean false")

    build_id = manifest.get("build_id")
    if not isinstance(build_id, str) or not BUILD_ID_RE.match(build_id) or _has_placeholder(build_id):
        raise VerificationError(f"Invalid manifest.json build_id: {build_id!r}")

    source_commit = manifest.get("source_commit")
    if (
        not isinstance(source_commit, str)
        or not COMMIT_RE.match(source_commit)
        or len(set(source_commit.replace("-dirty", ""))) == 1
    ):
        raise VerificationError(f"Invalid manifest.json source_commit: {source_commit!r}")

    lock_sha = manifest.get("source_lock_sha256")
    if not isinstance(lock_sha, str) or not SHA256_RE.match(lock_sha) or _is_placeholder_hash(lock_sha):
        raise VerificationError(f"Invalid manifest.json source_lock_sha256: {lock_sha!r}")

    kernel_version = manifest.get("kernel_version")
    if (
        not isinstance(kernel_version, str)
        or not KERNEL_VER_RE.match(kernel_version)
        or _has_placeholder(kernel_version)
    ):
        raise VerificationError(f"Invalid manifest.json kernel_version: {kernel_version!r}")

    verification = manifest.get("verification")
    if not isinstance(verification, dict):
        raise VerificationError("manifest.json verification must be an object")
    for vkey in ("build", "vm_boot", "hardware_boot"):
        vval = verification.get(vkey)
        if vval not in VALID_STATES:
            raise VerificationError(f"Invalid verification.{vkey} state: {vval!r}")
    if verification["hardware_boot"] != "NOT_APPLICABLE":
        raise VerificationError("virtual-x86_64 verification.hardware_boot must be NOT_APPLICABLE")

    # Validate files list.
    files_list = manifest.get("files")
    if not isinstance(files_list, list) or not files_list:
        raise VerificationError("manifest.json files must be a non-empty array")

    manifest_files: dict[str, tuple[int, str]] = {}
    for idx, item in enumerate(files_list):
        if not isinstance(item, dict):
            raise VerificationError(f"manifest.json files[{idx}] must be an object")
        name = _validate_filename(item.get("name"), f"manifest.json files[{idx}]")
        if name in manifest_files:
            raise VerificationError(f"Duplicate filename in manifest.json files: {name!r}")
        if name in METADATA_FILES:
            raise VerificationError(f"Self-referential metadata entry forbidden in manifest.json files: {name!r}")
        if name not in ALLOWED_MANIFEST_PAYLOADS:
            raise VerificationError(f"Unexpected file listed in manifest.json files: {name!r}")
        if name not in entries:
            raise VerificationError(f"File listed in manifest.json is missing on disk: {name!r}")
        size_bytes = item.get("size_bytes")
        if type(size_bytes) is not int or size_bytes < 0:
            raise VerificationError(f"Invalid size_bytes for {name!r}: {size_bytes!r}")
        if name in NONEMPTY_FILES and size_bytes <= 0:
            raise VerificationError(f"Payload file {name!r} must have size_bytes > 0")
        digest = item.get("sha256")
        if not isinstance(digest, str) or not SHA256_RE.match(digest) or _is_placeholder_hash(digest):
            raise VerificationError(f"Invalid sha256 for {name!r}: {digest!r}")
        manifest_files[name] = (size_bytes, digest)

    # Every immutable Phase 02 payload file on disk must be listed in manifest.json.
    # Optional vm-serial.log is written post-build by Phase 03 and is intentionally excluded
    # from immutable manifest.json / SHA256SUMS entries.
    for req_payload in MANDATORY_MANIFEST_PAYLOADS:
        if req_payload not in manifest_files:
            raise VerificationError(f"manifest.json files missing required entry: {req_payload}")
    for present in sorted(entries):
        if present not in METADATA_FILES and present not in OPTIONAL_FILES and present not in manifest_files:
            raise VerificationError(f"Artifact file present on disk but missing from manifest.json: {present}")

    # Compute actual sizes and SHA-256 digests once.
    actual_sizes: dict[str, int] = {}
    actual_hashes: dict[str, str] = {}
    for name in sorted(entries):
        if name == "SHA256SUMS" or name in OPTIONAL_FILES:
            continue
        path = entries[name]
        actual_sizes[name] = path.stat().st_size
        actual_hashes[name] = _sha256_file(path)

    for name, (expected_size, expected_sha) in sorted(manifest_files.items()):
        if actual_sizes[name] != expected_size:
            raise VerificationError(
                f"Size mismatch for {name!r}: manifest={expected_size}, actual={actual_sizes[name]}"
            )
        if actual_hashes[name] != expected_sha:
            raise VerificationError(
                f"SHA-256 mismatch for {name!r}: manifest={expected_sha}, actual={actual_hashes[name]}"
            )

    # Parse and verify SHA256SUMS strictly (LF line endings required for sha256sum -c).
    try:
        with entries["SHA256SUMS"].open("r", encoding="utf-8", newline="") as handle:
            sums_raw = handle.read()
    except (OSError, UnicodeDecodeError) as exc:
        raise VerificationError(f"Failed to read SHA256SUMS as UTF-8: {exc}") from exc

    if "\r" in sums_raw:
        raise VerificationError("SHA256SUMS must use LF line endings (CR detected)")

    sums_lines = sums_raw.split("\n")
    if sums_lines and sums_lines[-1] == "":
        sums_lines.pop()
    if not sums_lines:
        raise VerificationError("SHA256SUMS is empty")

    sums_entries: dict[str, str] = {}
    for lineno, line in enumerate(sums_lines, start=1):
        match = SHA256SUMS_LINE_RE.match(line)
        if not match:
            raise VerificationError(f"Malformed SHA256SUMS line {lineno}: {line!r}")
        digest, raw_name = match.groups()
        name = _validate_filename(raw_name, f"SHA256SUMS line {lineno}")
        if name == "SHA256SUMS":
            raise VerificationError("SHA256SUMS must not contain a self-referential entry")
        if name in sums_entries:
            raise VerificationError(f"Duplicate entry in SHA256SUMS: {name!r}")
        if name not in ALLOWED_SUMS_FILES:
            raise VerificationError(f"Unexpected entry in SHA256SUMS: {name!r}")
        if name not in entries:
            raise VerificationError(f"SHA256SUMS references missing file: {name!r}")
        if _is_placeholder_hash(digest):
            raise VerificationError(f"Placeholder hash in SHA256SUMS for {name!r}")
        sums_entries[name] = digest

    expected_sums_files = sorted(ALLOWED_SUMS_FILES)
    missing_sums = [name for name in expected_sums_files if name not in sums_entries]
    if missing_sums:
        raise VerificationError(f"SHA256SUMS missing entries: {', '.join(missing_sums)}")

    for name, expected_sha in sorted(sums_entries.items()):
        if actual_hashes[name] != expected_sha:
            raise VerificationError(
                f"SHA256SUMS mismatch for {name!r}: expected={expected_sha}, actual={actual_hashes[name]}"
            )
        if name in manifest_files and manifest_files[name][1] != expected_sha:
            raise VerificationError(
                f"SHA256SUMS disagrees with manifest.json for {name!r}"
            )

    # Guard against falsely advertising raw ext4 bundle as a standalone bootable ISO.
    boot_doc = entries["boot-instructions.md"].read_text(encoding="utf-8", errors="replace").lower()
    boot_doc_norm = re.sub(r"[*_`]+", "", boot_doc)
    for iso_match in re.finditer(r"standalone\s+bootable\s+iso", boot_doc_norm):
        prefix = boot_doc_norm[max(0, iso_match.start() - 32):iso_match.start()]
        if not re.search(r"\bnot\s+(?:a\s+)?$", prefix):
            raise VerificationError(
                "boot-instructions.md must not advertise a raw ext4 bundle as a standalone bootable ISO"
            )

    return {
        "target": manifest["target"],
        "architecture": manifest["architecture"],
        "debian_arch": manifest["debian_arch"],
        "build_id": build_id,
        "kernel_version": kernel_version,
        "files_verified": sorted(entries),
        "verification": verification,
    }


def main(argv: list[str]) -> int:
    if len(argv) != 2:
        print("ERROR: verifier expects exactly one artifact directory argument", file=sys.stderr)
        return 2
    try:
        result = verify_bundle(argv[1])
    except VerificationError as exc:
        print(f"FAIL: {exc}", file=sys.stderr)
        return 1
    print(json.dumps({"status": "OK", **result}, sort_keys=True))
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv))
# --- END CYBERDECK VERIFY PYTHON ---
PY

if [[ "${SKIP_FS_CHECKS}" -eq 1 ]]; then
    printf 'SKIP: file/e2fsck checks skipped by --skip-fs-checks\n'
    exit 0
fi

OS_NAME="$(uname -s 2>/dev/null || printf 'unknown')"
if [[ "${OS_NAME}" != "Linux" ]]; then
    printf 'SKIP: Linux-only file/e2fsck checks skipped on %s\n' "${OS_NAME}"
    exit 0
fi

for tool in file e2fsck; do
    if ! command -v "${tool}" >/dev/null 2>&1; then
        printf 'ERROR: Required Linux verification tool missing: %s\n' "${tool}" >&2
        exit 1
    fi
done

kernel_desc="$(file -b "${ARTIFACT_DIR}/kernel")"
initramfs_desc="$(file -b "${ARTIFACT_DIR}/initramfs")"
rootfs_desc="$(file -b "${ARTIFACT_DIR}/rootfs.ext4")"

printf 'INFO: kernel: %s\n' "${kernel_desc}"
printf 'INFO: initramfs: %s\n' "${initramfs_desc}"
printf 'INFO: rootfs.ext4: %s\n' "${rootfs_desc}"

kernel_lc="${kernel_desc,,}"
if [[ "${kernel_lc}" != *"linux kernel"* && "${kernel_lc}" != *"bzimage"* && "${kernel_lc}" != *"x86 boot executable"* ]]; then
    printf 'FAIL: kernel does not appear to be an x86 Linux kernel image: %s\n' "${kernel_desc}" >&2
    exit 1
fi

initramfs_lc="${initramfs_desc,,}"
if [[ "${initramfs_lc}" != *"cpio"* && "${initramfs_lc}" != *"gzip"* && "${initramfs_lc}" != *"zstandard"* && "${initramfs_lc}" != *"xz"* && "${initramfs_lc}" != *"lz4"* && "${initramfs_lc}" != *"bzip2"* ]]; then
    printf 'FAIL: initramfs does not appear to be a valid compressed/cpio archive: %s\n' "${initramfs_desc}" >&2
    exit 1
fi

rootfs_lc="${rootfs_desc,,}"
if [[ "${rootfs_lc}" != *"ext4 filesystem"* ]]; then
    printf 'FAIL: rootfs.ext4 does not appear to be an ext4 filesystem image: %s\n' "${rootfs_desc}" >&2
    exit 1
fi

e2fsck -n -f "${ARTIFACT_DIR}/rootfs.ext4"
printf 'PASS: All artifact, digest, file-type, and read-only e2fsck checks succeeded.\n'
