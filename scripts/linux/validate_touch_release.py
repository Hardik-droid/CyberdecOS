#!/usr/bin/env python3
"""Offline structural/integrity gate for the Phase 16 matched ARM64 RAM-only bundle.

Does not extract files to the host, launch binaries, or contact the physical tablet.
SHA-256 checks provide consistency, not publisher authentication.
"""
from __future__ import annotations

import argparse
import gzip
import hashlib
import io
import json
import posixpath
import re
import stat
import sys
import tarfile
from pathlib import Path, PurePosixPath

import android_bootimg

MIB = 1024 * 1024
BOOT = "cyberspace-p17-tbx304l.img"
ROOTFS = "rootfs-tablet-arm64-v2.tar.xz"
REQUIRED_SUMS = {
    BOOT, ROOTFS, "Image.gz-dtb", "ramboot-initramfs.cpio.gz",
    "manifest.json", "manifest-v2.json", "Phase15Final.py", "packages-v2.txt",
    "README-PHASE17.md", "reports/ram-budget.json", "reports/bootimg-verify.json",
}
ROOT_EXECUTABLES = (
    "sbin/init", "lib/ld-linux-aarch64.so.1",
    "usr/bin/cyberdeckd", "usr/bin/cyberdeckctl", "usr/bin/cyberdeck-shell",
    "usr/bin/cyberdeck-firstboot", "usr/bin/cyberdeck-desktop",
    "usr/local/bin/cyberdeck-session", "usr/local/bin/cyberdeck-labwc-session",
    "usr/local/bin/cyberdeck-cage-session", "usr/local/bin/cyberdeck-home-action", "usr/bin/labwc", "usr/bin/cage", "usr/bin/Xwayland",
    "usr/bin/waybar", "usr/bin/mako", "usr/bin/wvkbd-mobintl",
)
ROOT_FILES = (
    "etc/systemd/system/cyberdeck-daemon.service",
    "etc/cyberdeck/labwc/rc.xml", "etc/cyberdeck/labwc/autostart",
    "etc/xdg/waybar/config.jsonc", "etc/xdg/waybar/style.css",
    "etc/cyberdeck/mako/config",
)
RAM_EXECUTABLES = (
    "init", "bin/cyberdeck-usb-rx", "etc/cyberdeck-overlay/cyberdeck-provision",
    "etc/cyberdeck-overlay/cyberdeck-firstboot",
    "etc/cyberdeck-overlay/cyberdeck-firstboot-launch.sh",
)


def require(ok: bool, message: str) -> None:
    if not ok:
        raise ValueError(message)


def digest(path: Path) -> str:
    with path.open("rb") as f:
        return hashlib.file_digest(f, "sha256").hexdigest()


def manifest(directory: Path, name: str) -> dict:
    result = json.loads((directory / name).read_text(encoding="utf-8"))
    require(isinstance(result, dict), f"{name}: expected JSON object")
    return result


def safe_path(name: str) -> str:
    p = PurePosixPath(name)
    require(not p.is_absolute() and ".." not in p.parts and "\\" not in name,
            f"unsafe archive path: {name!r}")
    return p.as_posix()


def verify_sums(directory: Path) -> dict[str, str]:
    entries = {}
    for line in (directory / "SHA256SUMS").read_text(encoding="utf-8").splitlines():
        match = re.fullmatch(r"([0-9a-f]{64}) [ *](\S+)", line)
        require(match is not None, "malformed SHA256SUMS entry")
        checksum, name = match.groups()
        require(safe_path(name) == name and name not in entries, f"duplicate/unsafe checksum path: {name}")
        path = directory / name
        require(path.is_file() and not path.is_symlink() and directory.resolve() in path.resolve().parents,
                f"missing or unsafe artifact: {name}")
        require(digest(path) == checksum, f"artifact SHA-256 mismatch: {name}")
        entries[name] = checksum
    require(REQUIRED_SUMS <= entries.keys(), f"missing SHA256SUMS entries: {sorted(REQUIRED_SUMS - entries.keys())}")
    return entries


