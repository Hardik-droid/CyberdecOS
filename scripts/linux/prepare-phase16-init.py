#!/usr/bin/env python3
"""Bind the existing fail-closed RAM receiver to one measured Phase 16 archive."""
from __future__ import annotations
import argparse
import hashlib
import json
import re
from pathlib import Path

MIB = 1024 * 1024
MAX_PEAK_KIB = 1850 * 1024  # Static upper bound; device checks live MemAvailable as well.
MAX_ARCHIVE = 300 * MIB

def ceil_div(n: int, d: int) -> int:
    return (n + d - 1) // d

def make_init(source: str, manifest: dict, rootfs: Path, build_id: str) -> tuple[str, dict]:
    if manifest.get("allow_flash") is not False or manifest.get("emmc_writes_allowed") is not False:
        raise ValueError("unsafe or incomplete rootfs manifest")
    if not re.fullmatch(r"[A-Za-z0-9._-]{1,80}", build_id):
        raise ValueError("invalid build id")
    size = rootfs.stat().st_size
    if not 128 * MIB <= size <= MAX_ARCHIVE or size != manifest.get("size_bytes"):
        raise ValueError("invalid compressed archive size")
    with rootfs.open("rb") as f:
        digest = hashlib.file_digest(f, "sha256").hexdigest()
    if digest != manifest.get("sha256") or manifest.get("rootfs") != rootfs.name:
        raise ValueError("rootfs identity or digest mismatch")
    extracted = manifest.get("uncompressed_bytes")
    entries = manifest.get("filesystem_entries")
    if not isinstance(extracted, int) or extracted <= 0 or not isinstance(entries, int) or entries <= 0:
        raise ValueError("missing measured rootfs size or inode count")
    # Conservative tmpfs metadata/page rounding allowance + 5% + 32MiB.
    extracted_kib = ceil_div(extracted + entries * 4096 + extracted // 20 + 32 * MIB, 1024)
    archive_kib = ceil_div(size, 1024)
    xz_kib, runtime_kib, safety_kib = 64 * 1024, 256 * 1024, 192 * 1024
    peak_kib = archive_kib + extracted_kib + xz_kib + runtime_kib + safety_kib
    if peak_kib > MAX_PEAK_KIB:
        raise ValueError(f"RAM budget exceeds candidate maximum: {peak_kib} KiB")
    replacements = {
        "EXPECTED_ROOTFS_SHA256": f'"{digest}"',
        "BUILD_ID": f'"{build_id}"',
        "ARCHIVE_BUDGET_KIB": str(archive_kib),
        "XZ_DICT_BUDGET_KIB": str(xz_kib),
        "EXTRACTED_BUDGET_KIB": str(extracted_kib),
        "RUNTIME_BUDGET_KIB": str(runtime_kib),
        "SAFETY_MARGIN_KIB": str(safety_kib),
        "MAX_ROOTFS_BYTES_HARD": str(size),
    }
    for name, value in replacements.items():
        pattern = rf"(?m)^{name}=.*$" if name != "BUILD_ID" else r'(?m)^BUILD_ID="\$\{CYBERDECK_BUILD_ID:.*$'
        source, count = re.subn(pattern, f"{name}={value}", source)
        if count != 1:
            raise ValueError(f"expected exactly one {name} assignment; got {count}")
    # The original rootfs hash check remains intact. Do not make this switchable at boot.
    return source, {
        "rootfs_sha256": digest, "rootfs_bytes": size,
        "archive_kib": archive_kib, "extracted_kib_with_margin": extracted_kib,
        "xz_dict_kib": xz_kib, "runtime_kib": runtime_kib,
        "safety_margin_kib": safety_kib, "peak_required_kib": peak_kib,
        "physical_mem_available_verified": False,
    }

if __name__ == "__main__":
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("--source", type=Path, required=True)
    p.add_argument("--manifest", type=Path, required=True)
    p.add_argument("--rootfs", type=Path, required=True)
    p.add_argument("--out", type=Path, required=True)
    p.add_argument("--report", type=Path, required=True)
    p.add_argument("--build-id", required=True)
    a = p.parse_args()
    script, report = make_init(a.source.read_text(), json.loads(a.manifest.read_text()), a.rootfs, a.build_id)
    a.out.write_text(script)
    a.report.write_text(json.dumps(report, indent=2) + "\n")
