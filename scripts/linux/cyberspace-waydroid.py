#!/usr/bin/env python3
"""Opt-in offline initializer and guarded Waydroid lifecycle for TB-X304L.
No downloads, no mount/format/flash commands, no Google account handling.
"""
import argparse
import configparser
import hashlib
import json
import os
from pathlib import Path
import platform
import re
import stat
import subprocess

IMAGES = Path("/etc/waydroid-extra/images")
STATE = Path("/var/lib/waydroid")
USER_STATE = Path("/home/cyber/.local/share/waydroid")
READY = Path("/run/cyberspace-android-ready")
VERSION = "1.6.3+ds-3~bpo13+1"
KERNEL_RELEASE = "7.1.3-cyberdeck-tbx304l-gapps-exp"
MIN_MEM_KIB = 1280 * 1024  # conservative experiment threshold, not official or measured
MIN_FREE = 2 * 1024**3  # separate from already present image pair


class Blocked(ValueError):
    pass


def require(condition, message):
    if not condition:
        raise Blocked(message)


def run(args, timeout=20):
    return subprocess.run(args, check=True, timeout=timeout,
                          stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True).stdout


def hash_file(path):
    with path.open("rb") as fd:
        return hashlib.file_digest(fd, "sha256").hexdigest()


def verify_pair(directory):
    manifest = directory / "manifest.json"
    require(manifest.is_file() and not manifest.is_symlink(), "missing trusted manifest.json")
    doc = json.loads(manifest.read_text())
    require(doc.get("arch") == "arm64", "manifest must declare arm64")
    require(doc.get("system_type") in {"VANILLA", "GAPPS"}, "unsupported image variant")
    require(isinstance(doc.get("provenance"), str) and len(doc["provenance"].strip()) >= 12, "provenance missing")
    require(doc.get("authorized") is True, "explicit lawful image authorization required")
    require(set(doc.get("images", {})) == {"system.img", "vendor.img"}, "exact image pair required")
    for name in ("system.img", "vendor.img"):
        path = directory / name
        entry = doc["images"][name]
        require(path.is_file() and not path.is_symlink(), f"missing or unsafe {name}")
        info = path.stat()
        require(stat.S_ISREG(info.st_mode) and info.st_size > 0, f"not regular image: {name}")
        require(type(entry.get("bytes")) is int and info.st_size == entry["bytes"], f"byte size mismatch: {name}")
        checksum = entry.get("sha256")
        require(isinstance(checksum, str) and re.fullmatch(r"[a-f0-9]{64}", checksum), f"invalid expected SHA: {name}")
        require(hash_file(path) == checksum, f"SHA-256 mismatch: {name}")
        # Reject archive/Android sparse images: Waydroid expects raw mountable images.
        with path.open("rb") as fd:
            first = fd.read(4)
            fd.seek(1080); ext4 = fd.read(2)
            fd.seek(1024); erofs = fd.read(4)
        require(first != b"\x3a\xff\x26\xed" and (ext4 == b"\x53\xef" or erofs == b"\xe2\xe1\xf5\xe0"),
                f"{name} is not a supported raw ext4/EROFS filesystem image")
    return doc


