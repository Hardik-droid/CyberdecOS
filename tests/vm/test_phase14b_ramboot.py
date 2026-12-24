#!/usr/bin/env python3
"""Unit, protocol, and safety regression tests for Phase 14B RAM-boot."""

from __future__ import annotations

import hashlib
import os
from pathlib import Path
import re
import shutil
import struct
import subprocess
import tempfile
import unittest
import zlib

try:
    import yaml  # type: ignore
except ImportError:  # pragma: no cover
    yaml = None

REPO_ROOT = Path(__file__).resolve().parents[2]
RX_C = REPO_ROOT / "scripts" / "linux" / "cyberdeck_usb_rx.c"
INIT_SH = REPO_ROOT / "distro" / "init" / "tablet-ramboot-init.sh"
PS_SENDER = REPO_ROOT / "scripts" / "windows" / "Send-TabletRootfs.ps1"
WORKFLOW = REPO_ROOT / ".github" / "workflows" / "build-phase14b-ramboot.yml"
REPORT_MD = REPO_ROOT / "docs" / "phase-reports" / "phase-14b-ramboot.md"

SHA1_RE = re.compile(r"^[0-9a-f]{40}$")
CDFT_MAGIC = 0x54464443
CDFT_VERSION = 1
OP_HELLO = 0x01
OP_DATA = 0x02
OP_FINISH = 0x03
OP_ABORT = 0x04
OP_READY = 0x81
OP_ACK = 0x82
OP_VERIFY = 0x83

ST_OK = 0
ST_BAD_CRC = 3
ST_BAD_SEQ = 4
ST_TOO_LARGE = 6
ST_SIZE_MISMATCH = 7
ST_SHA256_MISMATCH = 8
ST_ABORTED = 10

STAGE_MAP = {"1K": 1, "1M": 2, "16M": 3, "ROOTFS": 4, "PROVISION": 5}

GIT_BASH_CANDIDATES = (
    Path(r"C:\Program Files\Git\bin\bash.exe"),
    Path(r"C:\Program Files\Git\usr\bin\bash.exe"),
)


def _find_bash() -> str | None:
    if os.name == "nt":
        for c in GIT_BASH_CANDIDATES:
            if c.is_file():
                return str(c)
        return None
    return shutil.which("bash")


def _det_payload(length: int) -> bytes:
    """Exact match for Send-TabletRootfs.ps1 New-DeterministicPayload."""
    state = 0x14B00001
    out = bytearray(length)
    for i in range(length):
        state ^= (state << 13) & 0xFFFFFFFF
        state ^= (state >> 17) & 0xFFFFFFFF
        state ^= (state << 5) & 0xFFFFFFFF
        out[i] = state & 0xFF
    return bytes(out)


def _pack_frame(opcode: int, seq: int, payload: bytes, corrupt_crc: bool = False) -> bytes:
    hdr12 = struct.pack("<IBBHI", CDFT_MAGIC, CDFT_VERSION, opcode, len(payload), seq)
    crc = zlib.crc32(hdr12 + payload) & 0xFFFFFFFF
    if corrupt_crc:
        crc ^= 0x1
    return hdr12 + struct.pack("<I", crc) + payload


def _read_exact(stream, count: int) -> bytes:
    chunks = []
    got = 0
    while got < count:
        b = stream.read(count - got)
        if not b:
            raise EOFError(f"Expected {count} bytes, got {got}")
        chunks.append(b)
        got += len(b)
    return b"".join(chunks)


def _read_frame(stream) -> tuple[int, int, bytes]:
    hdr = _read_exact(stream, 16)
    magic, ver, op, plen, seq, crc = struct.unpack("<IBBHII", hdr)
    if magic != CDFT_MAGIC or ver != CDFT_VERSION:
        raise ValueError(f"Bad header: magic={hex(magic)} ver={ver}")
    payload = _read_exact(stream, plen) if plen else b""
    actual_crc = zlib.crc32(hdr[:12] + payload) & 0xFFFFFFFF
    if actual_crc != crc:
        raise ValueError(f"CRC mismatch: {hex(actual_crc)} != {hex(crc)}")
    return op, seq, payload


