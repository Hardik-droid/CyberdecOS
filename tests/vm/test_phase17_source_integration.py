"""Static source integration and no-device-operation guards."""
import hashlib
import json
from pathlib import Path
import subprocess
import sys
import unittest

ROOT=Path(__file__).resolve().parents[2]
def text(path): return (ROOT/path).read_text()
class SourceGuards(unittest.TestCase):
    def test_manual_workflow_exact_guarded_rootfs(self):
        workflow=text(".github/workflows/build-phase17-experimental-rootfs.yml")
        self.assertIn("workflow_dispatch:",workflow)
        self.assertNotIn("  push:",workflow)
        self.assertIn("permissions:\n  contents: read\n  actions: read",workflow)
        self.assertIn("verify_combined_rootfs.py",workflow)
        self.assertIn('--source-commit "$GITHUB_SHA"',workflow)
        self.assertIn('build-phase16-waydroid-rootfs-ci.sh',workflow)
        self.assertNotIn('package-phase16-ramboot.sh',workflow)
        self.assertNotIn('fastboot',workflow)
    def test_opt_in_and_no_proprietary_payload(self):
        b=text("scripts/linux/build-tablet-rootfs-v2.sh")
        self.assertIn('CYBERSPACE_INCLUDE_WAYDROID:-0',b)
        self.assertIn('"gapps_bundled": false',b)
        self.assertIn('"android_image_bundled": false',b)
        self.assertIn('"allow_flash": false',b)
        self.assertIn('"emmc_writes_allowed": false',b)
    def test_exact_kernel_config_pass_and_panel_not_applied(self):
        cfg=ROOT/"device/lenovo-tbx304l/kernel/cyberdeck-gapps-experimental.kernel.config"
        result=subprocess.run([sys.executable,str(ROOT/"scripts/linux/android-kconfig-audit.py"),str(cfg)],capture_output=True,text=True)
        self.assertEqual(result.returncode,0,result.stdout+result.stderr)
        self.assertIn("PASS: 49 selected configuration checks",result.stdout)
        builder=text("scripts/linux/build-phase17-gapps-kernel.sh")
        self.assertIn("ff52314fba7f37c54a1d859572ead3784be6e241",builder)
        self.assertNotIn("panel65-opt-in.patch",builder)
        self.assertTrue((ROOT/"docs/experimental/panel65/panel65-opt-in.patch").is_file())
    def test_font_provenance(self):
        directory=ROOT/"crates/shell/ui/assets/fonts/inter-4.1"
        rows=[x for x in (directory/"PROVENANCE.txt").read_text().splitlines() if len(x.split())==2 and len(x.split()[0])==64]
        self.assertEqual(len(rows),6)
        for row in rows:
            digest,name=row.split();self.assertEqual(hashlib.sha256((directory/name).read_bytes()).hexdigest(),digest)
        self.assertIn("SIL OPEN FONT LICENSE", (directory/"OFL.txt").read_text().upper())
    def test_state_explicitly_blocked(self):
        s=json.loads(text("STATE.json"));self.assertEqual(s["active_phase"],"17")
        p=s["phases"]["17"];self.assertEqual(p["status"],"BLOCKED")
        v=p["component_validation"]
        self.assertEqual(v["default_panel_hz"],60);self.assertEqual(v["physical_boot"],"NOT_TESTED")
        self.assertFalse(v["allow_flash"]);self.assertFalse(v["emmc_writes_allowed"]);self.assertFalse(v["gapps_bundled"])
if __name__=="__main__": unittest.main()
