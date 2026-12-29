#!/usr/bin/env python3
"""Phase15Final.py — Standalone Windows 11 launcher for CyberspaceOS Phase 16 (legacy filename preserved).

Requirements: Python 3 + pyserial + fastboot (NO WSL, NO Docker, NO OTG, NO keyboard).
Safety: allow_flash=false. NEVER executes fastboot flash, erase, format, or eMMC writes.
Rollback: Keep p14b-b07 ZIP (artifact 17710061171) beside this launcher.

Commands:
  doctor   : Check Python, pyserial, fastboot, and discovered Phase 15 / boot artifacts.
  prepare  : Safe ZIP extraction (rejects traversal/symlinks) + SHA-256 verification.
  boot     : Temporary RAM boot (`fastboot boot <img>`) after SHA-256 check + explicit YES.
  transfer : Auto-detect CYBERDECK-RAMBOOT COM port (ignores Bluetooth) and send
             staged 1K -> 1M -> 16M -> rootfs-tablet-arm64-v2.tar.xz via CDFT v1.
  recover  : Print RAM-only recovery instructions.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import stat
import struct
import subprocess
import sys
import time
import zipfile
import zlib

HERE = Path(__file__).resolve().parent
SEARCH_DIRS = [Path(r"D:\tab\releases\current"), HERE, Path.cwd(), Path.home() / "Downloads"]
ROOTFS_V2_NAME = "rootfs-tablet-arm64-v2.tar.xz"
SHA256_RE = re.compile(r"^[0-9a-f]{64}$")


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(1024 * 1024), b""):
            h.update(chunk)
    return h.hexdigest()


def safe_zip_dest(z: zipfile.ZipFile, name: str, out_dir: Path) -> Path:
    if not name or "\\" in name or name.startswith("/") or ":" in name:
        raise ValueError(f"Unsafe ZIP member rejected: {name!r}")
    if any(p in ("", ".", "..") for p in name.split("/")):
        raise ValueError(f"ZIP path traversal rejected: {name!r}")
    if ((z.getinfo(name).external_attr >> 16) & 0o170000) == stat.S_IFLNK:
        raise ValueError(f"ZIP symlink rejected: {name!r}")
    base = out_dir.resolve()
    dest = (base / name).resolve()
    if dest != base and base not in dest.parents:
        raise ValueError(f"ZIP member escapes target dir: {name!r}")
    return dest


def lookup_sha(path: Path) -> str | None:
    sums = path.parent / "SHA256SUMS"
    if sums.is_file():
        for line in sums.read_text(encoding="utf-8", errors="replace").splitlines():
            parts = line.split()
            if len(parts) == 2 and parts[1].lstrip("*") == path.name and SHA256_RE.match(parts[0].lower()):
                return parts[0].lower()
    for mf_name in ("manifest-v2.json", "manifest.json"):
        mf = path.parent / mf_name
        if mf.is_file():
            try:
                doc = json.loads(mf.read_text(encoding="utf-8"))
                if doc.get("rootfs") == path.name and doc.get("sha256"):
                    return str(doc["sha256"]).lower()
                if doc.get("boot_image") == path.name and doc.get("boot_image_sha256"):
                    return str(doc["boot_image_sha256"]).lower()
            except (ValueError, OSError):
                pass
    return None


def verify_sha(path: Path, expected: str | None, allow_unverified: bool) -> str:
    actual = sha256_file(path)
    target = expected.lower() if expected else lookup_sha(path)
    if target:
        if not SHA256_RE.match(target) or actual != target:
            raise ValueError(f"SHA-256 mismatch for {path.name}: expected {target}, got {actual}")
        return actual
    if not allow_unverified:
        raise ValueError(f"No SHA-256 found for {path.name}; supply --expected-*-sha256 or SHA256SUMS.")
    return actual


def discover() -> tuple[Path | None, Path | None]:
    boots, roots = [], []
    for d in SEARCH_DIRS:
        if not d.is_dir():
            continue
        boots.extend(p for p in d.glob("cyberdeck-*.img") if "p14" in p.name or "p15" in p.name or "p16" in p.name or "ramboot" in p.name)
        boots.extend(p for p in d.glob("cyberdeck-p14-final-tbx304l-*.zip") if "reports" not in p.name)
        boots.extend(p for p in d.glob("cyberdeck-tbx304l-p14*.zip") if "reports" not in p.name)
        roots.extend(d.glob(ROOTFS_V2_NAME))
        roots.extend(d.glob("cyberdeck-p15-arm64-*.zip"))
        roots.extend(d.glob("cyberdeck-p16-arm64-*.zip"))
    boots.sort(key=lambda p: p.stat().st_mtime, reverse=True)
    roots.sort(key=lambda p: p.stat().st_mtime, reverse=True)
    return (boots[0] if boots else None, roots[0] if roots else None)


def extract_verified(src: Path, target_pred, out_dir: Path, expected: str | None, allow_unverified: bool) -> tuple[Path, str]:
    out_dir.mkdir(parents=True, exist_ok=True)
    if src.suffix.lower() != ".zip":
        return src, verify_sha(src, expected, allow_unverified)
    with zipfile.ZipFile(src) as z:
        names = z.namelist()
        member = next((n for n in names if target_pred(n)), None)
        if not member:
            raise ValueError(f"Expected payload not found inside {src}")
        exp = expected
        if not exp and "SHA256SUMS" in names:
            for line in z.read("SHA256SUMS").decode("utf-8", errors="replace").splitlines():
                parts = line.split()
                if len(parts) == 2 and parts[1].lstrip("*") == member:
                    exp = parts[0].lower()
        if not exp and "manifest-v2.json" in names and member == ROOTFS_V2_NAME:
            exp = str(json.loads(z.read("manifest-v2.json").decode("utf-8")).get("sha256", "")).lower() or None
        if not exp and "manifest.json" in names and member.endswith(".img"):
            exp = str(json.loads(z.read("manifest.json").decode("utf-8")).get("boot_image_sha256", "")).lower() or None
        data = z.read(member)
        actual = hashlib.sha256(data).hexdigest()
        if exp and actual != exp.lower():
            raise ValueError(f"SHA-256 mismatch for {member}: expected {exp}, got {actual}")
        if not exp and not allow_unverified:
            raise ValueError(f"No SHA-256 digest found inside {src} for {member}")
        dest = safe_zip_dest(z, member, out_dir)
        dest.parent.mkdir(parents=True, exist_ok=True)
        tmp = dest.with_suffix(dest.suffix + ".tmp")
        tmp.write_bytes(data)
        os.replace(tmp, dest)
        return dest, actual


def find_com_port(serial_tag: str = "CYBERDECK-RAMBOOT", wait_secs: int = 240) -> str:
    if os.name != "nt":
        raise RuntimeError("Auto-discovery requires Windows; pass --port explicitly.")
    ps = (
        "$ErrorActionPreference='Stop';"
        "Get-PnpDevice -PresentOnly -Class Ports -ErrorAction SilentlyContinue | ForEach-Object {"
        " if ($_.Status -eq 'OK' -and $_.InstanceId -like 'USB\\VID_1D6B&PID_0104*') {"
        "  $p = (Get-PnpDeviceProperty -InstanceId $_.InstanceId -KeyName DEVPKEY_Device_Parent).Data;"
        f"  if (($p -like '*{serial_tag}*' -or $_.InstanceId -like '*{serial_tag}*') -and $_.FriendlyName -match '\\((COM[0-9]+)\\)') {{ $Matches[1] }}"
        " }"
        "}"
    )
    deadline = time.monotonic() + wait_secs
    while time.monotonic() < deadline:
        out = subprocess.check_output(["powershell.exe", "-NoProfile", "-NonInteractive", "-Command", ps], timeout=15).split()
        if len(out) == 1 and re.fullmatch(rb"COM[0-9]+", out[0]):
            return out[0].decode("ascii")
        if len(out) > 1:
            raise RuntimeError(f"Ambiguous COM ports: {out}")
        time.sleep(1)
    raise TimeoutError(f"No {serial_tag} USB port detected within {wait_secs}s (Bluetooth ignored).")


def det_pattern(length: int) -> bytes:
    buf = bytearray(length)
    s = 0x14B00001
    for i in range(length):
        s ^= (s << 13) & 0xFFFFFFFF
        s ^= (s >> 17) & 0xFFFFFFFF
        s ^= (s << 5) & 0xFFFFFFFF
        buf[i] = s & 0xFF
    return bytes(buf)


def cdft_send(port, stage_id: int, name: str, data: bytes) -> None:
    digest = hashlib.sha256(data).digest()

    def exact(n: int) -> bytes:
        out = bytearray()
        while len(out) < n:
            b = port.read(n - len(out))
            if not b:
                raise EOFError(f"USB timeout/disconnect during {name}")
            out.extend(b)
        return bytes(out)

    def xchg(op: int, seq: int, payload: bytes, resp_len: int) -> bytes:
        hdr12 = struct.pack("<4sBBHI", b"CDFT", 1, op, len(payload), seq)
        crc = zlib.crc32(hdr12 + payload) & 0xFFFFFFFF
        port.write(hdr12 + struct.pack("<I", crc) + payload)
        port.flush()
        rhdr = exact(16)
        if struct.unpack("<4sBBHI", rhdr[:12]) != (b"CDFT", 1, 0x80 | op, resp_len, seq):
            raise RuntimeError(f"Bad response header: {rhdr.hex()}")
        body = exact(resp_len)
        if (zlib.crc32(rhdr[:12] + body) & 0xFFFFFFFF) != struct.unpack("<I", rhdr[12:])[0]:
            raise RuntimeError("Response CRC mismatch")
        return body

    hello = struct.pack("<BB2xIQ32s", stage_id, 0, 4096, len(data), digest)
    st, chunk, limit = struct.unpack("<IIQ", xchg(1, 0, hello, 16))
    if st != 0 or len(data) > limit:
        raise RuntimeError(f"{name} HELLO rejected: status={st} limit={limit}")
    seq = 0
    for off in range(0, len(data), chunk):
        blk = data[off : off + chunk]
        st, pos = struct.unpack("<IQ", xchg(2, seq, blk, 12))
        if st != 0 or pos != off + len(blk):
            raise RuntimeError(f"{name} ACK error at {off}: status={st} pos={pos}")
        seq += 1
        if seq % 512 == 0 or off + len(blk) >= len(data):
            print(f"[{name}] {100.0 * (off + len(blk)) / len(data):5.1f}%", flush=True)
    st, vlen, vsha = struct.unpack("<IQ32s", xchg(3, seq, b"", 44))
    if (st, vlen, vsha) != (0, len(data), digest):
        raise RuntimeError(f"{name} VERIFY FAILED: {st} {vlen}/{len(data)}")
    print(f"[{name}] VERIFIED PASS ({vlen} bytes)", flush=True)


def find_fastboot() -> str | None:
    found = shutil.which("fastboot")
    if found:
        return found
    for cand in (
        Path(r"D:\tab\platform-tools-latest-windows\platform-tools\fastboot.exe"),
        Path(r"D:\tab\platform-tools-latest-windows\fastboot.exe"),
    ):
        if cand.is_file():
            return str(cand)
    return None


def main() -> int:
    ap = argparse.ArgumentParser(description="CyberspaceOS Phase 16 Standalone Windows Launcher")
    sub = ap.add_subparsers(dest="cmd", required=True)
    sub.add_parser("doctor")
    pp = sub.add_parser("prepare")
    pp.add_argument("--boot", type=Path)
    pp.add_argument("--rootfs", type=Path)
    pp.add_argument("--expected-boot-sha256")
    pp.add_argument("--expected-rootfs-sha256")
    pp.add_argument("--allow-unverified", action="store_true")
    pp.add_argument("--out", type=Path, default=HERE / "p15-ready")
    pb = sub.add_parser("boot")
    pb.add_argument("--image", type=Path)
    pb.add_argument("--expected-sha256")
    pb.add_argument("--allow-unverified", action="store_true")
    pt = sub.add_parser("transfer")
    pt.add_argument("--rootfs", type=Path)
    pt.add_argument("--port", default="")
    pt.add_argument("--expected-sha256")
    pt.add_argument("--allow-unverified", action="store_true")
    sub.add_parser("recover")
    args = ap.parse_args()

    if args.cmd == "recover":
        print(
            "=== CYBERSPACEOS RAM-ONLY RECOVERY ===\n"
            "- Internal eMMC is NEVER modified (allow_flash=false).\n"
            "- Hold Power 10-15s to clear volatile RAM and reboot to Android / lk2nd.\n"
            "- Hold Power + Volume Down to enter fastboot bootloader.\n"
            "- Keep verified rollback p14b-b07 (artifact 17710061171) beside this launcher.\n"
        )
        return 0
    if args.cmd == "doctor":
        b, r = discover()
        print("Python:", sys.version.split()[0])
        try:
            import serial  # type: ignore  # noqa: F401
            print("pyserial: OK")
        except ImportError:
            print("pyserial: MISSING (run: py -3 -m pip install pyserial)")
        print("fastboot:", find_fastboot() or "NOT FOUND")
        print("discovered_boot:", b or "NONE")
        print("discovered_rootfs:", r or "NONE")
        return 0
    if args.cmd == "prepare":
        db, dr = discover()
        bs, rs = args.boot or db, args.rootfs or dr
        if not bs or not rs:
            sys.exit("STOP: Missing boot image or rootfs v2 ZIP/file.")
        bo, bsha = extract_verified(bs, lambda n: n.endswith(".img"), args.out, args.expected_boot_sha256, args.allow_unverified)
        ro, rsha = extract_verified(rs, lambda n: n == ROOTFS_V2_NAME, args.out, args.expected_rootfs_sha256, args.allow_unverified)
        if bo.parent.resolve() == args.out.resolve() and ro.parent.resolve() == args.out.resolve():
            sums = args.out / "SHA256SUMS"
            sums.write_text(f"{bsha}  {bo.name}\n{rsha}  {ro.name}\n", encoding="utf-8")
        print(f"READY boot={bo} sha256={bsha}\nREADY rootfs={ro} sha256={rsha}")
        return 0
    if args.cmd == "boot":
        fb = find_fastboot()
        if not fb:
            sys.exit("STOP: fastboot not found in PATH.")
        db, _ = discover()
        img = args.image or db
        if not img or img.suffix.lower() != ".img":
            sys.exit("STOP: Pass --image <extracted.img> (run 'prepare' first).")
        sha = verify_sha(img, args.expected_sha256, args.allow_unverified)
        print(f"Verified SHA-256: {sha}\nAbout to run TEMPORARY RAM BOOT ONLY:\n  {fb} boot {img}")
        if input("Type YES to confirm temporary RAM boot: ").strip() != "YES":
            print("Aborted.")
            return 1
        return subprocess.call([fb, "boot", str(img)])
    if args.cmd == "transfer":
        import serial  # type: ignore

        _, dr = discover()
        rsrc = args.rootfs or dr
        if not rsrc:
            sys.exit("STOP: Missing rootfs-tablet-arm64-v2.tar.xz or p15 ZIP.")
        if rsrc.suffix.lower() == ".zip":
            rsrc, _ = extract_verified(rsrc, lambda n: n == ROOTFS_V2_NAME, HERE / "p15-ready", args.expected_sha256, args.allow_unverified)
        else:
            verify_sha(rsrc, args.expected_sha256, args.allow_unverified)
        data = rsrc.read_bytes()
        port = args.port or find_com_port()
        with serial.Serial(port, 115200, timeout=45, write_timeout=15) as link:
            link.dtr = link.rts = True
            for sid, name, buf in [(1, "1K", det_pattern(1024)), (2, "1M", det_pattern(1024 * 1024)), (3, "16M", det_pattern(16 * 1024 * 1024)), (4, "ROOTFS", data)]:
                time.sleep(0.5)
                cdft_send(link, sid, name, buf)
        print("Transfer complete! Tablet will extract RootFS v2 and switch_root into Debian.")
        return 0
    return 2


if __name__ == "__main__":
    raise SystemExit(main())
