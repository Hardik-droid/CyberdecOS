import hashlib
import importlib.util
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[2]
SCRIPT = ROOT / "scripts/linux/cyberspace-waydroid.py"
spec = importlib.util.spec_from_file_location("waydroid_guard", SCRIPT)
guard = importlib.util.module_from_spec(spec)
spec.loader.exec_module(guard)


class PairTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.d = Path(self.tmp.name)
        self.manifest = {
            "arch": "arm64", "system_type": "VANILLA", "authorized": True,
            "provenance": "synthetic test fixture only", "images": {},
        }
        for name in ["system.img", "vendor.img"]:
            blob = bytearray(4096); blob[1080:1082] = b"\x53\xef"
            (self.d/name).write_bytes(blob)
            self.manifest["images"][name] = {"bytes": len(blob), "sha256": hashlib.sha256(blob).hexdigest()}
        self.write()
    def tearDown(self):
        self.tmp.cleanup()
    def write(self):
        (self.d/"manifest.json").write_text(json.dumps(self.manifest))
    def test_cli_positive(self):
        p = subprocess.run([sys.executable,str(SCRIPT),"pair","--directory",str(self.d)],
                           capture_output=True,text=True)
        self.assertEqual(p.returncode,0,p.stdout)
        self.assertEqual(json.loads(p.stdout)["runtime"],"NOT_TESTED")
    def test_unauthorized(self):
        self.manifest["authorized"] = False; self.write()
        with self.assertRaisesRegex(guard.Blocked,"authorization"):
            guard.verify_pair(self.d)
    def test_wrong_arch(self):
        self.manifest["arch"] = "x86_64"; self.write()
        with self.assertRaisesRegex(guard.Blocked,"arm64"):
            guard.verify_pair(self.d)
    def test_missing_vendor(self):
        (self.d/"vendor.img").unlink()
        with self.assertRaisesRegex(guard.Blocked,"vendor.img"):
            guard.verify_pair(self.d)
    def test_corrupt_hash(self):
        path = self.d/"vendor.img"; blob = bytearray(path.read_bytes()); blob[1] = 1; path.write_bytes(blob)
        with self.assertRaisesRegex(guard.Blocked,"SHA-256 mismatch"):
            guard.verify_pair(self.d)
    def test_bad_filesystem_even_correct_digest(self):
        blob = b"a"*4096; (self.d/"vendor.img").write_bytes(blob)
        self.manifest["images"]["vendor.img"]["sha256"] = hashlib.sha256(blob).hexdigest(); self.write()
        with self.assertRaisesRegex(guard.Blocked,"ext4/EROFS"):
            guard.verify_pair(self.d)
    def test_symlink(self):
        p = self.d/"vendor.img"; p.unlink(); p.symlink_to(self.d/"system.img")
        with self.assertRaisesRegex(guard.Blocked,"unsafe"):
            guard.verify_pair(self.d)


class MountTests(unittest.TestCase):
    def setUp(self):
        self.mounts = [{"target":str(t), "maj:min":"8:1", "fstype":"ext4", "options":opt, "fsroot":root}
                        for t,opt,root in [(guard.IMAGES,"ro,nosuid,nodev","/images"),
                                          (guard.STATE,"rw,nosuid,nodev","/state"),
                                          (guard.USER_STATE,"rw,nosuid,nodev","/userdata")]]
        self.paths = {"8:1":"/sys/devices/pci/usb1/1-1/host0/block/sda/sda1",
                      "179:1":"/sys/devices/mmc_host/mmc0/mmc0:0001/block/mmcblk0/mmcblk0p1"}
    def check(self):
        return guard.checked_external_mounts(self.mounts,self.paths.get)
    def test_external_pass(self):
        self.check()
    def test_internal_blocked(self):
        self.mounts[0]["maj:min"]="179:1"
        with self.assertRaisesRegex(guard.Blocked,"eMMC"):
            self.check()
    def test_already_mounted_internal_blocked(self):
        self.mounts.append({"target":"/mnt/private","maj:min":"179:1"})
        with self.assertRaisesRegex(guard.Blocked,"already mounted"):
            self.check()
    def test_ram_mount_blocked(self):
        self.mounts[1]["maj:min"]="0:12"
        with self.assertRaisesRegex(guard.Blocked,"not a physical"):
            self.check()
    def test_no_rw_images(self):
        self.mounts[0]["options"]="rw"
        with self.assertRaisesRegex(guard.Blocked,"mount mode"):
            self.check()
    def test_no_overlapping_directories(self):
        self.mounts[2]["fsroot"]="/state/data"
        with self.assertRaisesRegex(guard.Blocked,"overlap"):
            self.check()
    def test_missing_one_mount(self):
        self.mounts.pop()
        with self.assertRaisesRegex(guard.Blocked,"mountpoint"):
            self.check()
    def test_non_external_block(self):
        self.paths["8:1"]="/sys/devices/pci/block/sda/sda1"
        with self.assertRaisesRegex(guard.Blocked,"unverified external"):
            self.check()


if __name__=="__main__":
    unittest.main()
