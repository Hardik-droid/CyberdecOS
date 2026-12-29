#!/usr/bin/env python3
"""Synthetic release fixtures: no hardware access or actual OS boot is performed."""
from __future__ import annotations

import gzip
import io
import json
from pathlib import Path
import struct
import subprocess
import sys
import tarfile
import tempfile
import unittest

REPO = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(REPO / "scripts" / "linux"))
import android_bootimg as ab
import validate_touch_release as v


def newc(files: dict[str, tuple[int, bytes]]) -> bytes:
    out = bytearray()
    for ino, (name, (mode, body)) in enumerate([*files.items(), ("TRAILER!!!", (0, b""))], 1):
        encoded = name.encode() + b"\0"
        fields = (ino, mode, 0, 0, 1, 0, len(body), 0, 0, 0, 0, len(encoded), 0)
        out.extend(b"070701" + b"".join(f"{n:08x}".encode() for n in fields) + encoded)
        out.extend(b"\0" * (-len(out) % 4))
        out.extend(body)
        out.extend(b"\0" * (-len(out) % 4))
    return gzip.compress(out, mtime=0)


class ReleaseValidation(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.directory = Path(self.temp.name)
        (self.directory / "reports").mkdir()

    def tearDown(self):
        self.temp.cleanup()

    def put_json(self, name, doc):
        (self.directory / name).write_text(json.dumps(doc))

    def fixture(self, *, stale_digest=False, absent_session=False, overlay=False, flash=False, unsafe_cmdline=False, wrong_arch=False, stale_firstboot=False):
        d = self.directory
        elf = bytearray(64)
        elf[:6] = b"\x7fELF\x02\x01"
        elf[18:20] = b"\x3e\0" if wrong_arch else b"\xb7\0"
        with tarfile.open(d / v.ROOTFS, "w:xz") as tf:
            for name in (*v.ROOT_EXECUTABLES, *v.ROOT_FILES):
                if absent_session and name == "usr/local/bin/cyberdeck-session":
                    continue
                # Exercise usrmerge symlink resolution instead of relying on
                # a literal tar member for the ramboot's /sbin/init path.
                if name == "sbin/init":
                    alias = tarfile.TarInfo("sbin")
                    alias.type = tarfile.SYMTYPE
                    alias.linkname = "usr/sbin"
                    tf.addfile(alias)
                    name = "usr/sbin/init"
                body = bytes(elf)
                if name == "usr/local/bin/cyberdeck-session":
                    body = b"#!/bin/sh\nid -u\ncyberdeck-labwc-session\ncyberdeck-cage-session\n"
                if name == "etc/cyberdeck/labwc/autostart":
                    body = b"#!/bin/sh\nwaybar &\ncyberdeck-desktop &\n"
                t = tarfile.TarInfo(name)
                t.size = len(body)
                t.mode = 0o755
                tf.addfile(t, io.BytesIO(body))
        sha = v.digest(d / v.ROOTFS)
        size = (d / v.ROOTFS).stat().st_size
        archive_kib = (size + 1023) // 1024
        terms = {
            "ARCHIVE_BUDGET_KIB": archive_kib, "XZ_DICT_BUDGET_KIB": 65536,
            "EXTRACTED_BUDGET_KIB": 131072, "RUNTIME_BUDGET_KIB": 262144,
            "SAFETY_MARGIN_KIB": 196608,
        }
        peak = sum(terms.values())
        pinned = "f" * 64 if stale_digest else sha
        init = ("#!/bin/sh\n" + f'EXPECTED_ROOTFS_SHA256="{pinned}"\nBUILD_ID="p16-fixture"\n'
                + f"MAX_ROOTFS_BYTES_HARD={size}\n"
                + "\n".join(f"{k}={val}" for k, val in terms.items()) + "\n"
                + '''if [ "${actual_sha}" != "${EXPECTED_ROOTFS_SHA256}" ]; then
    rm -f "${ROOTFS_TAR}"
    rb_emit RB_STAGE_06_SHA256_MISMATCH
    return 1
fi
mount -t tmpfs tmpfs /newroot
cat > /newroot/etc/udev/rules.d/99-cyberdeck-no-automount-emmc.rules <<'EOF'
KERNEL=="mmcblk0*", ENV{UDISKS_IGNORE}="1", ENV{SYSTEMD_READY}="0"
EOF
rb_check_memory_budget || rb_safe_halt "insufficient_ram"
exec switch_root /newroot /sbin/init
''')
        files = {name: (0o100755, b"synthetic") for name in v.RAM_EXECUTABLES}
        files["etc/cyberdeck-overlay/cyberdeck-firstboot"] = (0o100755, b"stale" if stale_firstboot else bytes(elf))
        files["init"] = (0o100755, init.encode())
        files["etc/cyberdeck-overlay/cyberdeck-desktop-autostart.service"] = (
            0o100644, b"[Service]\nUser=cyber\nExecStart=/usr/local/bin/cyberdeck-session\n")
        if overlay:
            files["etc/cyberdeck-overlay/cyberdeck-shell"] = (0o100755, b"stale")
        ramdisk = newc(files)
        (d / "ramboot-initramfs.cpio.gz").write_bytes(ramdisk)
        kernel = bytearray(4096)
        struct.pack_into("<QQQ", kernel, 8, 0, 20_643_840, 0)
        kernel[56:60] = ab.ARM64_IMAGE_MAGIC
        dtb = bytearray(128)
        dtb[:4] = ab.FDT_MAGIC
        struct.pack_into(">I", dtb, 4, len(dtb))
        compressed = gzip.compress(kernel, mtime=0) + dtb
        (d / "Image.gz-dtb").write_bytes(compressed)
        cmdline = "cyberdeck.ramboot=1" + (" root=/dev/mmcblk0p1" if unsafe_cmdline else "")
        boot = ab.pack_bootimg_v0(compressed, ramdisk, 0x80000000, 2048, 0, 0x03600000, 0x03400000, cmdline, True)
        (d / v.BOOT).write_bytes(boot)
        self.put_json("reports/bootimg-verify.json", ab.unpack_and_verify(d / v.BOOT))
        common = dict(schema_version=1, phase="16", display_name="CyberspaceOS", rootfs=v.ROOTFS, sha256=sha, allow_flash=flash, emmc_writes_allowed=False)
        self.put_json("manifest.json", dict(common, target="tablet-tbx304l", arch="arm64", build_id="p16-fixture",
                                           boot_image=v.BOOT, boot_image_sha256=v.digest(d / v.BOOT),
                                           physical_boot="NOT_TESTED", rollback_tag="p14b-b07", peak_required_kib=peak))
        self.put_json("manifest-v2.json", dict(common, default_compositor="labwc", default_desktop="cyberdeck-desktop", size_bytes=size))
        self.put_json("reports/ram-budget.json", dict(rootfs_bytes=size, rootfs_sha256=sha, archive_kib=archive_kib,
            xz_dict_kib=65536, extracted_kib_with_margin=131072, runtime_kib=262144, safety_margin_kib=196608,
            peak_required_kib=peak, physical_mem_available_verified=False))
        for name in ("Phase15Final.py", "packages-v2.txt", "README-PHASE16.md"):
            (d / name).write_text("synthetic fixture\n")
        self.resign()

    def resign(self):
        d = self.directory
        (d / "SHA256SUMS").write_text("".join(f"{v.digest(d / name)}  {name}\n" for name in sorted(v.REQUIRED_SUMS)))

    def test_rejects_stale_firstboot_even_with_valid_bundle_hashes(self):
        self.fixture(stale_firstboot=True)
        with self.assertRaisesRegex(ValueError, "stale initramfs firstboot"):
            v.validate(self.directory)

    def test_complete_pair_passes(self):
        self.fixture()
        report = v.validate(self.directory)
        self.assertEqual(report["result"], "PASS")
        self.assertEqual(report["physical_boot"], "NOT_TESTED")

    def test_cli_exit_code(self):
        self.fixture()
        command = [sys.executable, str(REPO / "scripts/linux/validate_touch_release.py"), str(self.directory)]
        result = subprocess.run(command, capture_output=True, text=True, check=True)
        self.assertEqual(json.loads(result.stdout)["result"], "PASS")
        (self.directory / v.BOOT).write_bytes(b"tampered")
        failed = subprocess.run(command, capture_output=True, text=True)
        self.assertEqual(failed.returncode, 1)
        self.assertIn("artifact SHA-256 mismatch", failed.stderr)

    def test_stale_digest_in_correctly_checksummed_boot_rejected(self):
        self.fixture(stale_digest=True)
        with self.assertRaisesRegex(ValueError, "EXPECTED_ROOTFS_SHA256 binding mismatch"):
            v.validate(self.directory)

    def test_missing_dispatcher_rejected(self):
        self.fixture(absent_session=True)
        with self.assertRaisesRegex(ValueError, "missing rootfs entry: usr/local/bin/cyberdeck-session"):
            v.validate(self.directory)

    def test_overlay_cannot_replace_current_shell(self):
        self.fixture(overlay=True)
        with self.assertRaisesRegex(ValueError, "stale binary overlay"):
            v.validate(self.directory)

    def test_flashing_allowed_rejected_even_with_valid_digests(self):
        self.fixture(flash=True)
        with self.assertRaisesRegex(ValueError, "RAM-only policy"):
            v.validate(self.directory)

    def test_internal_root_cmdline_rejected(self):
        self.fixture(unsafe_cmdline=True)
        with self.assertRaisesRegex(ValueError, "not explicitly RAM-only"):
            v.validate(self.directory)

    def test_wrong_elf_architecture_rejected(self):
        self.fixture(wrong_arch=True)
        with self.assertRaisesRegex(ValueError, "wrong ELF architecture"):
            v.validate(self.directory)

    def test_separate_ramdisk_disagrees_with_embedded_payload(self):
        self.fixture()
        (self.directory / "ramboot-initramfs.cpio.gz").write_bytes(newc({"init": (0o100755, b"other")}))
        self.resign()
        with self.assertRaisesRegex(ValueError, "embedded boot payload digest mismatch"):
            v.validate(self.directory)

    def test_missing_checksum_entry_rejected(self):
        self.fixture()
        sums = self.directory / "SHA256SUMS"
        sums.write_text("\n".join(line for line in sums.read_text().splitlines() if not line.endswith(v.ROOTFS)))
        with self.assertRaisesRegex(ValueError, "missing SHA256SUMS"):
            v.validate(self.directory)


if __name__ == "__main__":
    unittest.main()
