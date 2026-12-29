#!/usr/bin/env python3
"""Validate exact experimental ARM64 inputs and rootfs only; never flash or boot."""
import argparse
import hashlib
import json
import re
import struct
import tarfile
from pathlib import Path, PurePosixPath

KREL = '7.1.3-cyberdeck-tbx304l-gapps-exp'
BIN_NAMES = ['cyberdeckd','cyberdeckctl','cyberdeck-shell','cyberdeck-firstboot','cyberdeck-desktop']
KERNEL_HASHES = {
    'Image.gz':'4be26c572578d8858de9c401a449528627d8bf4c63e8ad22567076003dca9530',
    'msm8917-lenovo-tbx304l-cyberdeck.dtb':'fa4fb63df73f8827cd8752b009abee99bd5e47eab8b224d5000a0912877e5536',
    'Image.gz-dtb':'005dcd092c6a6e5421fb1b26a88f8c8d0f8663bce6d42da3a6e2bfdbf488b376',
    f'modules-{KREL}.tar.xz':'5053513885707bccd9dcdb25a0c11c88a370753bfbb9135beb26aea292c56e86',
}
MODULE_ARCHIVE = f'modules-{KREL}.tar.xz'
WAYDROID = '1.6.3+ds-3~bpo13+1'

def require(test, msg):
    if not test:
        raise ValueError(msg)

def sha(path):
    require(path.is_file() and not path.is_symlink(), f'not a regular file: {path.name}')
    with path.open('rb') as f:
        return hashlib.file_digest(f,'sha256').hexdigest()

def arm64_elf(data):
    return len(data)>=64 and data[:6] == b'\x7fELF\x02\x01' and struct.unpack_from('<H',data,18)[0] == 183

def clean_member(name):
    p=PurePosixPath(name)
    require(not p.is_absolute() and '..' not in p.parts, f'unsafe archive path {name}')
    return '/'.join(p.parts)

def module_path(name):
    if name.startswith('usr/lib/modules/'):
        return name[4:]
    return name

def verify_kernel(directory):
    require(not directory.is_symlink(), 'kernel directory symlink refused')
    for name,expected in KERNEL_HASHES.items():
        require(sha(directory/name)==expected, f'kernel identity mismatch: {name}')
    exact = {}
    count = 0
    prefix=f'lib/modules/{KREL}'
    with tarfile.open(directory/MODULE_ARCHIVE,'r:xz') as archive:
        seen=set()
        for member in archive:
            name=clean_member(member.name)
            require(name not in seen, f'duplicate module archive member {name}');seen.add(name)
            require(name in ('lib/modules',prefix) or name.startswith(prefix+'/'), f'unexpected module archive member: {name}')
            require(member.isdir() or member.isfile(), f'unsafe module archive entry: {name}')
            if member.isfile():
                data=archive.extractfile(member).read()
                exact[name]=hashlib.sha256(data).hexdigest()
                if name.endswith('.ko'):
                    require(arm64_elf(data), f'not ARM64 module: {name}')
                    require((b'vermagic='+KREL.encode()+b' ') in data, f'wrong kernel vermagic: {name}')
                    count+=1
    require(count==306, f'expected 306 modules, got {count}')
    return exact, count

def verify_binaries(directory, source_commit):
    require(re.fullmatch(r'[0-9a-f]{40}',source_commit), 'invalid source commit')
    doc=json.loads((directory/'binary-provenance.json').read_text())
    require(doc.get('source_commit')==source_commit and doc.get('arch')=='arm64', 'binary source/architecture provenance mismatch')
    hashes=doc.get('sha256',{})
    require(set(hashes)==set(BIN_NAMES), 'binary manifest must cover exact 5 binaries')
    for name in BIN_NAMES:
        p=directory/name
        require(sha(p)==hashes[name], f'binary SHA mismatch: {name}')
        with p.open('rb') as f: require(arm64_elf(f.read(64)), f'not ARM64 ELF: {name}')
    return hashes

