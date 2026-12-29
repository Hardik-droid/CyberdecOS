import hashlib,io,json,struct,tarfile,tempfile,unittest
from pathlib import Path
import sys
sys.path.insert(0,str(Path(__file__).resolve().parents[2] / "scripts/linux"))
import verify_combined_rootfs as v

def digest(x): return hashlib.sha256(x).hexdigest()
def elf(machine=183):
    b=bytearray(64);b[:6]=b'\x7fELF\x02\x01';struct.pack_into('<H',b,18,machine);return bytes(b)
class Gate(unittest.TestCase):
    def setUp(self):
        self.temp=tempfile.TemporaryDirectory(dir='.')
        self.base=Path(self.temp.name);self.bins=self.base/'bins';self.bins.mkdir();self.project=self.base/'src';self.out=self.base/'out';self.out.mkdir(); self.commit='a'*40
        self.hashes={x:digest(elf()) for x in v.BIN_NAMES}
        for x in v.BIN_NAMES:(self.bins/x).write_bytes(elf())
        (self.bins/'binary-provenance.json').write_text(json.dumps({'source_commit':self.commit,'arch':'arm64','sha256':self.hashes}))
        self.guard=self.project/'scripts/linux/cyberspace-waydroid.py';self.guard.parent.mkdir(parents=True);self.guard.write_bytes(b'guard')
        self.drop=self.project/'distro/waydroid/10-cyberspace-guard.conf';self.drop.parent.mkdir(parents=True);self.drop.write_bytes(b'drop')
        self.module=f'lib/modules/{v.KREL}/kernel/overlay.ko';self.modules={self.module:digest(b'example-module')}
        self.files={f'usr/bin/{x}':elf() for x in v.BIN_NAMES}
        self.files.update({'usr/'+self.module:b'example-module','usr/local/sbin/cyberspace-waydroid':b'guard','etc/systemd/system/waydroid-container.service.d/10-cyberspace-guard.conf':b'drop','etc/shadow':b'root:!:0:0:99999:7:::\n'})
    def tearDown(self): self.temp.cleanup()
    def archive(self,changes=None):
        f=self.out/'rootfs-tablet-arm64-v2.tar.xz'
        with tarfile.open(f,'w:xz') as t:
            for k,b in self.files.items():
                i=tarfile.TarInfo(k);i.size=len(b);t.addfile(i,io.BytesIO(b))
        m={'rootfs':f.name,'sha256':digest(f.read_bytes()),'size_bytes':f.stat().st_size,'allow_flash':False,'emmc_writes_allowed':False,'android_image_bundled':False,'gapps_bundled':False,'waydroid_runtime_opt_in':1,'nonfree_firmware_enabled':0,'kernel_modules_release':v.KREL,'filesystem_entries':len(self.files)}
        m.update(changes or {});(self.out/'manifest-v2.json').write_text(json.dumps(m));(self.out/'packages-v2.txt').write_text(f'waydroid={v.WAYDROID}\npython3-gbinder=1\ndnsmasq-base=1\n')
    def test_exact_binaries_pass(self): self.assertEqual(v.verify_binaries(self.bins,self.commit),self.hashes)
    def test_x86_binary_rejected(self):
        x=v.BIN_NAMES[0];(self.bins/x).write_bytes(elf(62));self.hashes[x]=digest(elf(62));(self.bins/'binary-provenance.json').write_text(json.dumps({'source_commit':self.commit,'arch':'arm64','sha256':self.hashes}))
        with self.assertRaisesRegex(ValueError,'not ARM64'):v.verify_binaries(self.bins,self.commit)
    def test_source_mismatch(self):
        with self.assertRaisesRegex(ValueError,'provenance'):v.verify_binaries(self.bins,'b'*40)
    def test_valid_rootfs(self):
        self.archive();self.assertEqual(v.verify_rootfs(self.out,self.project,self.modules,self.hashes)['android_boot'],'NOT_TESTED')
    def test_flash_flag(self):
        self.archive({'allow_flash':True})
        with self.assertRaisesRegex(ValueError,'allow_flash'):v.verify_rootfs(self.out,self.project,self.modules,self.hashes)
    def test_gapps_forbidden(self):
        self.files['var/lib/waydroid/images/system.img']=b'no';self.archive()
        with self.assertRaisesRegex(ValueError,'forbidden Android image'):v.verify_rootfs(self.out,self.project,self.modules,self.hashes)
    def test_bad_module(self):
        self.files['usr/'+self.module]=b'changed';self.archive()
        with self.assertRaisesRegex(ValueError,'digest mismatch'):v.verify_rootfs(self.out,self.project,self.modules,self.hashes)
    def test_unlocked_root(self):
        self.files['etc/shadow']=b'root:plaintext:0:0:99999:7:::\n';self.archive()
        with self.assertRaisesRegex(ValueError,'root is not locked'):v.verify_rootfs(self.out,self.project,self.modules,self.hashes)
    def test_missing_file(self):
        del self.files['usr/bin/cyberdeck-desktop'];self.archive()
        with self.assertRaisesRegex(ValueError,'missing required'):v.verify_rootfs(self.out,self.project,self.modules,self.hashes)
    def test_path_traversal(self):
        self.files['../outside']=b'escape';self.archive()
        with self.assertRaisesRegex(ValueError,'unsafe archive path'):v.verify_rootfs(self.out,self.project,self.modules,self.hashes)
if __name__=='__main__':unittest.main(verbosity=2)