def newc_entries(ramdisk: bytes) -> dict[str, tuple[int, bytes]]:
    """Read the single generated gzip/newc initramfs, without extracting anything."""
    with gzip.GzipFile(fileobj=io.BytesIO(ramdisk)) as gz:
        raw = gz.read(256 * MIB + 1)
        require(len(raw) <= 256 * MIB, "expanded ramdisk exceeds audit limit")
        require(not gz.read(1), "expanded ramdisk exceeds audit limit")
    pos = 0
    members = {}
    while pos + 110 <= len(raw):
        hdr = raw[pos:pos + 110]
        require(hdr[:6] == b"070701", "invalid initramfs newc header")
        fields = [int(hdr[6 + i * 8:14 + i * 8], 16) for i in range(13)]
        mode, length, name_len = fields[1], fields[6], fields[11]
        pos += 110
        require(1 <= name_len <= 4096 and pos + name_len <= len(raw), "invalid initramfs member name")
        name_raw = raw[pos:pos + name_len]
        require(name_raw.endswith(b"\0") and b"\0" not in name_raw[:-1], "invalid initramfs member name")
        name = safe_path(name_raw[:-1].decode("utf-8"))
        pos = (pos + name_len + 3) & ~3
        require(pos + length <= len(raw), "truncated initramfs payload")
        if name == "TRAILER!!!":
            require(length == 0 and not any(raw[pos:]), "unexpected data after initramfs trailer")
            return members
        require(name not in members, f"duplicate initramfs path: {name}")
        # Retain only relevant member data; other contents cannot affect checks.
        if name == "etc/cyberdeck-overlay/cyberdeck-firstboot":
            members[name] = (mode, hashlib.sha256(raw[pos:pos + length]).digest())
        else:
            members[name] = (mode, raw[pos:pos + length] if name in ("init", "etc/cyberdeck-overlay/cyberdeck-desktop-autostart.service") else b"")
        pos = (pos + length + 3) & ~3
    raise ValueError("initramfs has no valid trailer")


def verify_rootfs(path: Path) -> dict:
    members = {}
    previews = {}
    firstboot_digest = None
    need = set(ROOT_EXECUTABLES) | set(ROOT_FILES)
    # tarfile's stream mode does not extract paths or follow links on the host.
    with tarfile.open(path, "r|xz") as tar:
        for record in tar:
            name = safe_path(record.name)
            require(name not in members, f"duplicate rootfs path: {name}")
            members[name] = record
            if name in need and record.isfile():
                with tar.extractfile(record) as f:
                    previews[name] = f.read(65536 if name in ROOT_FILES or name.startswith("usr/local/bin/") else 64)
                    if name == "usr/bin/cyberdeck-firstboot":
                        h = hashlib.sha256(previews[name])
                        for chunk in iter(lambda: f.read(1024 * 1024), b""):
                            h.update(chunk)
                        firstboot_digest = h.hexdigest()

    def resolve(name: str, visited: frozenset[str] = frozenset()) -> tarfile.TarInfo:
        for i in range(1, len(PurePosixPath(name).parts) + 1):
            parts = PurePosixPath(name).parts
            prefix = "/".join(parts[:i])
            record = members.get(prefix)
            if record is None:
                continue
            if record.issym() or record.islnk():
                require(prefix not in visited, f"rootfs symlink cycle: {prefix}")
                link = record.linkname
                base = "" if record.islnk() or link.startswith("/") else posixpath.dirname(prefix)
                dest = posixpath.normpath(posixpath.join(base, link.lstrip("/"), *parts[i:]))
                return resolve(safe_path(dest), visited | {prefix})
        require(name in members, f"missing rootfs entry: {name}")
        return members[name]

    for name in ROOT_EXECUTABLES:
        record = resolve(name)
        require(record.isfile() and record.size > 0 and bool(record.mode & 0o111),
                f"missing/nonexecutable rootfs entry: {name}")
    for name in ROOT_FILES:
        record = resolve(name)
        require(record.isfile() and record.size > 0, f"missing rootfs required file: {name}")
    for name in ("cyberdeckd", "cyberdeckctl", "cyberdeck-shell", "cyberdeck-firstboot", "cyberdeck-desktop"):
        header = previews.get("usr/bin/" + name, b"")
        require(header[:6] == b"\x7fELF\x02\x01" and header[18:20] == b"\xb7\x00",
                f"wrong ELF architecture for {name}: expected little-endian AArch64")
    dispatch = previews.get("usr/local/bin/cyberdeck-session", b"")
    require(b"cyberdeck-labwc-session" in dispatch and b"cyberdeck-cage-session" in dispatch and b"id -u" in dispatch,
            "rootfs session dispatcher missing Labwc, Cage fallback or non-root gate")
    autostart = previews.get("etc/cyberdeck/labwc/autostart", b"")
    require(b"cyberdeck-desktop" in autostart and b"waybar" in autostart, "Labwc autostart missing desktop or taskbar")
    return {"archive_entries": len(members), "required_executable_count": len(ROOT_EXECUTABLES), "required_config_count": len(ROOT_FILES), "firstboot_sha256": firstboot_digest}


