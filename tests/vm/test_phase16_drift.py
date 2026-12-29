"""Selected production brand integrity and actual UI/packaging wiring."""
import hashlib
from pathlib import Path
import struct
import unittest
import xml.etree.ElementTree as ET

ROOT = Path(__file__).resolve().parents[2]
UI = ROOT / 'crates/shell/ui'
ASSETS = UI / 'assets'
PREFIX = 'cyberspaceos-01-drift-'

class DriftBrandTests(unittest.TestCase):
    def test_only_selected_brand_assets_and_exact_production_hashes(self):
        rows = (ASSETS / 'DRIFT-SHA256SUMS').read_text().splitlines()
        expected = dict((name, digest) for digest, name in (r.split('  ') for r in rows))
        self.assertEqual(set(expected), {p.name for p in ASSETS.glob('cyberspaceos-*')})
        self.assertEqual(len(expected), 26)
        for name, digest in expected.items():
            self.assertTrue(name.startswith(PREFIX))
            self.assertEqual(hashlib.sha256((ASSETS / name).read_bytes()).hexdigest(), digest)
        self.assertEqual(expected[PREFIX+'black.svg'], '151abcf5ae734618c35c058531cb876678dea4c0177051494f359f9caa108a1c')
        self.assertEqual(expected[PREFIX+'white.svg'], 'b95ad599bff6bfadbe25db4e53c40c6141d05ee4c4689ecd726b02817ec031fa')

    def test_mark_contrast_and_transparent_png_variants(self):
        paths = []
        for tone, color in [('black','#101216'),('white','#FFFFFF')]:
            doc = ET.parse(ASSETS / (PREFIX+tone+'.svg'))
            group = doc.getroot().find('{http://www.w3.org/2000/svg}g')
            self.assertEqual(group.attrib['fill'].upper(), color.upper())
            paths.append(group.find('{http://www.w3.org/2000/svg}path').attrib['d'])
            for size in (16,24,32,48,64,128,256,512,768,1024):
                data = (ASSETS/(PREFIX+tone+f'-{size}.png')).read_bytes()
                self.assertEqual(data[:8], b'\x89PNG\r\n\x1a\n')
                self.assertEqual(struct.unpack('>II',data[16:24]),(size,size))
                self.assertEqual(data[25],6,'RGBA PNG required')
        self.assertEqual(paths[0],paths[1])

    def test_native_views_and_packaged_panel_reference_selected_asset(self):
        for name in ('desktop_shell.slint','firstboot.slint','status_bar.slint','desktop_icons.slint'):
            text=(UI/name).read_text()
            for tone in ('black','white'):
                self.assertIn(PREFIX+tone+'.svg',text)
            self.assertNotIn('cyberspaceos-logo.svg',text)
        self.assertIn('brand-on-dark: true', (UI/'desktop_shell.slint').read_text())
        builder=(ROOT/'scripts/linux/build-tablet-rootfs-v2.sh').read_text()
        self.assertIn(PREFIX+'black.svg',builder)
        self.assertIn(PREFIX+'white-64.png',builder)
        self.assertIn('/usr/share/cyberspaceos/logo-white-64.png',builder)
        self.assertIn('/usr/share/cyberspaceos/logo-white-64.png',(ROOT/'distro/waybar/style.css').read_text())
        self.assertIn(PREFIX+'black-wordmark.svg',(ROOT/'README.md').read_text())
        workflow=(ROOT/'.github/workflows/build-phase16-touch-home.yml').read_text()
        self.assertIn(PREFIX+'white-64.png /usr/share/cyberspaceos/logo-white-64.png', workflow)

if __name__ == '__main__':
    unittest.main()
