#!/usr/bin/env python3
"""Phase14Final.py — Unified Windows host launcher for CyberDeck OS Phase 14.

Features (zero hardcoded artifact IDs or COM ports):
  - doctor   : Check Python, pyserial, ADB/Fastboot availability, and discovered artifacts.
  - prepare  : Auto-discover and SHA-256-verify boot image ZIP/img and Debian rootfs tar.xz.
               Rejects ZIP path traversal/symlinks and unverified standalone files unless
               --expected-sha256 matches or --allow-unverified is explicitly passed.
  - boot     : Temporary RAM boot (`fastboot boot <img>`) ONLY after SHA-256 verification
               and explicit YES prompt. NEVER runs `fastboot flash`, `erase`, or eMMC writes.
  - transfer : Auto-detect CYBERDECK-RAMBOOT COM port (ignores Bluetooth) and send
               staged 1K -> 1M -> 16M -> ROOTFS (+ optional salted hash PROVISION stage)
               via CDFT v1.
  - dev      : Proxy authenticated CDDV v1 commands (status, health, logs, diagnose,
               list-apps, exec, restart-service, deploy, rollback) via cyberdeck_dev.py.
  - recover  : Print clear RAM-only recovery instructions.
"""

from __future__ import annotations

import argparse
import getpass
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
SEARCH_DIRS = [HERE, Path.cwd(), Path.home() / "Downloads"]
TARGET_ROOTFS_NAME = "rootfs-tablet-arm64.tar.xz"
KNOWN_P14A_ROOTFS_SHA256 = "410266f9c9320b6cedab1b189d8f99ff3cdf259789dae16f8b7db3d5b97320bb"
CRYPT_HASH_RE = re.compile(r"^\$(?:y|yescrypt|6|5)\$[A-Za-z0-9./$+=_-]{20,256}$")
SHA256_RE = re.compile(r"^[0-9a-f]{64}$")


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


def _safe_zip_member(z: zipfile.ZipFile, member_name: str, out_dir: Path) -> Path:
    """Validate ZIP member name against path traversal, drive prefixes, and symlinks."""
    if not member_name or "\\" in member_name or member_name.startswith("/") or ":" in member_name:
        raise ValueError(f"Unsafe ZIP member path rejected: {member_name!r}")
    parts = member_name.split("/")
    if any(p in ("", ".", "..") for p in parts):
        raise ValueError(f"ZIP path traversal rejected: {member_name!r}")
    info = z.getinfo(member_name)
    mode = (info.external_attr >> 16) & 0o170000
    if mode == stat.S_IFLNK:
        raise ValueError(f"ZIP symlink rejected: {member_name!r}")
    base = out_dir.resolve()
    dest = (base / member_name).resolve()
    if dest != base and base not in dest.parents:
        raise ValueError(f"ZIP extraction escapes target directory: {member_name!r}")
    return dest


def _lookup_expected_sha256(path: Path) -> str | None:
    """Find expected SHA-256 for a standalone file from sibling SHA256SUMS or manifest.json."""
    name = path.name
    sha_file = path.parent / "SHA256SUMS"
    if sha_file.is_file():
        for line in sha_file.read_text(encoding="utf-8", errors="replace").splitlines():
            parts = line.split()
            if len(parts) == 2 and parts[1].lstrip("*") == name and SHA256_RE.match(parts[0].lower()):
                return parts[0].lower()
    manifest_file = path.parent / "manifest.json"
    if manifest_file.is_file():
        try:
            manifest = json.loads(manifest_file.read_text(encoding="utf-8"))
            if manifest.get("boot_image") == name and manifest.get("boot_image_sha256"):
                cand = str(manifest["boot_image_sha256"]).lower()
                if SHA256_RE.match(cand):
                    return cand
        except (ValueError, OSError):
            pass
    if name == TARGET_ROOTFS_NAME:
        return KNOWN_P14A_ROOTFS_SHA256
    return None