def _run_host_rx(rx_bin: str, stage: str, max_bytes: int, out_path: Path):
    return subprocess.Popen(
        [
            rx_bin,
            "--stdio",
            "--out",
            str(out_path),
            "--max-bytes",
            str(max_bytes),
            "--stage",
            stage,
            "--timeout-ms",
            "10000",
        ],
        stdin=subprocess.PIPE,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
    )


NON_WSL_BASH = _find_bash()
HOST_RX_BIN = os.environ.get("CYBERDECK_USB_RX_HOST_BIN", "")


class TestPhase14BStaticSafety(unittest.TestCase):
    def test_line_endings_match_gitattributes(self) -> None:
        for p in (RX_C, INIT_SH, WORKFLOW, REPORT_MD, Path(__file__)):
            self.assertNotIn(b"\r", p.read_bytes(), f"CRLF detected in LF-enforced file {p}")
        # .gitattributes enforces *.ps1 text eol=crlf (LF blobs checked out as CRLF).
        ps_raw = PS_SENDER.read_bytes()
        stripped = ps_raw.replace(b"\r\n", b"")
        self.assertNotIn(b"\r", stripped, "Lone CR detected in Send-TabletRootfs.ps1")
        if b"\r\n" in ps_raw:
            self.assertNotIn(b"\n", stripped, "Mixed LF/CRLF line endings in Send-TabletRootfs.ps1")

    def test_usb_rx_c_no_shell_and_bounded(self) -> None:
        text = RX_C.read_text(encoding="utf-8")
        code = "\n".join(l for l in text.splitlines() if not l.lstrip().startswith("*"))
        for forbidden in ("system(", "popen(", "execl(", "execvp("):
            self.assertNotIn(forbidden, code, f"Forbidden call in cyberdeck_usb_rx.c: {forbidden}")
        self.assertIsNone(re.search(r"/bin/sh\b", code), "Forbidden /bin/sh reference in cyberdeck_usb_rx.c")
        for required in (
            "CDFT_MAX_CHUNK      4096u",
            "O_RDWR | O_NOCTTY",
            "execv(sha_bin, argv)",
            "unlink(out_path)",
            "ST_BAD_CRC",
            "ST_SHA256_MISMATCH",
            "ST_SIZE_MISMATCH",
            "expected_seq - 1u",
        ):
            self.assertIn(required, text, f"Missing invariant in cyberdeck_usb_rx.c: {required}")

    def test_ramboot_init_safety_invariants(self) -> None:
        text = INIT_SH.read_text(encoding="utf-8")
        code = "\n".join(l for l in text.splitlines() if not l.lstrip().startswith("#"))
        self.assertIn("set -eu", text)
        self.assertNotIn("fastboot", code.lower())
        self.assertNotIn("chpasswd", code.lower())
        self.assertIsNone(re.search(r"\bmkfs(\.[a-z0-9]+)?\s+", code))
        self.assertIsNone(re.search(r"\bdd\s+", code))
        # Ensure no /dev/null redirection before DEV_OK=1 check.
        mount_fn = text[text.index("rb_mount_virtual_fs() {"):text.index("rb_setup_usb_gadget() {")]
        dev_ok_pos = mount_fn.index("DEV_OK=1")
        before_dev_ok = mount_fn[:dev_ok_pos]
        self.assertNotIn(">/dev/null", before_dev_ok)
        self.assertNotIn("> /dev/null", before_dev_ok)
        for required in (
            "mount -t devtmpfs devtmpfs",
            'rb_is_char_dev "${DEV_NULL}"',
            "99-cyberdeck-no-automount-emmc.rules",
            "ENV{SYSTEMD_READY}=\"0\"",
            'rm -f "${ROOTFS_TAR}"',
            "switch_root",
            "cyberdeck-firstboot-password.service",
            "firstboot-password.sh",
            "RB_STAGE_07_EXTRACT_FAIL",
            "unxz_rc_file",
            "cyberdeck-daemon.service",
            "WLR_RENDERER",
            "SLINT_BACKEND",
            "p14-final-b03",
            "provision_expected=1",
            "RB_STAGE_06_PROVISION_WAIT",
            "410266f9c9320b6cedab1b189d8f99ff3cdf259789dae16f8b7db3d5b97320bb",
        ):
            self.assertIn(required, text, f"Missing invariant in tablet-ramboot-init.sh: {required}")

    def test_ps_sender_safety_invariants(self) -> None:
        text = PS_SENDER.read_text(encoding="utf-8")
        code = "\n".join(l for l in text.splitlines() if not l.lstrip().startswith("#"))
        for forbidden in ("Invoke-Expression", "iex ", "adb ", "fastboot ", "ConvertTo-SecureString"):
            self.assertNotIn(forbidden.lower(), code.lower(), f"Forbidden token in Send-TabletRootfs.ps1: {forbidden}")
        for required in (
            "DtrEnable = $true",
            "RtsEnable = $true",
            "$sp.BaseStream",
            "ChunkSize -gt 4096",
            "ProvisionUserPassword",
            "Read-ValidatedCryptHash",
            "410266f9c9320b6cedab1b189d8f99ff3cdf259789dae16f8b7db3d5b97320bb",
        ):
            self.assertIn(required, text, f"Missing invariant in Send-TabletRootfs.ps1: {required}")

    def test_provision_helper_security_invariants(self) -> None:
        prov = (REPO_ROOT / "scripts" / "linux" / "cyberdeck_provision.c").read_text(encoding="utf-8")
        self.assertNotIn(b"\r", (REPO_ROOT / "scripts" / "linux" / "cyberdeck_provision.c").read_bytes())
        code = "\n".join(l for l in prov.splitlines() if not l.lstrip().startswith("*"))
        for forbidden in ("system(", "popen(", "execl(", "execvp("):
            self.assertNotIn(forbidden, code)
        self.assertIsNone(re.search(r"/bin/sh\b", code))
        for required in (
            "SO_PEERCRED",
            'TARGET_USER         "cyber"',
            "secure_zero(",
            "execv(chpasswd_bin",
            "valid_crypt_hash",
            "O_NOFOLLOW",
        ):
            self.assertIn(required, prov, f"Missing security invariant in cyberdeck_provision.c: {required}")

        # Verify cyberdeck_devd.c security invariants (no shell, HMAC auth, prod guard, -D_FORTIFY_SOURCE=3).
        devd_p = REPO_ROOT / "scripts" / "linux" / "cyberdeck_devd.c"
        self.assertNotIn(b"\r", devd_p.read_bytes())
        devd = devd_p.read_text(encoding="utf-8")
        devd_code = "\n".join(l for l in devd.splitlines() if not l.lstrip().startswith("*"))
        for forbidden in ("system(", "popen(", "execl(", "execvp("):
            self.assertNotIn(forbidden, devd_code)
        self.assertIsNone(re.search(r"/bin/sh\b", devd_code))
        for required in ("hmac_sha256(", "ct_memeq(", "PROD_MARKER", "verify_elf64_aarch64(", "allowed_deploy_target(", "allowed_restart_unit(", "ROLLBACK_DIR"):
            self.assertIn(required, devd, f"Missing security invariant in cyberdeck_devd.c: {required}")

        # Verify graphical systemd units match p14a-b01 (no seat group, no ExecStartPost systemctl,
        # systemd-logind ordering, exclusive tty1 ownership, and 0700 XDG_RUNTIME_DIR).
        fb_unit = (REPO_ROOT / "distro" / "init" / "cyberdeck-firstboot-gui.service").read_text(encoding="utf-8")
        dt_unit = (REPO_ROOT / "distro" / "init" / "cyberdeck-desktop-autostart.service").read_text(encoding="utf-8")
        for u in (fb_unit, dt_unit):
            self.assertNotIn("seat", u.replace("SupplementaryGroups=", ""), "Unexpected seat group reference")
            self.assertNotIn("ExecStartPost", u, "Must use systemd dependency ordering, not ExecStartPost systemctl")
            self.assertIn("systemd-logind.service", u)
            self.assertIn("Conflicts=getty@tty1.service", u)
            self.assertIn("TTYPath=/dev/tty1", u)
        self.assertIn("RuntimeDirectory=cyberdeck-setup-xdg", fb_unit)
        self.assertIn("RuntimeDirectoryMode=0700", fb_unit)
        self.assertIn("Before=cyberdeck-desktop-autostart.service", fb_unit)
        self.assertIn("cyberdeck-firstboot-gui.service", dt_unit)