def verify_rootfs(out, project, modules, hashes):
    manifest=json.loads((out/'manifest-v2.json').read_text())
    p=out/'rootfs-tablet-arm64-v2.tar.xz'
    require(manifest.get('rootfs')==p.name and manifest.get('sha256')==sha(p) and manifest.get('size_bytes')==p.stat().st_size, 'rootfs archive identity mismatch')
    for flag in ('allow_flash','emmc_writes_allowed','android_image_bundled','gapps_bundled'):
        require(manifest.get(flag) is False, f'{flag} must be false')
    require(manifest.get('waydroid_runtime_opt_in')==1 and manifest.get('nonfree_firmware_enabled')==0, 'wrong rootfs opt-in')
    require(manifest.get('kernel_modules_release')==KREL, 'wrong rootfs modules release')
    lines=(out/'packages-v2.txt').read_text().splitlines()
    require(f'waydroid={WAYDROID}' in lines,'Waydroid package version absent')
    require(any(x.startswith('python3-gbinder=') for x in lines) and any(x.startswith('dnsmasq-base=') for x in lines),'runtime deps absent')
    expected={f'usr/bin/{k}':v for k,v in hashes.items()}
    expected.update(modules)
    expected['usr/local/sbin/cyberspace-waydroid']=sha(project/'scripts/linux/cyberspace-waydroid.py')
    expected['etc/systemd/system/waydroid-container.service.d/10-cyberspace-guard.conf']=sha(project/'distro/waydroid/10-cyberspace-guard.conf')
    found=set(); names=set(); shadow_ok=False; entries=0
    image_paths={'var/lib/waydroid/images/system.img','var/lib/waydroid/images/vendor.img','etc/waydroid-extra/images/system.img','etc/waydroid-extra/images/vendor.img'}
    with tarfile.open(p,'r|xz') as archive:
        for member in archive:
            name=module_path(clean_member(member.name)); entries+=1
            require(name not in names, f'duplicate rootfs archive member {name}');names.add(name)
            require(name not in image_paths and not ('waydroid' in name.lower() and name.endswith(('/system.img','/vendor.img'))), f'forbidden Android image: {name}')
            require(not (name.startswith('etc/systemd/system/') and '.wants/' in name and name.endswith('/waydroid-container.service')), 'container auto-start symlink present')
            if name=='etc/shadow':
                require(member.isfile(),'shadow is not regular');data=archive.extractfile(member).read().decode();shadow_ok=any(line.startswith('root:!') or line.startswith('root:*') for line in data.splitlines())
            if name in expected:
                require(member.isfile(), f'nonregular expected rootfs member {name}')
                require(hashlib.sha256(archive.extractfile(member).read()).hexdigest()==expected[name], f'rootfs file digest mismatch: {name}');found.add(name)
    require(found==set(expected), f'missing required members: {sorted(set(expected)-found)[:8]}')
    require(shadow_ok,'root is not locked')
    require(entries==manifest.get('filesystem_entries'), 'rootfs entry count mismatch')
    return {'rootfs_sha256':manifest['sha256'],'rootfs_size_bytes':p.stat().st_size,'matched_members':len(found),'physical_boot':'NOT_TESTED','android_boot':'NOT_TESTED','gapps_bundled':False,'allow_flash':False,'emmc_writes_allowed':False}

def main():
    ap=argparse.ArgumentParser();ap.add_argument('--kernel',type=Path,required=True);ap.add_argument('--bins',type=Path);ap.add_argument('--source-commit');ap.add_argument('--rootfs',type=Path);ap.add_argument('--project',type=Path);args=ap.parse_args()
    modules,count=verify_kernel(args.kernel); result={'kernel_release':KREL,'kernel_sha256':KERNEL_HASHES,'matched_arm64_modules':count,'module_files':len(modules),'physical_boot':'NOT_TESTED'}
    if args.bins:
        require(args.source_commit is not None, '--source-commit required with --bins'); hashes=verify_binaries(args.bins,args.source_commit);result['binary_sha256']=hashes;result['source_commit']=args.source_commit
    if args.rootfs:
        require(args.bins is not None and args.project is not None, '--rootfs requires --bins and --project');result.update(verify_rootfs(args.rootfs,args.project,modules,hashes))
    print(json.dumps(result,indent=2))
if __name__=='__main__': main()