def _verify_standalone_sha256(path: Path, expected_sha: str | None, allow_unverified: bool) -> str:
    actual = sha256_file(path)
    target = expected_sha.lower() if expected_sha else _lookup_expected_sha256(path)
    if target:
        if not SHA256_RE.match(target):
            raise ValueError(f"Invalid expected SHA-256 format: {target!r}")
        if actual != target:
            raise ValueError(f"SHA-256 mismatch for {path.name}: expected {target}, got {actual}")
        return actual
    if not allow_unverified:
        raise ValueError(
            f"No SHA-256 checksum found for standalone {path.name}. "
            "Supply SHA256SUMS/manifest.json, --expected-sha256, or explicit --allow-unverified."
        )
    return actual


def _write_verified_file(dest: Path, data: bytes, expected_sha: str | None) -> str:
    actual_sha = hashlib.sha256(data).hexdigest()
    if not expected_sha or not SHA256_RE.match(expected_sha.lower()):
        raise ValueError(f"Refusing to extract {dest.name} without valid SHA-256 entry in archive.")
    if actual_sha != expected_sha.lower():
        raise ValueError(f"SHA-256 mismatch for {dest.name}: expected {expected_sha}, got {actual_sha}")
    dest.parent.mkdir(parents=True, exist_ok=True)
    if dest.is_symlink():
        raise ValueError(f"Refusing to overwrite symlink destination: {dest}")
    tmp = dest.with_suffix(dest.suffix + ".tmp")
    tmp.write_bytes(data)
    os.replace(tmp, dest)
    return actual_sha


def verify_and_extract_boot(
    src: Path, out_dir: Path, expected_sha: str | None = None, allow_unverified: bool = False
) -> tuple[Path, str]:
    out_dir.mkdir(parents=True, exist_ok=True)
    if src.suffix.lower() == ".img":
        digest = _verify_standalone_sha256(src, expected_sha, allow_unverified)
        return src, digest
    with zipfile.ZipFile(src) as z:
        names = z.namelist()
        manifest = json.loads(z.read("manifest.json").decode("utf-8")) if "manifest.json" in names else {}
        img_name = manifest.get("boot_image") or next((n for n in names if n.endswith(".img")), None)
        if not img_name:
            raise ValueError(f"No .img found inside {src}")
        img_path = _safe_zip_member(z, img_name, out_dir)
        exp = expected_sha or manifest.get("boot_image_sha256")
        if "SHA256SUMS" in names and not exp:
            for line in z.read("SHA256SUMS").decode("utf-8").splitlines():
                parts = line.split()
                if len(parts) == 2 and parts[1].lstrip("*") == img_name:
                    exp = parts[0]
        if not exp and allow_unverified:
            data = z.read(img_name)
            actual = hashlib.sha256(data).hexdigest()
            img_path.parent.mkdir(parents=True, exist_ok=True)
            img_path.write_bytes(data)
            return img_path, actual
        actual_sha = _write_verified_file(img_path, z.read(img_name), exp)
        return img_path, actual_sha


def verify_and_extract_rootfs(
    src: Path, out_dir: Path, expected_sha: str | None = None, allow_unverified: bool = False
) -> tuple[Path, str]:
    out_dir.mkdir(parents=True, exist_ok=True)
    if src.name.endswith(".tar.xz"):
        digest = _verify_standalone_sha256(src, expected_sha, allow_unverified)
        return src, digest
    with zipfile.ZipFile(src) as z:
        names = z.namelist()
        exp = expected_sha
        if "SHA256SUMS" in names and not exp:
            for line in z.read("SHA256SUMS").decode("utf-8").splitlines():
                parts = line.split()
                if len(parts) == 2 and parts[1].lstrip("*") == TARGET_ROOTFS_NAME:
                    exp = parts[0]
        if not exp:
            exp = KNOWN_P14A_ROOTFS_SHA256
        out_path = _safe_zip_member(z, TARGET_ROOTFS_NAME, out_dir)
        actual_sha = _write_verified_file(out_path, z.read(TARGET_ROOTFS_NAME), exp)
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


