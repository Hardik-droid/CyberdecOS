#!/usr/bin/env python3
"""Phase14Final.py — Unified Windows host launcher for CyberDeck OS Phase 14.

Features (zero hardcoded artifact IDs or COM ports):
  - doctor   : Check Python, pyserial, ADB/Fastboot availability, and discovered artifacts.
  - prepare  : Auto-discover and SHA-256-verify boot image ZIP/img and Debian rootfs tar.xz.
  - boot     : Temporary RAM boot (`fastboot boot <img >`) ONLY after explicit YES prompt.
               NEVER runs `fastboot flash`, `erase`, `format`, or eMMC writes.
  - transfer : Auto-detect CYBERDECK-RAMBOOT COM port (ignores Bluetooth) and send
               staged 1K -> 1M -> 16M -> ROOTFS (+ optional salted hash) via CDFT v1.
  - dev      : Proxy authenticated CDDV v1 commands (status, health, logs, diagnose,
               list-apps, exec, restart-service, deploy, rollback) via cyberdeck_dev.py.
  - recover  : Print clear RAM-only recovery instructions.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import struct
import subprocess
import sys
import time
import zipfile
import zlib

HERE = Path(__file__).resolve().parent
SEARCH_DIRS = [HERE, Path.cwd(), Path.home() / "Downloads"]
TARGET_ROOTFS_NAME = "rootfs-tablet-arm64.tar.xz"


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(1024 * 1024), b""):
            h.update(chunk)
    return h.hexdigest()


def discover_artifacts() -> tuple[Path | None, Path | None]:
    """Auto-discover latest compatible boot image (or ZIP) and Debian rootfs tar.xz."""
    boot_candidates: list[Path] = []
    rootfs_candidates: list[Path] = []
    for d in SEARCH_DIRS:
        if not d.is_dir():
            continue
        for p in d.glob("cyberdeck-*.img"):
            if "p14" in p.name or "ramboot" in p.name:
                boot_candidates.append(p)
        for p in d.glob("cyberdeck-tbx304l-p14*.zip"):
            if "reports" not in p.name:
                boot_candidates.append(p)
        for p in d.glob(TARGET_ROOTFS_NAME):
            rootfs_candidates.append(p)
        for p in d.glob("cyberdeck-tablet-p14a-rootfs-*.zip"):
            rootfs_candidates.append(p)
    boot_candidates.sort(key=lambda p: p.stat().st_mtime, reverse=True)
    rootfs_candidates.sort(key=lambda p: p.stat().st_mtime, reverse=True)
    return (boot_candidates[0] if boot_candidates else None,
            rootfs_candidates[0] if rootfs_candidates else None)


def verify_and_extract_boot(src: Path, out_dir: Path) -> tuple[Path, str]:
    out_dir.mkdir(parents=True, exist_ok=True)
    if src.suffix.lower() == ".img":
        digest = sha256_file(src)
        return src, digest
    with zipfile.ZipFile(src) as z:
        names = z.namelist()
        manifest = json.loads(z.read("manifest.json").decode("utf-8")) if "manifest.json" in names else {}
        img_name = manifest.get("boot_image") or next((n for n in names if n.endswith(".img")), None)
        if not img_name:
            raise ValueError(f"No .img found inside {src}")
        expected_sha = manifest.get("boot_image_sha256")
        if "SHA256SUMS" in names and not expected_sha:
            for line in z.read("SHA256SUMS").decode("utf-8").splitlines():
                parts = line.split()
                if len(parts) == 2 and parts[1].lstrip("*") == img_name:
                    expected_sha = parts[0]
        img_path = out_dir / img_name
        data = z.read(img_name)
        actual_sha = hashlib.sha256(data).hexdigest()
        if expected_sha and actual_sha != expected_sha.lower():
            raise ValueError(f"SHA-256 mismatch for {img_name}: expected {expected_sha}, got {actual_sha}")
        img_path.write_bytes(data)
        return img_path, actual_sha


def verify_and_extract_rootfs(src: Path, out_dir: Path) -> tuple[Path, str]:
    out_dir.mkdir(parents=True, exist_ok=True)
    if src.name.endswith(".tar.xz"):
        return src, sha256_file(src)
    with zipfile.ZipFile(src) as z:
        names = z.namelist()
        expected_sha = None
        if "SHA256SUMS" in names:
            for line in z.read("SHA256SUMS").decode("utf-8").splitlines():
                parts = line.split()
                if len(parts) == 2 and parts[1].lstrip("*") == TARGET_ROOTFS_NAME:
                    expected_sha = parts[0]
        data = z.read(TARGET_ROOTFS_NAME)
        actual_sha = hashlib.sha256(data).hexdigest()
        if expected_sha and actual_sha != expected_sha.lower():
            raise ValueError(f"SHA-256 mismatch for {TARGET_ROOTFS_NAME}: expected {expected_sha}, got {actual_sha}")
        out_path = out_dir / TARGET_ROOTFS_NAME
        out_path.write_bytes(data)
        return out_path, actual_sha


def find_com_port_by_serial(serial_substr: str, wait_secs: int = 120) -> str:
    if os.name != "nt":
        raise RuntimeError("Windows PnP discovery requires Windows; pass --port explicitly.")
    ps = (
        "$ErrorActionPreference='Stop';"
        "Get-PnpDevice -PresentOnly -Class Ports -ErrorAction SilentlyContinue | ForEach-Object {"
        " if ($_.Status -eq 'OK' -and $_.InstanceId -like 'USB\\VID_1D6B&PID_0104*') {"
        "  $p = (Get-PnpDeviceProperty -InstanceId $_.InstanceId -KeyName DEVPKEY_Device_Parent).Data;"
        f"  if (($p -like '*{serial_substr}*' -or $_.InstanceId -like '*{serial_substr}*') -and $_.FriendlyName -match '\\((COM[0-9]+)\\)') {{ $Matches[1] }}"
        " }"
        "}"
    )
    deadline = time.monotonic() + wait_secs
    while time.monotonic() < deadline:
        out = subprocess.check_output(
            ["powershell.exe", "-NoProfile", "-NonInteractive", "-Command", ps],
            timeout=15,
        ).split()
        if len(out) > 1:
            raise RuntimeError(f"Ambiguous {serial_substr} COM ports: {out}")
        if out and re.fullmatch(rb"COM[0-9]+", out[0]):
            return out[0].decode("ascii")
        time.sleep(1)
    raise TimeoutError(f"No {serial_substr} USB port detected within {wait_secs}s (Bluetooth ports ignored).")


def det_pattern(length: int) -> bytes:
    buf = bytearray(length)
    state = 0x14B00001
    for i in range(length):
        state ^= (state << 13) & 0xFFFFFFFF
        state ^= (state >> 17) & 0xFFFFFFFF
        state ^= (state << 5) & 0xFFFFFFFF
        buf[i] = state & 0xFF
    return bytes(buf)


def cdft_send(port, stage_id: int, name: str, data: bytes, flags: int = 0) -> None:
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
            raise RuntimeError(f"Unexpected response header: {rhdr.hex()}")
        body = exact(resp_len)
        if (zlib.crc32(rhdr[:12] + body) & 0xFFFFFFFF) != struct.unpack("<I", rhdr[12:])[0]:
            raise RuntimeError("Response CRC mismatch")
        return body

    hello = struct.pack("<BB2xIQ32s", stage_id, flags, 4096, len(data), digest)
    st, chunk, limit = struct.unpack("<IIQ", xchg(1, 0, hello, 16))
    if st != 0 or len(data) > limit:
        raise RuntimeError(f"{name} HELLO rejected: status={st} limit={limit}")
    seq = 0
    for off in range(0, len(data), chunk):
        blk = data[off : off + chunk]
        for attempt in range(5):
            st, pos = struct.unpack("<IQ", xchg(2, seq, blk, 12))
            if st == 3 and pos == off and attempt < 4:
                continue
            if st != 0 or pos != off + len(blk):
                raise RuntimeError(f"{name} ACK error at {off}: status={st} pos={pos}")
            break
        seq += 1
        if seq % 512 == 0 or off + len(blk) >= len(data):
            print(f"[{name}] {100.0 * (off + len(blk)) / len(data):5.1f}%", flush=True)
    st, vlen, vsha = struct.unpack("<IQ32s", xchg(3, seq, b"", 44))
    if (st, vlen, vsha) != (0, len(data), digest):
        raise RuntimeError(f"{name} VERIFY FAILED: status={st} len={vlen}/{len(data)}")
    print(f"[{name}] VERIFIED PASS ({vlen} bytes, sha256={vsha.hex()[:16]}...)", flush=True)


def print_recovery() -> None:
    print(
        "=== CYBERDECK OS RAM-ONLY RECOVERY ===\n"
        "- Internal eMMC is NEVER modified (allow_flash=false).\n"
        "- Hold Power for 10-15 seconds to clear volatile RAM and reboot to stock Android/lk2nd.\n"
        "- Hold Power + Volume Down to re-enter fastboot bootloader.\n"
        "- Keep verified rollback boot image (p14b-b07) available alongside this launcher.\n"
    )


def main() -> int:
    ap = argparse.ArgumentParser(description="CyberDeck OS Phase 14 Unified Windows Launcher")
    sub = ap.add_subparsers(dest="cmd", required=True)
    sub.add_parser("doctor")
    p_prep = sub.add_parser("prepare")
    p_prep.add_argument("--boot", type=Path, default=None)
    p_prep.add_argument("--rootfs", type=Path, default=None)
    p_prep.add_argument("--out", type=Path, default=HERE / "p14-ready")
    p_boot = sub.add_parser("boot")
    p_boot.add_argument("--image", type=Path, default=None)
    p_tr = sub.add_parser("transfer")
    p_tr.add_argument("--port", default="")
    p_tr.add_argument("--rootfs", type=Path, default=None)
    p_dev = sub.add_parser("dev")
    p_dev.add_argument("dev_args", nargs=argparse.REMAINDER)
    sub.add_parser("recover")
    args = ap.parse_args()

    if args.cmd == "recover":
        print_recovery()
        return 0

    if args.cmd == "doctor":
        boot, rootfs = discover_artifacts()
        print("Python:", sys.version.split()[0])
        try:
            import serial  # type: ignore  # noqa: F401
            print("pyserial: OK")
        except ImportError:
            print("pyserial: MISSING (run: py -3 -m pip install pyserial)")
        print("adb:", shutil.which("adb") or "NOT FOUND")
        print("fastboot:", shutil.which("fastboot") or "NOT FOUND")
        print("discovered_boot:", boot or "NONE")
        print("discovered_rootfs:", rootfs or "NONE")
        return 0

    if args.cmd == "prepare":
        d_boot, d_root = discover_artifacts()
        b_src = args.boot or d_boot
        r_src = args.rootfs or d_root
        if not b_src or not r_src:
            sys.exit("STOP: Missing boot image or rootfs. Pass --boot and --rootfs or place beside Phase14Final.py.")
        b_out, b_sha = verify_and_extract_boot(b_src, args.out)
        r_out, r_sha = verify_and_extract_rootfs(r_src, args.out)
        print(f"READY boot={b_out} sha256={b_sha}")
        print(f"READY rootfs={r_out} sha256={r_sha}")
        return 0

    if args.cmd == "boot":
        fb = shutil.which("fastboot")
        if not fb:
            sys.exit("STOP: fastboot not found in PATH.")
        d_boot, _ = discover_artifacts()
        img = args.image or d_boot
        if not img or img.suffix.lower() != ".img":
            sys.exit("STOP: Pass --image <verified.img> (run 'prepare' first if using a ZIP).")
        print(f"About to run TEMPORARY RAM BOOT ONLY (NO FLASH, NO eMMC WRITE):\n  {fb} boot {img}")
        ans = input("Type YES to confirm temporary RAM boot: ").strip()
        if ans != "YES":
            print("Aborted by user.")
            return 1
        return subprocess.call([fb, "boot", str(img)])

    if args.cmd == "transfer":
        import serial  # type: ignore

        _, d_root = discover_artifacts()
        r_src = args.rootfs or d_root
        if not r_src:
            sys.exit("STOP: Missing rootfs tar.xz or ZIP.")
        if r_src.suffix.lower() == ".zip":
            r_src, _ = verify_and_extract_rootfs(r_src, HERE / "p14-ready")
        root_bytes = r_src.read_bytes()
        port = args.port or find_com_port_by_serial("CYBERDECK-RAMBOOT", wait_secs=240)
        print(f"Opening {port} for CDFT v1 staged transfer ({len(root_bytes)} byte rootfs)...")
        with serial.Serial(port, 115200, timeout=45, write_timeout=15) as link:
            link.dtr = link.rts = True
            for sid, name, buf in [
                (1, "1K", det_pattern(1024)),
                (2, "1M", det_pattern(1024 * 1024)),
                (3, "16M", det_pattern(16 * 1024 * 1024)),
                (4, "ROOTFS", root_bytes),
            ]:
                time.sleep(0.5)
                cdft_send(link, sid, name, buf)
        print("Transfer complete! Tablet will extract and switch_root into Debian.")
        return 0

    if args.cmd == "dev":
        helper = HERE / "cyberdeck_dev.py"
        if not helper.is_file():
            helper = HERE.parent / "scripts" / "windows" / "cyberdeck_dev.py"
        if not helper.is_file():
            sys.exit("STOP: cyberdeck_dev.py not found.")
        return subprocess.call([sys.executable, str(helper), *args.dev_args])

    return 2


if __name__ == "__main__":
    raise SystemExit(main())
