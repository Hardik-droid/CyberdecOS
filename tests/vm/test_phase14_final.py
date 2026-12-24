#!/usr/bin/env python3
"""Regression & live end-to-end tests for CyberDeck OS Phase 14 Final (p14-final-b01)."""

from __future__ import annotations

import hashlib
import os
from pathlib import Path
import re
import shutil
import struct
import subprocess
import sys
import tempfile
import unittest
import zlib

try:
    import yaml  # type: ignore
except ImportError:  # pragma: no cover
    yaml = None

REPO_ROOT = Path(__file__).resolve().parents[2]
FRAG_FINAL = REPO_ROOT / "device" / "lenovo-tbx304l" / "kernel" / "cyberdeck-p14-final.fragment.conf"
PKG_LIST = REPO_ROOT / "config" / "p14-final-packages.txt"
ZRAM_SH = REPO_ROOT / "scripts" / "linux" / "cyberdeck-zram-setup.sh"
PWR_SH = REPO_ROOT / "scripts" / "linux" / "cyberdeck-power-helper.sh"
LAUNCHER_PY = REPO_ROOT / "scripts" / "windows" / "Phase14Final.py"
WORKFLOW = REPO_ROOT / ".github" / "workflows" / "build-phase14-final.yml"
DEVD_BIN = os.environ.get("CYBERDECK_DEVD_HOST_BIN", "")
SHA1_RE = re.compile(r"^[0-9a-f]{40}$")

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


NON_WSL_BASH = _find_bash()


class TestPhase14FinalStatic(unittest.TestCase):
    def test_lf_endings_and_safety(self) -> None:
        for p in (FRAG_FINAL, PKG_LIST, ZRAM_SH, PWR_SH, LAUNCHER_PY, WORKFLOW, Path(__file__)):
            self.assertNotIn(b"\r", p.read_bytes(), f"CRLF in {p}")

        frag = FRAG_FINAL.read_text(encoding="utf-8")
        for sym in (
            "CONFIG_USB_CONFIGFS_NCM=y",
            "CONFIG_USB_CONFIGFS_RNDIS=y",
            "CONFIG_INPUT_UINPUT=y",
            "CONFIG_ZRAM=y",
            "CONFIG_CRYPTO_LZ4=y",
            "CONFIG_CPU_FREQ=y",
            "CONFIG_FW_LOADER=y",
        ):
            self.assertIn(sym, frag)

        launcher = LAUNCHER_PY.read_text(encoding="utf-8")
        self.assertNotIn("flash", "\n".join(l for l in launcher.splitlines() if "fastboot" in l and "NEVER" not in l and "NO FLASH" not in l))
        self.assertNotIn("51426653979", launcher, "No hardcoded obsolete artifact IDs")
        self.assertNotIn("COM11", launcher, "No hardcoded COM ports")
        self.assertIn('ans != "YES"', launcher)

    @unittest.skipIf(NON_WSL_BASH is None, "Non-WSL bash not available")
    def test_shell_syntax_zram_and_power(self) -> None:
        for sh in (ZRAM_SH, PWR_SH):
            res = subprocess.run([NON_WSL_BASH, "-n", str(sh)], capture_output=True, text=True, timeout=15)
            self.assertEqual(res.returncode, 0, f"{sh}: {res.stderr}")


@unittest.skipIf(yaml is None, "PyYAML not installed")
class TestPhase14FinalWorkflow(unittest.TestCase):
    def test_workflow_isolation_and_pins(self) -> None:
        raw = WORKFLOW.read_text(encoding="utf-8")
        doc = yaml.safe_load(raw)
        triggers = doc.get("on", doc.get(True))
        self.assertEqual(triggers["push"], {"tags": ["p14-final-*"]})
        self.assertEqual(doc.get("permissions"), {"contents": "read"})
        for job in doc["jobs"].values():
            for step in job["steps"]:
                if "uses" in step:
                    self.assertRegex(step["uses"].split("@", 1)[1], SHA1_RE)
                if "run" in step:
                    code = "\n".join(l for l in step["run"].splitlines() if not l.lstrip().startswith("#")).lower()
                    self.assertNotIn("fastboot", code)
                    self.assertNotIn("mmcblk", code)
                    if NON_WSL_BASH is not None:
                        res = subprocess.run([NON_WSL_BASH, "-n"], input=step["run"], capture_output=True, text=True, timeout=15)
                        self.assertEqual(res.returncode, 0, f"{step.get('name')}: {res.stderr}")