def read_validated_provision_payload(hash_file: Path | None) -> bytes | None:
    """Read and validate a salted Linux crypt hash for optional CDFT PROVISION (stage 5).

    Never logs or transmits plaintext passwords.
    """
    if hash_file is None:
        return None
    raw = hash_file.read_text(encoding="utf-8").strip()
    if not CRYPT_HASH_RE.match(raw):
        raise ValueError("Invalid salted crypt hash format (expected $6$/$5$/$y$ hash).")
    return (raw + "\n").encode("ascii")


def main() -> int:
    ap = argparse.ArgumentParser(description="CyberDeck OS Phase 14 Unified Windows Launcher")
    sub = ap.add_subparsers(dest="cmd", required=True)
    sub.add_parser("doctor")
    p_prep = sub.add_parser("prepare")
    p_prep.add_argument("--boot", type=Path, default=None)
    p_prep.add_argument("--rootfs", type=Path, default=None)
    p_prep.add_argument("--expected-boot-sha256", default=None)
    p_prep.add_argument("--expected-rootfs-sha256", default=None)
    p_prep.add_argument("--allow-unverified", action="store_true")
    p_prep.add_argument("--out", type=Path, default=HERE / "p14-ready")
    p_boot = sub.add_parser("boot")
    p_boot.add_argument("--image", type=Path, default=None)
    p_boot.add_argument("--expected-sha256", default=None)
    p_boot.add_argument("--allow-unverified", action="store_true")
    p_tr = sub.add_parser("transfer")
    p_tr.add_argument("--port", default="")
    p_tr.add_argument("--rootfs", type=Path, default=None)
    p_tr.add_argument("--expected-sha256", default=None)
    p_tr.add_argument("--allow-unverified", action="store_true")
    p_tr.add_argument("--provision-hash-file", type=Path, default=None,
                      help="Optional file containing salted $6$/$5$/$y$ crypt hash for CDFT stage 5")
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
        b_out, b_sha = verify_and_extract_boot(b_src, args.out, args.expected_boot_sha256, args.allow_unverified)
        r_out, r_sha = verify_and_extract_rootfs(r_src, args.out, args.expected_rootfs_sha256, args.allow_unverified)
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
        digest = _verify_standalone_sha256(img, args.expected_sha256, args.allow_unverified)
        print(f"Verified SHA-256: {digest}")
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
            r_src, _ = verify_and_extract_rootfs(r_src, HERE / "p14-ready", args.expected_sha256, args.allow_unverified)
        else:
            _verify_standalone_sha256(r_src, args.expected_sha256, args.allow_unverified)
        prov_payload = read_validated_provision_payload(args.provision_hash_file)
        if prov_payload is not None:
            _ = getpass.getpass("Press Enter to authorize sending salted hash for user 'cyber': ")
        root_bytes = r_src.read_bytes()
        port = args.port or find_com_port_by_serial("CYBERDECK-RAMBOOT", wait_secs=240)
        print(f"Opening {port} for CDFT v1 staged transfer ({len(root_bytes)} byte rootfs)...")
        with serial.Serial(port, 115200, timeout=45, write_timeout=15) as link:
            link.dtr = link.rts = True
            rootfs_flags = 0x01 if prov_payload is not None else 0x00
            for sid, name, buf, flags in [
                (1, "1K", det_pattern(1024), 0),
                (2, "1M", det_pattern(1024 * 1024), 0),
                (3, "16M", det_pattern(16 * 1024 * 1024), 0),
                (4, "ROOTFS", root_bytes, rootfs_flags),
            ]:
                time.sleep(0.5)
                cdft_send(link, sid, name, buf, flags=flags)
            if prov_payload is not None:
                time.sleep(0.5)
                cdft_send(link, 5, "PROVISION", prov_payload, flags=0)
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
