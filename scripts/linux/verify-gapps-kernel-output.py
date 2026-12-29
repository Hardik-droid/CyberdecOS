#!/usr/bin/env python3
"""Offline fail-closed evidence checker for a completed ARM64 experimental kernel bundle."""
import argparse
import gzip
import hashlib
import json
from pathlib import Path, PurePosixPath
import re
import struct
import subprocess
import tarfile

EXPECTED_RELEASE="7.1.3-cyberdeck-tbx304l-gapps-exp"
EXPECTED_DTB="fa4fb63df73f8827cd8752b009abee99bd5e47eab8b224d5000a0912877e5536"

def digest(p):
    h=hashlib.sha256()
    with p.open("rb") as f:
        for c in iter(lambda:f.read(1024*1024),b""): h.update(c)
    return h.hexdigest()

def run(*args):
    return subprocess.run(args, check=True, text=True, stdout=subprocess.PIPE).stdout

def check(root: Path, vmlinux: Path):
    image=root/"Image.gz"
    dtb=root/"msm8917-lenovo-tbx304l-cyberdeck.dtb"
    pair=root/"Image.gz-dtb"
    rel=(root/"reports/kernel-release.txt").read_text().strip()
    if rel!=EXPECTED_RELEASE: raise ValueError("Unexpected kernel release")
    if digest(dtb)!=EXPECTED_DTB: raise ValueError("Wrong board target DTB")
    total=0
    with gzip.open(image,"rb") as f:
        hdr=f.read(64); total+=len(hdr)
        if len(hdr)!=64 or hdr[56:60]!=b"ARM\x64": raise ValueError("Not a Linux ARM64 Image header")
        for block in iter(lambda:f.read(1024*1024),b""): total+=len(block)
    expected=hashlib.sha256()
    for p in (image,dtb):
        with p.open("rb") as f:
            for c in iter(lambda:f.read(1024*1024),b""):expected.update(c)
    if expected.hexdigest()!=digest(pair) or pair.stat().st_size!=image.stat().st_size+dtb.stat().st_size:
        raise ValueError("Image/DTB concat mismatch")
    elf=run("aarch64-linux-gnu-readelf","-h",str(vmlinux))
    if not re.search(r"Machine:\s*AArch64",elf):raise ValueError("vmlinux is not AArch64")
    symbols=run("aarch64-linux-gnu-nm","--defined-only",str(vmlinux))
    for symbol in ("binder_init","init_binderfs"):
        if not re.search(rf"\s{symbol}$", symbols, re.M): raise ValueError("Missing linked Binder symbol "+symbol)
    module_file=root/f"modules-{rel}.tar.xz"
    modules=[]
    expected_prefix=PurePosixPath("lib/modules")/rel
    with tarfile.open(module_file,"r:xz") as tf:
        for m in tf:
            p=PurePosixPath(m.name)
            if p.is_absolute() or ".." in p.parts or m.issym() or m.islnk() or not (m.isdir() or m.isfile()):
                raise ValueError("Unexpected tar path/member: "+m.name)
            if m.isfile() and str(p).endswith(".ko"):
                if expected_prefix not in p.parents:raise ValueError("Wrong module release path")
                f=tf.extractfile(m); hdr=f.read(20)
                if hdr[:4]!=b'\x7fELF' or hdr[4:6]!=b'\x02\x01' or struct.unpack("<H",hdr[18:20])[0]!=183:
                    raise ValueError("Wrong ARM64 module "+m.name)
                modules.append(p.name)
    for req in ("nf_tables.ko","nft_masq.ko","nft_chain_nat.ko","nft_ct.ko","erofs.ko","overlay.ko","bridge.ko","veth.ko"):
        if req not in modules:raise ValueError("Required module absent: "+req)
    return {"kernel_release":rel, "image_sha256":digest(image),"image_uncompressed_bytes":total,
            "dtb_sha256":digest(dtb),"image_dtb_sha256":digest(pair),"modules_sha256":digest(module_file),
            "modules_count":len(modules),"linked_binder_symbols":["binder_init","init_binderfs"],
            "status":"KERNEL/DTB/MODULE ARTIFACT VERIFIED; NOT a matched rootfs, boot image or tablet runtime proof."}

if __name__=="__main__":
    p=argparse.ArgumentParser(description=__doc__);p.add_argument("artifact",type=Path);p.add_argument("vmlinux",type=Path);a=p.parse_args()
    try: print(json.dumps(check(a.artifact,a.vmlinux),indent=2))
    except (ValueError,OSError,tarfile.TarError,subprocess.CalledProcessError) as exc: raise SystemExit("BLOCKED: "+str(exc))
