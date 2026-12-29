import hashlib
import importlib.util
from pathlib import Path
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
spec = importlib.util.spec_from_file_location('prepare_phase16_init', ROOT / 'scripts/linux/prepare-phase16-init.py')
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)

class Phase16InitTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.path = Path(self.tmp.name) / 'rootfs-tablet-arm64-v2.tar.xz'
        with self.path.open('wb') as f:
            f.truncate(128 * module.MIB)
        with self.path.open('rb') as f:
            digest = hashlib.file_digest(f, 'sha256').hexdigest()
        self.manifest = dict(rootfs=self.path.name, sha256=digest, size_bytes=self.path.stat().st_size,
            uncompressed_bytes=550 * module.MIB, filesystem_entries=25000,
            allow_flash=False, emmc_writes_allowed=False)
        self.source = (ROOT / 'distro/init/tablet-ramboot-init.sh').read_text()
    def test_exact_digest_and_guard(self):
        script, report = module.make_init(self.source, self.manifest, self.path, 'p16-test')
        self.assertIn(f'EXPECTED_ROOTFS_SHA256="{self.manifest["sha256"]}"', script)
        self.assertIn('RB_STAGE_06_SHA256_MISMATCH', script)
        self.assertIn(f'MAX_ROOTFS_BYTES_HARD={self.path.stat().st_size}', script)
        self.assertLessEqual(report['peak_required_kib'], module.MAX_PEAK_KIB)
        self.assertFalse(report['physical_mem_available_verified'])
    def test_bad_digest_rejected(self):
        bad = dict(self.manifest, sha256='0'*64)
        with self.assertRaisesRegex(ValueError, 'digest mismatch'):
            module.make_init(self.source, bad, self.path, 'p16-test')
    def test_overbudget_rejected(self):
        bad = dict(self.manifest, uncompressed_bytes=1800 * module.MIB)
        with self.assertRaisesRegex(ValueError, 'RAM budget'):
            module.make_init(self.source, bad, self.path, 'p16-test')
    def test_flash_flags_rejected(self):
        with self.assertRaisesRegex(ValueError, 'unsafe'):
            module.make_init(self.source, dict(self.manifest, allow_flash=True), self.path, 'p16-test')

if __name__ == '__main__':
    unittest.main()