@unittest.skipIf(NON_WSL_BASH is None, "Non-WSL bash not available")
class TestRambootInitShell(unittest.TestCase):
    def test_bash_n_syntax(self) -> None:
        res = subprocess.run([NON_WSL_BASH, "-n", str(INIT_SH)], capture_output=True, text=True, timeout=15)
        self.assertEqual(res.returncode, 0, res.stderr)

    def test_memory_gate_accepts_sufficient_and_rejects_low_ram(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            proc = root / "proc"
            proc.mkdir()
            # Low RAM (1024 MiB) must be rejected
            (proc / "meminfo").write_text("MemTotal:       1048576 kB\nMemAvailable:   1000000 kB\n", encoding="utf-8")
            env = os.environ.copy()
            env["CYBERDECK_RAMBOOT_SOURCE_ONLY"] = "1"
            env["CYBERDECK_RAMBOOT_ROOT_PREFIX"] = str(root)
            low = subprocess.run(
                [NON_WSL_BASH, "-c", f'. "{INIT_SH.as_posix()}"; rb_check_memory_budget'],
                env=env,
                capture_output=True,
                text=True,
                timeout=15,
            )
            self.assertNotEqual(low.returncode, 0)
            self.assertIn("RB_STAGE_04_MEM_FAIL", low.stdout)

            # Sufficient RAM (1850 MiB) must pass
            (proc / "meminfo").write_text("MemTotal:       1950000 kB\nMemAvailable:   1894400 kB\n", encoding="utf-8")
            ok = subprocess.run(
                [NON_WSL_BASH, "-c", f'. "{INIT_SH.as_posix()}"; rb_check_memory_budget'],
                env=env,
                capture_output=True,
                text=True,
                timeout=15,
            )
            self.assertEqual(ok.returncode, 0, ok.stdout + ok.stderr)
            self.assertIn("RB_STAGE_04_MEM_OK", ok.stdout)

    def test_extract_fails_when_unxz_fails_even_if_tar_succeeds(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            run_dir = root / "run"
            newroot = root / "newroot"
            run_dir.mkdir()
            newroot.mkdir()
            (run_dir / "rootfs-tablet-arm64.tar.xz").write_bytes(b"corrupt")
            env = os.environ.copy()
            env["CYBERDECK_RAMBOOT_SOURCE_ONLY"] = "1"
            env["CYBERDECK_RAMBOOT_ROOT_PREFIX"] = root.as_posix()
            script = (
                f'. "{INIT_SH.as_posix()}"; '
                "mount() { return 0; }; "
                "unxz() { return 1; }; "
                "tar() { cat >/dev/null; return 0; }; "
                "rb_extract_and_validate_newroot"
            )
            res = subprocess.run(
                [NON_WSL_BASH, "-c", script],
                env=env,
                capture_output=True,
                text=True,
                timeout=15,
            )
            self.assertNotEqual(res.returncode, 0, res.stdout + res.stderr)
            self.assertIn("RB_STAGE_07_EXTRACT_FAIL", res.stdout)
            self.assertIn("unxz_rc=1", res.stdout)
            # Archive must NOT be deleted inside extract failure branch.
            self.assertTrue((run_dir / "rootfs-tablet-arm64.tar.xz").exists())

    def test_firstboot_overlay_installed_and_verified(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            newroot = root / "newroot"
            fb_src = root / "fb-src"
            (newroot / "home" / "cyber").mkdir(parents=True)
            (newroot / "etc" / "systemd" / "system").mkdir(parents=True)
            (newroot / "etc" / "systemd" / "system" / "cyberdeck-daemon.service").write_text("[Unit]\n", encoding="utf-8")
            fb_src.mkdir()
            sh_src = fb_src / "firstboot-password.sh"
            svc_src = fb_src / "cyberdeck-firstboot-password.service"
            sh_src.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
            svc_src.write_text("[Unit]\n", encoding="utf-8")
            env = os.environ.copy()
            env["CYBERDECK_RAMBOOT_SOURCE_ONLY"] = "1"
            env["CYBERDECK_RAMBOOT_ROOT_PREFIX"] = root.as_posix()
            env["CYBERDECK_FIRSTBOOT_SH_SRC"] = sh_src.as_posix()
            env["CYBERDECK_FIRSTBOOT_SVC_SRC"] = svc_src.as_posix()
            ln_shim = ""
            if os.name == "nt":
                ln_shim = "ln() { printf 'SYMLINK:%s->%s\\n' \"$2\" \"$3\"; return 0; }; "
            res = subprocess.run(
                [NON_WSL_BASH, "-c", f'. "{INIT_SH.as_posix()}"; {ln_shim}rb_configure_ram_debian'],
                env=env,
                capture_output=True,
                text=True,
                timeout=15,
            )
            self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
            self.assertTrue((newroot / "usr/local/lib/cyberdeck/firstboot-password.sh").is_file())
            self.assertTrue((newroot / "etc/systemd/system/cyberdeck-firstboot-password.service").is_file())
            if os.name == "nt":
                self.assertIn("cyberdeck-firstboot-password.service", res.stdout)
            else:
                self.assertTrue((newroot / "etc/systemd/system/multi-user.target.wants/cyberdeck-firstboot-password.service").is_symlink())
            self.assertTrue((newroot / "etc/udev/rules.d/99-cyberdeck-no-automount-emmc.rules").is_file())
            self.assertTrue((newroot / "run/cyberdeck-ramboot-info").is_file())
            self.assertIn("BUILD_ID=p14-final-b03", (newroot / "run/cyberdeck-ramboot-info").read_text(encoding="utf-8"))
            self.assertIn("RB_STAGE_09_CONFIGURED", res.stdout)


@unittest.skipIf(yaml is None, "PyYAML not installed")
class TestPhase14BWorkflow(unittest.TestCase):
    def test_workflow_isolation_and_syntax(self) -> None:
        raw = WORKFLOW.read_text(encoding="utf-8")
        self.assertIn('verify["memory_layout"]["reserved_memory_conflicts"]', raw)
        self.assertNotIn('verify["reserved_memory_conflicts"]', raw)
        self.assertIn('"build_id": "p14c-b02"', raw)
        self.assertIn('"rollback_tag": "p14b-b07"', raw)
        self.assertIn('"p14c-*"', raw)
        self.assertIn("cyberdeck-devd", raw)
        self.assertIn("cyberdeck-shell", raw)
        self.assertIn("libfontconfig1-dev libwayland-dev libxkbcommon-dev", raw)
        self.assertIn("pkg-config --modversion fontconfig", raw)
        self.assertIn("-D_FORTIFY_SOURCE=3", raw)
        self.assertIn('grep -qx "etc/cyberdeck-firstboot/firstboot-password.sh"', raw)
        self.assertIn('grep -qx "etc/cyberdeck-overlay/cyberdeck-firstboot"', raw)
        self.assertIn('grep -qx "etc/cyberdeck-overlay/cyberdeck-provision"', raw)
        self.assertNotIn('grep -qx "./etc/cyberdeck-firstboot/', raw)
        self.assertIn("cyberdeck-firstboot-password.sh", raw)
        self.assertIn("cyberdeck-firstboot-password.service", raw)
        self.assertIn("set -o pipefail", raw)
        doc = yaml.safe_load(raw)
        triggers = doc.get("on", doc.get(True))
        self.assertEqual(triggers["push"], {"tags": ["p14b-*", "p14c-*"]})
        self.assertEqual(doc.get("permissions"), {"contents": "read", "actions": "read"})
        for step in doc["jobs"]["tablet-p14b-ramboot"]["steps"]:
            if "uses" in step:
                ref = step["uses"].split("@", 1)[1]
                self.assertRegex(ref, SHA1_RE)
            if "run" in step:
                code = "\n".join(l for l in step["run"].splitlines() if not l.lstrip().startswith("#")).lower()
                self.assertNotIn("fastboot", code)
                self.assertNotIn("mmcblk", code)
                if NON_WSL_BASH is not None:
                    res = subprocess.run([NON_WSL_BASH, "-n"], input=step["run"], capture_output=True, text=True, timeout=15)
                    self.assertEqual(res.returncode, 0, f"{step.get('name')}: {res.stderr}")


@unittest.skipIf(not HOST_RX_BIN or not Path(HOST_RX_BIN).is_file(), "CYBERDECK_USB_RX_HOST_BIN not set")
class TestCdftReceiverEndToEnd(unittest.TestCase):
    def _send_and_verify(self, stage: str, data: bytes, inject_crc_err_at: int | None = None, duplicate_seq: int | None = None) -> None:
        sha = hashlib.sha256(data).digest()
        with tempfile.TemporaryDirectory() as tmp:
            out_path = Path(tmp) / f"{stage}.bin"
            proc = _run_host_rx(HOST_RX_BIN, stage, max(len(data), 1024), out_path)
            assert proc.stdin and proc.stdout
            hello = struct.pack("<B3sIQ", STAGE_MAP[stage], b"\x00\x00\x00", 4096, len(data)) + sha
            proc.stdin.write(_pack_frame(OP_HELLO, 0, hello))
            proc.stdin.flush()
            op, _, payload = _read_frame(proc.stdout)
            self.assertEqual(op, OP_READY)
            self.assertEqual(struct.unpack("<IIQ", payload)[0], ST_OK)

            offset = 0
            seq = 0
            while offset < len(data):
                chunk = data[offset : offset + 4096]
                if inject_crc_err_at is not None and seq == inject_crc_err_at:
                    proc.stdin.write(_pack_frame(OP_DATA, seq, chunk, corrupt_crc=True))
                    proc.stdin.flush()
                    op, _, payload = _read_frame(proc.stdout)
                    self.assertEqual(op, OP_ACK)
                    status, next_off = struct.unpack("<IQ", payload)
                    self.assertEqual(status, ST_BAD_CRC)
                    self.assertEqual(next_off, offset)
                    inject_crc_err_at = None
                proc.stdin.write(_pack_frame(OP_DATA, seq, chunk))
                proc.stdin.flush()
                op, _, payload = _read_frame(proc.stdout)
                self.assertEqual(op, OP_ACK)
                self.assertEqual(struct.unpack("<IQ", payload), (ST_OK, offset + len(chunk)))
                if duplicate_seq is not None and seq == duplicate_seq:
                    proc.stdin.write(_pack_frame(OP_DATA, seq, chunk))
                    proc.stdin.flush()
                    op, _, payload = _read_frame(proc.stdout)
                    self.assertEqual(op, OP_ACK)
                    self.assertEqual(struct.unpack("<IQ", payload), (ST_OK, offset + len(chunk)))
                    duplicate_seq = None
                offset += len(chunk)
                seq += 1

            proc.stdin.write(_pack_frame(OP_FINISH, seq, b""))
            proc.stdin.flush()
            op, _, payload = _read_frame(proc.stdout)
            self.assertEqual(op, OP_VERIFY)
            v_status, v_bytes = struct.unpack("<IQ", payload[:12])
            self.assertEqual(v_status, ST_OK)
            self.assertEqual(v_bytes, len(data))
            self.assertEqual(payload[12:44], sha)
            rc = proc.wait(timeout=10)
            self.assertEqual(rc, 0, proc.stderr.read().decode("utf-8", "replace"))
            self.assertEqual(out_path.read_bytes(), data)

    def test_staged_1k_1m_16m_pass(self) -> None:
        self._send_and_verify("1K", _det_payload(1024), inject_crc_err_at=0, duplicate_seq=0)
        self._send_and_verify("1M", _det_payload(1024 * 1024), inject_crc_err_at=5)
        self._send_and_verify("16M", _det_payload(16 * 1024 * 1024))

    def test_truncated_rejected_and_unlinked(self) -> None:
        data = _det_payload(1024)
        with tempfile.TemporaryDirectory() as tmp:
            out_path = Path(tmp) / "trunc.bin"
            proc = _run_host_rx(HOST_RX_BIN, "1K", 1024, out_path)
            hello = struct.pack("<B3sIQ", STAGE_MAP["1K"], b"\x00\x00\x00", 4096, 1024) + hashlib.sha256(data).digest()
            proc.stdin.write(_pack_frame(OP_HELLO, 0, hello))
            proc.stdin.flush()
            _read_frame(proc.stdout)
            proc.stdin.write(_pack_frame(OP_DATA, 0, data[:512]))
            proc.stdin.flush()
            _read_frame(proc.stdout)
            proc.stdin.write(_pack_frame(OP_FINISH, 1, b""))
            proc.stdin.flush()
            op, _, payload = _read_frame(proc.stdout)
            self.assertEqual(op, OP_VERIFY)
            self.assertEqual(struct.unpack("<IQ", payload[:12])[0], ST_SIZE_MISMATCH)
            self.assertNotEqual(proc.wait(timeout=10), 0)
            self.assertFalse(out_path.exists())

    def test_sha256_mismatch_rejected_and_unlinked(self) -> None:
        data = _det_payload(1024)
        bad_sha = bytes([0xAA]) * 32
        with tempfile.TemporaryDirectory() as tmp:
            out_path = Path(tmp) / "badsha.bin"
            proc = _run_host_rx(HOST_RX_BIN, "1K", 1024, out_path)
            hello = struct.pack("<B3sIQ", STAGE_MAP["1K"], b"\x00\x00\x00", 4096, 1024) + bad_sha
            proc.stdin.write(_pack_frame(OP_HELLO, 0, hello))
            proc.stdin.flush()
            _read_frame(proc.stdout)
            proc.stdin.write(_pack_frame(OP_DATA, 0, data))
            proc.stdin.flush()
            _read_frame(proc.stdout)
            proc.stdin.write(_pack_frame(OP_FINISH, 1, b""))
            proc.stdin.flush()
            op, _, payload = _read_frame(proc.stdout)
            self.assertEqual(op, OP_VERIFY)
            self.assertEqual(struct.unpack("<IQ", payload[:12])[0], ST_SHA256_MISMATCH)
            self.assertNotEqual(proc.wait(timeout=10), 0)
            self.assertFalse(out_path.exists())

    def test_oversized_hello_rejected(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            out_path = Path(tmp) / "big.bin"
            proc = _run_host_rx(HOST_RX_BIN, "ROOTFS", 1024, out_path)
            hello = struct.pack("<B3sIQ", STAGE_MAP["ROOTFS"], b"\x00\x00\x00", 4096, 2048) + b"\x00" * 32
            proc.stdin.write(_pack_frame(OP_HELLO, 0, hello))
            proc.stdin.flush()
            op, _, payload = _read_frame(proc.stdout)
            self.assertEqual(op, OP_READY)
            self.assertEqual(struct.unpack("<IIQ", payload)[0], ST_TOO_LARGE)
            self.assertNotEqual(proc.wait(timeout=10), 0)
            self.assertFalse(out_path.exists())

    def test_abort_and_bad_seq_rejected(self) -> None:
        data = _det_payload(1024)
        with tempfile.TemporaryDirectory() as tmp:
            out_path = Path(tmp) / "abort.bin"
            proc = _run_host_rx(HOST_RX_BIN, "1K", 1024, out_path)
            hello = struct.pack("<B3sIQ", STAGE_MAP["1K"], b"\x00\x00\x00", 4096, 1024) + hashlib.sha256(data).digest()
            proc.stdin.write(_pack_frame(OP_HELLO, 0, hello))
            proc.stdin.flush()
            _read_frame(proc.stdout)
            proc.stdin.write(_pack_frame(OP_ABORT, 0, struct.pack("<I", 1)))
            proc.stdin.flush()
            op, _, payload = _read_frame(proc.stdout)
            self.assertEqual(op, OP_ACK)
            self.assertEqual(struct.unpack("<IQ", payload)[0], ST_ABORTED)
            self.assertNotEqual(proc.wait(timeout=10), 0)
            self.assertFalse(out_path.exists())

        with tempfile.TemporaryDirectory() as tmp:
            out_path = Path(tmp) / "badseq.bin"
            proc = _run_host_rx(HOST_RX_BIN, "1K", 1024, out_path)
            hello = struct.pack("<B3sIQ", STAGE_MAP["1K"], b"\x00\x00\x00", 4096, 1024) + hashlib.sha256(data).digest()
            proc.stdin.write(_pack_frame(OP_HELLO, 0, hello))
            proc.stdin.flush()
            _read_frame(proc.stdout)
            proc.stdin.write(_pack_frame(OP_DATA, 5, data))
            proc.stdin.flush()
            op, _, payload = _read_frame(proc.stdout)
            self.assertEqual(op, OP_ACK)
            self.assertEqual(struct.unpack("<IQ", payload)[0], ST_BAD_SEQ)
            self.assertNotEqual(proc.wait(timeout=10), 0)
            self.assertFalse(out_path.exists())

    def test_provision_flag_negotiation_and_stage(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            # 1) Default ROOTFS HELLO (flags=0x00) must record provision_expected=0
            out_a = Path(tmp) / "a.bin"
            st_a = Path(tmp) / "a.state"
            data = _det_payload(64)
            proc = subprocess.Popen(
                [HOST_RX_BIN, "--stdio", "--out", str(out_a), "--max-bytes", "512", "--stage", "ROOTFS", "--status-file", str(st_a), "--timeout-ms", "10000"],
                stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
            )
            hello0 = struct.pack("<BB2sIQ", STAGE_MAP["ROOTFS"], 0, b"\x00\x00", 4096, len(data)) + hashlib.sha256(data).digest()
            proc.stdin.write(_pack_frame(OP_HELLO, 0, hello0))
            proc.stdin.flush()
            _read_frame(proc.stdout)
            proc.stdin.write(_pack_frame(OP_DATA, 0, data))
            proc.stdin.flush()
            _read_frame(proc.stdout)
            proc.stdin.write(_pack_frame(OP_FINISH, 1, b""))
            proc.stdin.flush()
            _read_frame(proc.stdout)
            self.assertEqual(proc.wait(timeout=10), 0)
            self.assertIn("provision_expected=0", st_a.read_text(encoding="utf-8"))

            # 2) ROOTFS HELLO (flags=0x01) records provision_expected=1
            out_b = Path(tmp) / "b.bin"
            st_b = Path(tmp) / "b.state"
            proc = subprocess.Popen(
                [HOST_RX_BIN, "--stdio", "--out", str(out_b), "--max-bytes", "512", "--stage", "ROOTFS", "--status-file", str(st_b), "--timeout-ms", "10000"],
                stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
            )
            hello1 = struct.pack("<BB2sIQ", STAGE_MAP["ROOTFS"], 1, b"\x00\x00", 4096, len(data)) + hashlib.sha256(data).digest()
            proc.stdin.write(_pack_frame(OP_HELLO, 0, hello1))
            proc.stdin.flush()
            _read_frame(proc.stdout)
            proc.stdin.write(_pack_frame(OP_DATA, 0, data))
            proc.stdin.flush()
            _read_frame(proc.stdout)
            proc.stdin.write(_pack_frame(OP_FINISH, 1, b""))
            proc.stdin.flush()
            _read_frame(proc.stdout)
            self.assertEqual(proc.wait(timeout=10), 0)
            self.assertIn("provision_expected=1", st_b.read_text(encoding="utf-8"))

            # 3) PROVISION stage accepts valid salted hash <= 512 bytes
            hash_bytes = b"$6$saltsalt$0123456789abcdefghijklmnopqrstuvwxyz./"
            out_p = Path(tmp) / "prov.hash"
            proc = subprocess.Popen(
                [HOST_RX_BIN, "--stdio", "--out", str(out_p), "--max-bytes", "512", "--stage", "PROVISION", "--timeout-ms", "10000"],
                stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
            )
            hellop = struct.pack("<BB2sIQ", STAGE_MAP["PROVISION"], 0, b"\x00\x00", 4096, len(hash_bytes)) + hashlib.sha256(hash_bytes).digest()
            proc.stdin.write(_pack_frame(OP_HELLO, 0, hellop))
            proc.stdin.flush()
            _read_frame(proc.stdout)
            proc.stdin.write(_pack_frame(OP_DATA, 0, hash_bytes))
            proc.stdin.flush()
            _read_frame(proc.stdout)
            proc.stdin.write(_pack_frame(OP_FINISH, 1, b""))
            proc.stdin.flush()
            op, _, payload = _read_frame(proc.stdout)
            self.assertEqual(op, OP_VERIFY)
            self.assertEqual(struct.unpack("<IQ", payload[:12])[0], ST_OK)
            self.assertEqual(proc.wait(timeout=10), 0)
            self.assertEqual(out_p.read_bytes(), hash_bytes)


if __name__ == "__main__":
    unittest.main()