def check_policy(doc: dict, name: str) -> None:
    require(doc.get("allow_flash") is False and doc.get("emmc_writes_allowed") is False,
            f"{name}: RAM-only policy absent or not strictly false")


def validate(directory: Path) -> dict:
    sums = verify_sums(directory)
    release = manifest(directory, "manifest.json")
    root = manifest(directory, "manifest-v2.json")
    budget = manifest(directory, "reports/ram-budget.json")
    recorded_boot = manifest(directory, "reports/bootimg-verify.json")
    for doc, name in ((release, "manifest.json"), (root, "manifest-v2.json"), (recorded_boot, "bootimg-verify.json")):
        if name == "bootimg-verify.json":
            require(doc.get("allow_flash") is False, "boot report permits flashing")
        else:
            check_policy(doc, name)
            require(doc.get("schema_version") == 1 and doc.get("phase") == "17", f"{name}: wrong schema/phase")
            require(doc.get("rootfs") == ROOTFS and doc.get("sha256") == sums[ROOTFS], f"{name}: rootfs digest/name mismatch")
    require(release.get("target") == "tablet-tbx304l" and release.get("arch") == "arm64",
            "wrong tablet or architecture in manifest")
    require(release.get("boot_image") == BOOT and release.get("boot_image_sha256") == sums[BOOT],
            "release boot image digest/name mismatch")
    require(release.get("physical_boot") == "NOT_TESTED" and release.get("rollback_tag") == "p14b-b07",
            "incorrect hardware status or rollback reference")
    require(root.get("default_compositor") == "labwc" and root.get("default_desktop") == "cyberdeck-desktop",
            "rootfs default session mismatch")
    root_size = (directory / ROOTFS).stat().st_size
    require(root.get("size_bytes") == root_size and budget.get("rootfs_bytes") == root_size
            and budget.get("rootfs_sha256") == sums[ROOTFS], "RAM budget rootfs identity/size mismatch")
    require(budget.get("physical_mem_available_verified") is False, "unexpected physical RAM verification claim")

    # Recompute verification from the actual image; do not trust precomputed JSON.
    boot_path = directory / BOOT
    boot = android_bootimg.unpack_and_verify(boot_path)
    require(boot["ramdisk_size_bytes"] <= 37 * MIB and boot["memory_layout"]["reserved_memory_conflicts"] == 0,
            "boot reserved-memory or ramdisk-size violation")
    require(boot["image_sha256"] == sums[BOOT] and boot["ramdisk_sha256"] == sums["ramboot-initramfs.cpio.gz"]
            and boot["kernel_sha256"] == sums["Image.gz-dtb"], "embedded boot payload digest mismatch")
    for key in ("image_sha256", "ramdisk_sha256", "kernel_sha256", "cmdline", "memory_layout", "within_64mib_limit"):
        require(recorded_boot.get(key) == boot[key], f"recorded boot report differs: {key}")
    cmdline = boot["cmdline"].split()
    require([arg for arg in cmdline if arg.startswith("cyberdeck.ramboot=")] == ["cyberdeck.ramboot=1"]
            and not any(arg.startswith("root=") for arg in cmdline), "boot cmdline is not explicitly RAM-only")
    members = newc_entries((directory / "ramboot-initramfs.cpio.gz").read_bytes())
    for name in RAM_EXECUTABLES:
        require(name in members and stat.S_ISREG(members[name][0]) and bool(members[name][0] & 0o111),
                f"missing/nonexecutable initramfs entry: {name}")
    for name in ("cyberdeckd", "cyberdeckctl", "cyberdeck-shell"):
        require("etc/cyberdeck-overlay/" + name not in members, f"stale binary overlay: {name}")
    unit = members.get("etc/cyberdeck-overlay/cyberdeck-desktop-autostart.service", (0, b""))[1]
    require(b"ExecStart=/usr/local/bin/cyberdeck-session" in unit and b"User=cyber\n" in unit,
            "boot overlay desktop unit missing session/non-root setting")
    init = members["init"][1].decode("utf-8")
    build_id = release.get("build_id")
    require(isinstance(build_id, str) and re.fullmatch(r"[A-Za-z0-9._-]{1,80}", build_id), "invalid build id")
    def exact_assignment(name: str, value: str) -> None:
        found = re.findall(rf"(?m)^{name}=(.*)$", init)
        if name == "BUILD_ID":
            # The baseline writes BUILD_ID=${BUILD_ID} into its later info heredoc.
            found = [v for v in found if v != "${BUILD_ID}"]
        require(found == [value], f"initramfs {name} binding mismatch")
    exact_assignment("EXPECTED_ROOTFS_SHA256", f'"{sums[ROOTFS]}"')
    exact_assignment("BUILD_ID", f'"{build_id}"')
    exact_assignment("MAX_ROOTFS_BYTES_HARD", str(root_size))
    terms = {
        "ARCHIVE_BUDGET_KIB": "archive_kib", "XZ_DICT_BUDGET_KIB": "xz_dict_kib",
        "EXTRACTED_BUDGET_KIB": "extracted_kib_with_margin", "RUNTIME_BUDGET_KIB": "runtime_kib",
        "SAFETY_MARGIN_KIB": "safety_margin_kib",
    }
    for assignment, key in terms.items():
        value = budget.get(key)
        require(type(value) is int and value > 0, f"invalid RAM budget: {key}")
        exact_assignment(assignment, str(value))
    peak = sum(budget[key] for key in terms.values())
    require(budget.get("peak_required_kib") == peak and release.get("peak_required_kib") == peak
            and peak <= 1850 * 1024, "RAM peak budget mismatch or exceeds static bound")
    require(budget["archive_kib"] == (root_size + 1023) // 1024 and budget["safety_margin_kib"] >= 192 * 1024,
            "RAM budget archive or safety reserve mismatch")
    active = "\n".join(line for line in init.splitlines() if not line.lstrip().startswith("#"))
    for marker in ('[ "${actual_sha}" != "${EXPECTED_ROOTFS_SHA256}" ]', "RB_STAGE_06_SHA256_MISMATCH",
                   'rm -f "${ROOTFS_TAR}"', "mount -t tmpfs", "99-cyberdeck-no-automount-emmc.rules",
                   'KERNEL=="mmcblk0*", ENV{UDISKS_IGNORE}="1", ENV{SYSTEMD_READY}="0"',
                   'rb_check_memory_budget || rb_safe_halt "insufficient_ram"', "switch_root"):
        require(marker in active, f"RAM-only init guard missing: {marker}")
    require(not re.search(r"\b(?:fastboot|mkfs(?:\.[\w-]+)?|dd)\s+", active), "unsafe command in initramfs init")
    root_checks = verify_rootfs(directory / ROOTFS)
    # Legacy Phase16 bundles remain readable; new branded bundles must use matching firstboot bytes.
    if release.get("display_name") == "CyberspaceOS":
        require(root.get("display_name") == "CyberspaceOS", "branded rootfs manifest identity mismatch")
        require(root_checks["firstboot_sha256"] == members["etc/cyberdeck-overlay/cyberdeck-firstboot"][1].hex(), "stale initramfs firstboot differs from current rootfs firstboot binary")
    return {"result": "PASS", "scope": "artifact-integrity-and-static-RAM-only-gates",
            "physical_boot": "NOT_TESTED", "boot_sha256": sums[BOOT], "rootfs_sha256": sums[ROOTFS],
            "peak_required_kib": peak, "checksummed_artifacts": len(sums), **root_checks}


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("directory", type=Path, help="extracted Phase 16 release directory")
    args = parser.parse_args()
    try:
        report = validate(args.directory)
    except (OSError, ValueError, TypeError, KeyError, EOFError, tarfile.TarError) as exc:
        print(json.dumps({"result": "FAIL", "error": str(exc), "physical_boot": "NOT_TESTED"}), file=sys.stderr)
        return 1
    print(json.dumps(report, indent=2))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
