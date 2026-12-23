#!/usr/bin/env python3
"""Host controller for CyberDeck OS Phase 14C.1 authenticated USB dev channel (CDDV v1).

Strict security contract:
  - Matches ONLY USB parent instance containing 'CYBERDECK-DEV' (never Bluetooth COM ports).
  - Requires explicit per-boot dev key file or CYBERDECK_DEV_KEY env var (no defaults).
  - Challenge-response HMAC-SHA256 authentication on every request.
  - Zero flash, ADB, or fastboot commands. Zero arbitrary shell execution.
"""

from __future__ import annotations

import argparse
import hashlib
import hmac
import os
from pathlib import Path
import re
import struct
import subprocess
import sys
import time
import zlib

CDDV_MAGIC = 0x56444443
CDDV_VERSION = 1

OP_HELLO = 0x01
OP_STATUS = 0x02
OP_HEALTH = 0x03
OP_LOGS = 0x04
OP_DIAGNOSE = 0x05
OP_EXEC_RO = 0x06
OP_RESTART = 0x07
OP_DEPLOY_BEGIN = 0x08
OP_DEPLOY_DATA = 0x09
OP_DEPLOY_COMMIT = 0x0A
OP_ROLLBACK = 0x0B
OP_LISTAPPS = 0x0C

STATUS_NAMES = {
    0: "OK",
    1: "BAD_HDR",
    2: "BAD_CRC",
    3: "AUTH_FAIL",
    4: "FORBIDDEN",
    5: "TOO_LARGE",
    6: "IO_ERR",
    7: "BAD_ARG",
    8: "VERIFY_FAIL",
    9: "ROLLED_BACK",
}


def find_dev_com_port() -> str:
    if os.name != "nt":
        raise RuntimeError("Auto-detection targets Windows PnP; pass --port explicitly.")
    ps = (
        "$ErrorActionPreference='Stop';"
        "Get-PnpDevice -PresentOnly -Class Ports -ErrorAction SilentlyContinue | ForEach-Object {"
        " if ($_.Status -eq 'OK' -and $_.InstanceId -like 'USB\\VID_1D6B&PID_0104*') {"
        "  $p = (Get-PnpDeviceProperty -InstanceId $_.InstanceId -KeyName DEVPKEY_Device_Parent).Data;"
        "  if (($p -like '*CYBERDECK-DEV*' -or $_.InstanceId -like '*CYBERDECK-DEV*') -and $_.FriendlyName -match '\\((COM[0-9]+)\\)') { $Matches[1] }"
        " }"
        "}"
    )
    out = subprocess.check_output(
        ["powershell.exe", "-NoProfile", "-NonInteractive", "-Command", ps],
        timeout=15,
    ).split()
    if len(out) == 0:
        raise RuntimeError("No CYBERDECK-DEV USB port found (Bluetooth/other COM ports ignored).")
    if len(out) > 1:
        raise RuntimeError(f"Multiple CYBERDECK-DEV ports found ({out}); pass --port explicitly.")
    name = out[0].decode("ascii")
    if not re.fullmatch(r"COM[0-9]+", name):
        raise RuntimeError(f"Invalid port name: {name!r}")
    return name


def load_key(key_file: str | None) -> bytes:
    if key_file:
        data = Path(key_file).read_bytes().strip()
    elif os.environ.get("CYBERDECK_DEV_KEY"):
        data = os.environ["CYBERDECK_DEV_KEY"].encode("ascii").strip()
    else:
        raise ValueError("Dev key required via --key-file or CYBERDECK_DEV_KEY env var.")
    if len(data) < 32 or len(data) > 256:
        raise ValueError(f"Invalid dev key length ({len(data)}; expected 32..256 bytes).")
    return data