def checked_external_mounts(mounts, sysfs, sd_type=lambda disk: None):
    """Require three distinct bind mounts from one explicitly external volume."""
    seen = set()
    devices = set()
    for dest, readonly in ((IMAGES, True), (STATE, False), (USER_STATE, False)):
        matches = [m for m in mounts if m.get("target") == str(dest)]
        require(len(matches) == 1, f"{dest} must already be a separate mountpoint")
        m = matches[0]
        dev = m.get("maj:min", "")
        require(re.fullmatch(r"\d+:\d+", dev), f"unknown block identity: {dest}")
        real = sysfs(dev)
        require(real is not None, f"not a physical block filesystem: {dest}")
        parts = Path(real).parts
        require(not any(re.fullmatch(r"mmcblk0(?:p\d+|boot\d+|rpmb)?", x) for x in parts),
                "internal eMMC prohibited")
        usb = any(re.fullmatch(r"usb\d+", x) for x in parts)
        sd_disk = next((x for x in parts if re.fullmatch(r"mmcblk[1-9]\d*", x)), None)
        removable_sd = sd_disk is not None and sd_type(sd_disk) == "SD"
        require(usb or removable_sd, f"unverified external block ancestry: {dest}")
        require(m.get("fstype") in {"ext4", "xfs"}, f"unsupported filesystem: {dest}")
        opts = set(m.get("options", "").split(","))
        require(("ro" if readonly else "rw") in opts, f"incorrect mount mode: {dest}")
        fsroot = m.get("fsroot")
        require(isinstance(fsroot, str) and fsroot.startswith("/") and fsroot != "/" and fsroot not in seen,
                "mountpoints need distinct volume subdirectories")
        require(not any(fsroot.startswith(x + "/") or x.startswith(fsroot + "/") for x in seen),
                "mountpoint subdirectories must not overlap")
        seen.add(fsroot)
        devices.add(dev)
    require(len(devices) == 1, "three mounts must share one verified external filesystem")
    for m in mounts:
        real = sysfs(m.get("maj:min", "")) if re.fullmatch(r"\d+:\d+", m.get("maj:min", "")) else None
        require(not real or not any(re.fullmatch(r"mmcblk0(?:p\d+|boot\d+|rpmb)?", x) for x in Path(real).parts),
                "internal eMMC already mounted; stop experiment")


def live_mounts():
    doc = json.loads(run(["/usr/bin/findmnt", "--json", "--list", "--output", "TARGET,MAJ:MIN,FSTYPE,OPTIONS,FSROOT"]))
    def sysfs(dev):
        p = Path("/sys/dev/block") / dev
        return str(p.resolve(strict=True)) if p.exists() else None
    def sd_type(disk):
        path = Path("/sys/class/block") / disk / "device/type"
        return path.read_text().strip() if path.is_file() else None
    checked_external_mounts(doc["filesystems"], sysfs, sd_type)
    for p in (IMAGES, STATE, USER_STATE):
        require(p.resolve(strict=True) == p, f"symlink path forbidden: {p}")
    require(os.stat(STATE).st_uid == 0, "state mount must be root-owned")
    for p in (IMAGES, IMAGES/"manifest.json", IMAGES/"system.img", IMAGES/"vendor.img"):
        s = p.stat()
        require(s.st_uid == 0 and not s.st_mode & 0o022, "image inputs must be root-owned, not group/world writable")
    space = os.statvfs(STATE)
    require(space.f_bavail * space.f_frsize >= MIN_FREE, "external filesystem needs >=2GiB available beyond images")


def live_preflight():
    require(os.geteuid() == 0, "root administrator required; no privilege bypass")
    require(platform.machine() == "aarch64", "experimental target must be ARM64 (not x86 cloud)")
    require(platform.release() == KERNEL_RELEASE, "exact audited experimental kernel required")
    model = Path("/proc/device-tree/model")
    require(model.exists() and any(x in model.read_text(errors="ignore").lower() for x in ("tb-x304", "tbx304")),
            "exact Lenovo target was not identified")
    filesystems = Path("/proc/filesystems").read_text()
    require(re.search(r"\bbinder\b", filesystems) or all(Path("/dev/"+x).exists() for x in ("binder","hwbinder","vndbinder")),
            "Binder kernel support missing/inactive")
    require("overlay" in filesystems and Path("/dev/loop-control").exists(), "OverlayFS/loop device unavailable")
    require(Path("/sys/fs/cgroup/cgroup.controllers").exists(), "cgroup2 unavailable")
    mem = re.search(r"^MemAvailable:\s+(\d+) kB", Path("/proc/meminfo").read_text(), re.M)
    require(mem is not None and int(mem[1]) >= MIN_MEM_KIB, "insufficient live RAM: 1280MiB post-boot reserve required")
    for binary in ("/usr/bin/waydroid","/usr/bin/lxc-start","/usr/sbin/nft","/usr/sbin/dnsmasq","/usr/bin/unshare"):
        require(Path(binary).is_file(), f"required runtime missing: {binary}")
    require(run(["/usr/bin/dpkg-query","-W","-f=${Version}","waydroid"]).strip() == VERSION, "unreviewed Waydroid version")
    # Waydroid's upstream network script modifies its own lxc table and
    # bridge. Refuse collision with pre-existing host/container resources.
    tables = run(["/usr/sbin/nft","list","tables"])
    require(not re.search(r"(?m)^table (?:ip|ip6|inet) lxc\s*$", tables),
            "existing lxc firewall table; refusing collision")
    require(not Path("/sys/class/net/waydroid0").exists(), "existing waydroid bridge; stop experiment")
    live_mounts()
    require(not any((Path("/usr/share/waydroid-extra/images")/name).exists() for name in ("system.img","vendor.img")),
            "competing preinstalled image path")
    return verify_pair(IMAGES)