@unittest.skipIf(not DEVD_BIN or not Path(DEVD_BIN).is_file(), "CYBERDECK_DEVD_HOST_BIN not set")
class TestCddvDevdIntegration(unittest.TestCase):
    def test_auth_bad_hmac_malformed_crc_and_allowlists(self) -> None:
        sys.path.insert(0, str(REPO_ROOT / "scripts" / "windows"))
        import cyberdeck_dev as cd  # type: ignore

        key = b"K" * 40
        wrong_key = b"X" * 40
        with tempfile.TemporaryDirectory() as tmp:
            kp = Path(tmp) / "dev.key"
            kp.write_bytes(key)
            kp.chmod(0o600)
            proc = subprocess.Popen(
                [DEVD_BIN, "--stdio", "--key", str(kp)],
                stdin=subprocess.PIPE,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
            )
            assert proc.stdin and proc.stdout
            cli = cd.CddvClient(proc.stdout, proc.stdin, key)
            try:
                cli.hello()
            except Exception as exc:
                err = proc.stderr.read().decode("utf-8", "replace") if proc.stderr else ""
                self.fail(f"cyberdeck-devd HELLO failed: {exc}; rc={proc.poll()}; stderr={err!r}")

            # 1) Authenticated STATUS succeeds
            st, txt = cli.call_text(cd.OP_STATUS)
            self.assertEqual(st, 0)
            self.assertIn("emmc_writes=BLOCKED", txt)

            # 2) Allowed read-only command succeeds
            st, txt = cli.call_text(cd.OP_EXEC_RO, "whoami")
            self.assertEqual(st, 0)
            self.assertTrue(txt.strip())

            # 3) Forbidden command rejected
            st, _ = cli.call_text(cd.OP_EXEC_RO, "rm -rf /")
            self.assertEqual(st, cd.ST_FORBIDDEN if hasattr(cd, "ST_FORBIDDEN") else 4)

            # 4) Forbidden deploy target rejected
            st, _ = cli._exchange(cd.OP_DEPLOY_BEGIN, b"../etc/passwd:10")
            self.assertEqual(st, 4)

            # 5) Wrong HMAC key rejected
            bad_cli = cd.CddvClient(proc.stdout, proc.stdin, wrong_key)
            bad_cli.nonce = cli.nonce
            bad_cli.seq = cli.seq
            st, _ = bad_cli.call_text(cd.OP_STATUS)
            self.assertEqual(st, 3)
            cli.seq = bad_cli.seq

            # 6) Malformed CRC packet rejected cleanly without crashing daemon
            bad_hdr = struct.pack("<IBBHII", cd.CDDV_MAGIC, 1, cd.OP_STATUS, 0, cli.seq + 1, 0xDEADBEEF)
            proc.stdin.write(bad_hdr)
            proc.stdin.flush()
            rhdr = cli._read_exact(16)
            _, _, _, rlen, _, _ = struct.unpack("<IBBHII", rhdr)
            rbody = cli._read_exact(rlen)
            self.assertEqual(struct.unpack("<I", rbody[:4])[0], 2)  # BAD_CRC
            cli.seq += 1

            # 7) Daemon still alive after bad packets
            st, txt = cli.call_text(cd.OP_LISTAPPS)
            self.assertEqual(st, 0)
            self.assertIn("cyberdeck_shell=", txt)

            # 8) Corrupt deploy SHA-256 rejected cleanly & rollback with no backup fails cleanly
            st, _ = cli._exchange(cd.OP_DEPLOY_BEGIN, b"cyberdeck-shell:8")
            if st == 0:
                st_d, _ = cli._exchange(cd.OP_DEPLOY_DATA, b"NOTANELF")
                self.assertEqual(st_d, 0)
                st_c, _ = cli._exchange(cd.OP_DEPLOY_COMMIT, b"0" * 64)
                self.assertEqual(st_c, 8)  # ST_VERIFY_FAIL
            st_rb, _ = cli._exchange(cd.OP_ROLLBACK, b"")
            self.assertEqual(st_rb, 6)  # ST_IO_ERR when no prior rollback exists

            # 9) OP_LOGS returns bounded recent bytes even when snapshot is absent/present
            st_l, txt_l = cli.call_text(cd.OP_LOGS)
            self.assertEqual(st_l, 0)
            self.assertTrue(len(txt_l) > 0)

            proc.stdin.close()
            self.assertEqual(proc.wait(timeout=5), 0)


