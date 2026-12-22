#!/usr/bin/env python3
"""Unit tests for scripts/linux/android_bootimg.py (Android boot.img v0 packer/verifier)."""

from __future__ import annotations

import pathlib
import struct
import sys
import tempfile
import unittest

REPO_ROOT = pathlib.Path(__file__).resolve().parents[2]
sys.path.insert(0, str(REPO_ROOT / "scripts" / "linux"))

import android_bootimg as ab  # noqa: E402


def make_fake_kernel_with_dtb() -> bytes:
    # Minimal gzip magic header + filler + valid FDT magic (0xd00dfeed)
    return ab.GZIP_MAGIC + b"\x08\x00" + (b"\x00" * 64) + ab.FDT_MAGIC + (b"\x00" * 60)


def make_fake_ramdisk() -> bytes:
    return ab.GZIP_MAGIC + b"\x08\x00" + (b"\xaa" * 128)


class TestAndroidBootImg(unittest.TestCase):
    def test_pack_and_verify_roundtrip(self) -> None:
        kernel = make_fake_kernel_with_dtb()
        ramdisk = make_fake_ramdisk()
        img = ab.pack_bootimg_v0(
            kernel_bytes=kernel,
            ramdisk_bytes=ramdisk,
            base=0x80000000,
            page_size=2048,
            kernel_offset=0x00008000,
            ramdisk_offset=0x01000000,
            tags_offset=0x00000100,
            cmdline="console=tty0 earlycon=msm_hsl_uart,0x78B0000",
        )
        self.assertEqual(len(img) % 2048, 0)
        self.assertLessEqual(len(img), ab.MAX_BOOT_IMAGE_BYTES)

        with tempfile.TemporaryDirectory() as tmp:
            p = pathlib.Path(tmp) / "boot.img"
            p.write_bytes(img)
            report = ab.unpack_and_verify(p)
            self.assertEqual(report["header_version"], 0)
            self.assertEqual(report["page_size"], 2048)
            self.assertEqual(report["kernel_addr"], "0x80008000")
            self.assertEqual(report["ramdisk_addr"], "0x81000000")
            self.assertEqual(report["tags_addr"], "0x80000100")
            self.assertEqual(report["kernel_sha256"], ab.sha256_bytes(kernel))
            self.assertEqual(report["ramdisk_sha256"], ab.sha256_bytes(ramdisk))
            self.assertTrue(report["kernel_gzip_header"])
            self.assertTrue(report["ramdisk_gzip_header"])
            self.assertTrue(report["within_64mib_limit"])
            self.assertFalse(report["allow_flash"])

    def test_rejects_bad_page_size(self) -> None:
        with self.assertRaises(ValueError):
            ab.pack_bootimg_v0(
                make_fake_kernel_with_dtb(),
                make_fake_ramdisk(),
                0x80000000,
                4096,
                0x00008000,
                0x01000000,
                0x00000100,
                "console=tty0",
            )

    def test_rejects_overlong_cmdline(self) -> None:
        with self.assertRaises(ValueError):
            ab.pack_bootimg_v0(
                make_fake_kernel_with_dtb(),
                make_fake_ramdisk(),
                0x80000000,
                2048,
                0x00008000,
                0x01000000,
                0x00000100,
                "a" * 512,
            )

    def test_rejects_missing_fdt_magic(self) -> None:
        kernel_no_dtb = ab.GZIP_MAGIC + b"\x08\x00" + (b"\x00" * 128)
        img = ab.pack_bootimg_v0(
            kernel_no_dtb,
            make_fake_ramdisk(),
            0x80000000,
            2048,
            0x00008000,
            0x01000000,
            0x00000100,
            "console=tty0",
        )
        with tempfile.TemporaryDirectory() as tmp:
            p = pathlib.Path(tmp) / "no-dtb.img"
            p.write_bytes(img)
            with self.assertRaises(ValueError):
                ab.unpack_and_verify(p)

    def test_rejects_non_gzip_kernel(self) -> None:
        bad_kernel = b"MZ" + (b"\x00" * 64) + ab.FDT_MAGIC + (b"\x00" * 32)
        img = ab.pack_bootimg_v0(
            bad_kernel,
            make_fake_ramdisk(),
            0x80000000,
            2048,
            0x00008000,
            0x01000000,
            0x00000100,
            "console=tty0",
        )
        with tempfile.TemporaryDirectory() as tmp:
            p = pathlib.Path(tmp) / "bad-k.img"
            p.write_bytes(img)
            with self.assertRaises(ValueError):
                ab.unpack_and_verify(p)

    def test_rejects_bad_magic(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            p = pathlib.Path(tmp) / "bad-magic.img"
            p.write_bytes(b"NOTIMG!!" + (b"\x00" * 4096))
            with self.assertRaises(ValueError):
                ab.unpack_and_verify(p)

    def test_rejects_oversize_over_64mib(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            p = pathlib.Path(tmp) / "oversize.img"
            p.write_bytes(ab.BOOT_MAGIC + (b"\x00" * (ab.MAX_BOOT_IMAGE_BYTES + 1)))
            with self.assertRaises(ValueError):
                ab.unpack_and_verify(p)

    def test_rejects_truncated_payload(self) -> None:
        img = ab.pack_bootimg_v0(
            make_fake_kernel_with_dtb(),
            make_fake_ramdisk(),
            0x80000000,
            2048,
            0x00008000,
            0x01000000,
            0x00000100,
            "console=tty0",
        )
        with tempfile.TemporaryDirectory() as tmp:
            p = pathlib.Path(tmp) / "trunc-pad.img"
            p.write_bytes(img[:-100])
            with self.assertRaises(ValueError):
                ab.unpack_and_verify(p)
            p2 = pathlib.Path(tmp) / "trunc-page.img"
            p2.write_bytes(img[:-2048])
            with self.assertRaises(ValueError):
                ab.unpack_and_verify(p2)

    def test_rejects_nonzero_header_version(self) -> None:
        img = bytearray(
            ab.pack_bootimg_v0(
                make_fake_kernel_with_dtb(),
                make_fake_ramdisk(),
                0x80000000,
                2048,
                0x00008000,
                0x01000000,
                0x00000100,
                "console=tty0",
            )
        )
        # header_version sits at offset 8 + 8*4 = 40 (little-endian uint32)
        struct.pack_into("<I", img, 40, 1)
        with tempfile.TemporaryDirectory() as tmp:
            p = pathlib.Path(tmp) / "v1.img"
            p.write_bytes(bytes(img))
            with self.assertRaises(ValueError):
                ab.unpack_and_verify(p)


if __name__ == "__main__":
    unittest.main()