class CddvClient:
    def __init__(self, rstream, wstream, key: bytes) -> None:
        self.rstream = rstream
        self.wstream = wstream
        self.key = key
        self.nonce = b""
        self.seq = 0
        self.max_chunk = 4096

    def _read_exact(self, n: int) -> bytes:
        buf = bytearray()
        while len(buf) < n:
            chunk = self.rstream.read(n - len(buf))
            if not chunk:
                raise EOFError(f"Connection closed (got {len(buf)}/{n} bytes).")
            buf.extend(chunk)
        return bytes(buf)

    def _exchange(self, op: int, payload: bytes) -> tuple[int, bytes]:
        self.seq += 1
        if op == OP_HELLO:
            body = payload
        else:
            if not self.nonce:
                raise RuntimeError("Must call hello() before authenticated commands.")
            hdr12 = struct.pack("<IBBHI", CDDV_MAGIC, CDDV_VERSION, op, len(payload) + 32, self.seq)
            tag = hmac.new(self.key, self.nonce + hdr12 + payload, hashlib.sha256).digest()
            body = payload + tag
        hdr12 = struct.pack("<IBBHI", CDDV_MAGIC, CDDV_VERSION, op, len(body), self.seq)
        crc = zlib.crc32(hdr12 + body) & 0xFFFFFFFF
        self.wstream.write(hdr12 + struct.pack("<I", crc) + body)
        self.wstream.flush()

        rhdr = self._read_exact(16)
        magic, ver, rop, rlen, rseq, rcrc = struct.unpack("<IBBHII", rhdr)
        if magic != CDDV_MAGIC or ver != CDDV_VERSION:
            raise ValueError(f"Bad response header magic={hex(magic)} ver={ver}")
        rbody = self._read_exact(rlen) if rlen else b""
        if (zlib.crc32(rhdr[:12] + rbody) & 0xFFFFFFFF) != rcrc:
            raise ValueError("Response CRC mismatch")
        if rop != (op | 0x80) or rseq != self.seq or len(rbody) < 4:
            raise ValueError(f"Unexpected response op={hex(rop)} seq={rseq}")
        status = struct.unpack("<I", rbody[:4])[0]
        return status, rbody[4:]

    def hello(self) -> None:
        st, data = self._exchange(OP_HELLO, b"")
        if st != 0 or len(data) != 36:
            raise RuntimeError(f"HELLO failed: {STATUS_NAMES.get(st, st)}")
        self.nonce = data[:32]
        self.max_chunk = struct.unpack("<I", data[32:36])[0]

    def call_text(self, op: int, arg: str = "") -> tuple[int, str]:
        st, data = self._exchange(op, arg.encode("utf-8"))
        return st, data.decode("utf-8", "replace")

    def deploy(self, target_id: str, file_path: Path) -> str:
        raw = file_path.read_bytes()
        sha_hex = hashlib.sha256(raw).hexdigest().encode("ascii")
        st, _ = self._exchange(OP_DEPLOY_BEGIN, f"{target_id}:{len(raw)}".encode("ascii"))
        if st != 0:
            raise RuntimeError(f"DEPLOY_BEGIN rejected: {STATUS_NAMES.get(st, st)}")
        step = min(self.max_chunk, 4096)
        for off in range(0, len(raw), step):
            st, _ = self._exchange(OP_DEPLOY_DATA, raw[off : off + step])
            if st != 0:
                raise RuntimeError(f"DEPLOY_DATA failed at {off}: {STATUS_NAMES.get(st, st)}")
        st, resp = self._exchange(OP_DEPLOY_COMMIT, sha_hex)
        if st != 0:
            raise RuntimeError(f"DEPLOY_COMMIT failed: {STATUS_NAMES.get(st, st)}")
        return resp.decode("utf-8", "replace")


def main() -> int:
    ap = argparse.ArgumentParser(description="CyberDeck OS Phase 14C.1 USB Dev Controller (CDDV v1)")
    ap.add_argument("--port", default="", help="Explicit COMx / /dev/ttyACMx (auto-detects CYBERDECK-DEV on Windows)")
    ap.add_argument("--key-file", default=None, help="Path to 32..256 byte dev key file (or CYBERDECK_DEV_KEY env)")
    ap.add_argument("--list-ports", action="store_true")
    sub = ap.add_subparsers(dest="cmd")
    sub.add_parser("status")
    sub.add_parser("health")
    sub.add_parser("logs")
    sub.add_parser("diagnose")
    sub.add_parser("list-apps")
    sub.add_parser("rollback")
    p_ex = sub.add_parser("exec")
    p_ex.add_argument("ro_cmd", choices=["whoami", "uname", "free", "uptime", "ls-drm", "ls-input"])
    p_rs = sub.add_parser("restart-service")
    p_rs.add_argument("unit", choices=["cyberdeck-daemon.service", "cyberdeck-desktop-autostart.service"])
    p_dp = sub.add_parser("deploy")
    p_dp.add_argument("target_id", choices=["cyberdeck-shell", "cyberdeck-firstboot", "cyberdeckd", "cyberdeckctl", "cyberdeck-device.conf"])
    p_dp.add_argument("path", type=Path)
    args = ap.parse_args()

    if args.list_ports:
        print(find_dev_com_port())
        return 0
    if not args.cmd:
        ap.print_help()
        return 2

    import serial  # type: ignore

    port = args.port or find_dev_com_port()
    key = load_key(args.key_file)
    with serial.Serial(port, 115200, timeout=20, write_timeout=10) as link:
        link.dtr = link.rts = True
        cli = CddvClient(link, link, key)
        cli.hello()
        if args.cmd == "status":
            st, txt = cli.call_text(OP_STATUS)
        elif args.cmd == "health":
            st, txt = cli.call_text(OP_HEALTH)
        elif args.cmd == "logs":
            st, txt = cli.call_text(OP_LOGS)
        elif args.cmd == "diagnose":
            st, txt = cli.call_text(OP_DIAGNOSE)
        elif args.cmd == "list-apps":
            st, txt = cli.call_text(OP_LISTAPPS)
        elif args.cmd == "rollback":
            st, txt = cli.call_text(OP_ROLLBACK)
        elif args.cmd == "exec":
            st, txt = cli.call_text(OP_EXEC_RO, args.ro_cmd)
        elif args.cmd == "restart-service":
            st, txt = cli.call_text(OP_RESTART, args.unit)
        elif args.cmd == "deploy":
            print(cli.deploy(args.target_id, args.path), end="")
            return 0
        else:
            return 2
        if st != 0:
            sys.stderr.write(f"ERROR: {STATUS_NAMES.get(st, st)}\n{txt}")
            return 1
        print(txt, end="")
        return 0


if __name__ == "__main__":
    raise SystemExit(main())
