import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest
import xml.etree.ElementTree as ET

ROOT = Path(__file__).resolve().parents[2]

class WorkspaceIntegrationTests(unittest.TestCase):
    def test_panel_actions_wiring_and_keyboard_toggle(self):
        config = json.loads((ROOT / 'distro/waybar/config.jsonc').read_text())
        for name, action in [('start','apps'), ('home','home'), ('controls','controls')]:
            self.assertEqual(config['custom/'+name]['on-click'], 'cyberdeck-home-action '+action)
        self.assertEqual(config['custom/osk']['on-click'], 'pkill -RTMIN -x wvkbd-mobintl')
        self.assertEqual(config['custom/terminal']['on-click'], 'foot')
        rc = ET.parse(ROOT / 'distro/labwc/rc.xml')
        self.assertEqual(rc.find('.//touch').attrib['deviceName'], '')
        menu = (ROOT / 'distro/labwc/menu.xml').read_text()
        self.assertNotIn('--lock', menu)
        self.assertNotIn('--view terminal', menu)
        self.assertNotIn('--view diagnostics', menu)
        self.assertIn('pkill -RTMIN -x wvkbd-mobintl', menu)

    @unittest.skipIf(getattr(os, 'geteuid', lambda: 0)() == 0, 'panel script intentionally refuses root')
    def test_atomic_mailbox_and_focus_fixture(self):
        script = ROOT / 'distro/labwc/cyberdeck-home-action.sh'
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            fixture = tmp / 'wlrctl'
            fixture.write_text('#!/bin/sh\nprintf "%s\\n" "$@" > "$XDG_RUNTIME_DIR/focus.log"\n')
            fixture.chmod(0o755)
            env = dict(os.environ, XDG_RUNTIME_DIR=str(tmp), PATH=str(tmp)+':'+os.environ.get('PATH',''))
            for action in ['apps','home','controls','notices']:
                result = subprocess.run(['sh',str(script),action],env=env,check=False,capture_output=True,text=True)
                self.assertEqual(result.returncode,0,result.stderr)
                self.assertEqual((tmp/'cyberdeck-panel-action').read_text(),action+'\n')
                self.assertEqual((tmp/'focus.log').read_text().splitlines(),['toplevel','focus','title:CyberspaceOS Desktop'])
                self.assertEqual((tmp/'cyberdeck-panel-action').stat().st_mode & 0o777,0o600)
            result = subprocess.run(['sh',str(script),'arbitrary'],env=env,check=False,capture_output=True)
            self.assertEqual(result.returncode,2)
            self.assertEqual((tmp/'cyberdeck-panel-action').read_text(),'notices\n')

    def test_rootfs_has_required_gui_packages_and_real_session(self):
        builder = (ROOT / 'scripts/linux/build-tablet-rootfs-v2.sh').read_text()
        self.assertIn('GUI_PKGS="labwc,cage,xwayland,', builder)
        self.assertIn('network-manager,polkitd,',builder)
        self.assertIn('cyberdeck-home-action.sh',builder)
        self.assertIn('--layout desktop',(ROOT/'distro/labwc/autostart').read_text())
        session = (ROOT/'distro/labwc/cyberdeck-labwc-session.sh').read_text()
        self.assertIn('pipewire.socket',session)
        self.assertIn('dbus-run-session',session)

if __name__ == '__main__': unittest.main()