class TestPhase14FinalLauncherSecurity(unittest.TestCase):
    def test_zip_traversal_symlink_and_unverified_standalone_rejected(self) -> None:
        import zipfile
        sys.path.insert(0, str(REPO_ROOT / "scripts" / "windows"))
        import Phase14Final as p14  # type: ignore

        with tempfile.TemporaryDirectory() as tmp:
            td = Path(tmp)
            # 1) Path traversal inside ZIP rejected
            bad_zip = td / "bad-trav.zip"
            with zipfile.ZipFile(bad_zip, "w") as z:
                z.writestr("../evil.img", b"BAD")
            with self.assertRaises(ValueError):
                p14.verify_and_extract_boot(bad_zip, td / "out1")

            # 2) Symlink member inside ZIP rejected
            sym_zip = td / "bad-sym.zip"
            with zipfile.ZipFile(sym_zip, "w") as z:
                zi = zipfile.ZipInfo("cyberdeck.img")
                zi.external_attr = (0o120777 << 16)
                z.writestr(zi, "/etc/passwd")
            with self.assertRaises(ValueError):
                p14.verify_and_extract_boot(sym_zip, td / "out2")

            # 3) Standalone .img without checksum rejected by default
            bare = td / "standalone.img"
            bare.write_bytes(b"IMGDATA")
            with self.assertRaises(ValueError):
                p14.verify_and_extract_boot(bare, td / "out3")

            # 4) Standalone .img WITH matching SHA256SUMS passes
            digest = hashlib.sha256(b"IMGDATA").hexdigest()
            (td / "SHA256SUMS").write_text(f"{digest}  standalone.img\n", encoding="utf-8")
            out_p, got = p14.verify_and_extract_boot(bare, td / "out4")
            self.assertEqual(out_p, bare)
            self.assertEqual(got, digest)

            # 5) Invalid PROVISION crypt hash rejected
            bad_hash = td / "bad.hash"
            bad_hash.write_text("plaintext-password\n", encoding="utf-8")
            with self.assertRaises(ValueError):
                p14.read_validated_provision_payload(bad_hash)

            good_hash = td / "good.hash"
            hval = "$6$saltsalt$0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ./01"
            good_hash.write_text(hval + "\n", encoding="utf-8")
            self.assertEqual(p14.read_validated_provision_payload(good_hash), (hval + "\n").encode("ascii"))

    def test_power_helper_rejects_invalid_inputs_safely(self) -> None:
        if NON_WSL_BASH is None:
            self.skipTest("Non-WSL bash not available")
        res = subprocess.run([NON_WSL_BASH, str(PWR_SH), "set-profile", "turbo-oc"], capture_output=True, text=True, timeout=15)
        self.assertNotEqual(res.returncode, 0)
        res2 = subprocess.run([NON_WSL_BASH, str(PWR_SH), "set-brightness", "999"], capture_output=True, text=True, timeout=15)
        self.assertNotEqual(res2.returncode, 0)
        res3 = subprocess.run([NON_WSL_BASH, str(PWR_SH), "status"], capture_output=True, text=True, timeout=15)
        self.assertEqual(res3.returncode, 0)


if __name__ == "__main__":
    unittest.main()