def verified_config():
    path = STATE / "waydroid.cfg"
    require(path.is_file() and not path.is_symlink(), "Waydroid not initialized by administrator")
    config = configparser.ConfigParser()
    config.read(path)
    require(config.has_section("waydroid"), "missing Waydroid config")
    cfg = config["waydroid"]
    require(cfg.get("arch") == "arm64" and cfg.get("images_path") == str(IMAGES), "unreviewed init configuration")
    require(cfg.get("system_ota") == "None" and cfg.get("vendor_ota") == "None",
            "network OTA configured; refusing startup")


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("action", choices=["pair", "preflight", "initialize", "start", "service-check", "stop"])
    p.add_argument("--directory", type=Path, help="only for read-only pair verification")
    p.add_argument("--confirm-experimental", action="store_true")
    a = p.parse_args()
    try:
        if a.action == "pair":
            require(a.directory is not None, "--directory required")
            doc = verify_pair(a.directory)
            print(json.dumps({"status":"PAIR_HASH_AND_MAGIC_PASS", "type":doc["system_type"], "runtime":"NOT_TESTED"}))
            return 0
        require(a.directory is None, "custom runtime directory forbidden")
        if a.action == "stop":
            require(os.geteuid() == 0, "administrator required")
            run(["/usr/bin/systemctl","stop","waydroid-container.service"],timeout=45)
            READY.unlink(missing_ok=True)
            print("STOPPED; external mounts remain untouched")
            return 0
        doc = live_preflight()
        if a.action == "preflight":
            print("PASS: prerequisites only; Android/GApps NOT_TESTED")
            return 0
        if a.action == "initialize":
            require(a.confirm_experimental, "explicit experimental initialization required")
            require(not (STATE/"waydroid.cfg").exists(), "already initialized; no reset or force")
            # Network namespace prevents any fallback HTTP retrieval. Do not remove
            # this isolation or use -f. Both images must be in exact preinstalled path.
            print(run(["/usr/bin/unshare","--net","--","/usr/bin/waydroid","init","-s",doc["system_type"],
                       "-c","http://127.0.0.1:9","-v","http://127.0.0.1:9"],timeout=300))
            verified_config()
            print("INITIALIZED OFFLINE; Android/GApps NOT_TESTED")
            return 0
        verified_config()
        if a.action == "service-check":
            require(READY.is_file() and not READY.is_symlink() and READY.stat().st_uid == 0,
                    "missing explicit per-boot administrator start marker")
            return 0
        require(a.confirm_experimental, "explicit experimental start required")
        require(not READY.exists() and not READY.is_symlink(), "already authorized this boot; stop first")
        fd = os.open(READY, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600)
        os.close(fd)
        try:
            run(["/usr/bin/systemctl","start","waydroid-container.service"],timeout=300)
            run(["/usr/bin/systemctl","is-active","waydroid-container.service"])
        except Exception:
            READY.unlink(missing_ok=True)
            try:
                run(["/usr/bin/systemctl","stop","waydroid-container.service"],timeout=45)
            except Exception:
                print("Service may still be stopping; do not detach external storage")
            raise
        print("CONTAINER SERVICE STARTED; Android boot, GUI and GApps NOT_TESTED")
        return 0
    except (Blocked, OSError, ValueError, KeyError, TypeError, subprocess.SubprocessError) as e:
        print(f"BLOCKED: {e}")
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
