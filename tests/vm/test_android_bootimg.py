#!/usr/bin/env python3
"""Unit tests for scripts/linux/android_bootimg.py (Android boot.img v0 packer/verifier)."""

from __future__ import annotations

import gzip
import pathlib
import struct
import sys
import tempfile
import unittest

REPO_ROOT = pathlib.Path(__file__).resolve().parents[2]
sys.path.insert(0, str(REPO_ROOT / "scripts" / "linux"))

import android_bootimg as ab  # noqa: E402


def make_fake_arm64_image(
    *,
    raw_size: int = 4096,
    text_offset: int = 0,
    image_size: int = 20_643_840,
    magic: bytes = ab.ARM64_IMAGE_MAGIC,
    flags: int = 0,
) -> bytes:
    buf = bytearray(max(raw_size, 64))
    struct.pack_into("<II", buf, 0, 0x14000000, 0)
    struct.pack_into("<QQQ", buf, 8, text_offset, image_size, flags)
    buf[56:60] = magic
    return bytes(buf)


def make_fake_dtb(size: int = 128) -> bytes:
    assert size >= 40
    dtb = bytearray(size)
    dtb[0:4] = ab.FDT_MAGIC
    struct.pack_into(">I", dtb, 4, size)
    return bytes(dtb)


def make_fake_kernel_with_dtb(
    *,
    raw_size: int = 4096,
    text_offset: int = 0,
    image_size: int = 20_643_840,
    magic: bytes = ab.ARM64_IMAGE_MAGIC,
    dtb_size: int = 128,
) -> bytes:
    raw = make_fake_arm64_image(
        raw_size=raw_size,
        text_offset=text_offset,
        image_size=image_size,
        magic=magic,
    )
    return gzip.compress(raw) + make_fake_dtb(dtb_size)


def make_fake_ramdisk(payload_size: int = 256) -> bytes:
    return gzip.compress(b"\xaa" * payload_size)


class TestAndroidBootImg(unittest.TestCase):
    def test_pack_and_verify_roundtrip_safe_msm8917_layout(self) -> None:
        kernel = make_fake_kernel_with_dtb(raw_size=8192, text_offset=0, image_size=20_643_840)
        ramdisk = make_fake_ramdisk()
        img = ab.pack_bootimg_v0(
            kernel_bytes=kernel,
            ramdisk_bytes=ramdisk,
            base=0x80000000,
            page_size=2048,
            kernel_offset=0x00000000,
            ramdisk_offset=0x03600000,
            tags_offset=0x03400000,
            cmdline=ab.DEFAULT_CMDLINE,
            validate_layout=True,
        )
        self.assertEqual(len(img) % 2048, 0)
        self.assertLessEqual(len(img), ab.MAX_BOOT_IMAGE_BYTES)

        with tempfile.TemporaryDirectory() as tmp:
            p = pathlib.Path(tmp) / "boot.img"
            p.write_bytes(img)
            report = ab.unpack_and_verify(p)
            self.assertEqual(report["header_version"], 0)
            self.assertEqual(report["page_size"], 2048)
            self.assertEqual(report["kernel_addr"], "0x80000000")
            self.assertEqual(report["tags_addr"], "0x83400000")
            self.assertEqual(report["ramdisk_addr"], "0x83600000")
            self.assertEqual(report["kernel_sha256"], ab.sha256_bytes(kernel))
            self.assertEqual(report["ramdisk_sha256"], ab.sha256_bytes(ramdisk))
            self.assertTrue(report["kernel_gzip_header"])
            self.assertTrue(report["ramdisk_gzip_header"])
            self.assertTrue(report["within_64mib_limit"])
            self.assertFalse(report["allow_flash"])
            self.assertEqual(report["arm64_header"]["text_offset"], 0)
            self.assertEqual(report["arm64_header"]["effective_image_size_bytes"], 20_643_840)
            self.assertTrue(report["memory_layout"]["arm64_2mib_aligned"])
            self.assertEqual(report["memory_layout"]["reserved_memory_conflicts"], 0)
            self.assertGreater(report["memory_layout"]["headroom_kernel_to_tags_bytes"], 0)
            self.assertGreater(report["memory_layout"]["headroom_kernel_to_ramdisk_bytes"], 0)
            self.assertGreater(report["memory_layout"]["headroom_ramdisk_to_qseecom_bytes"], 0)

    def test_rejects_b02_conflict_reproduction(self) -> None:
        # Exact b02 parameters: kernel_addr=0x80008000, ramdisk_addr=0x81000000,
        # tags_addr=0x80000100, text_offset=0, image_size=20643840 -> kernel_end=0x813B8000
        # shortfall = 3,899,392 bytes + ARM64 2 MiB misalignment + tags overlap.
        kernel = make_fake_kernel_with_dtb(raw_size=4096, text_offset=0, image_size=20_643_840)
        ramdisk = make_fake_ramdisk()
        img = ab.pack_bootimg_v0(
            kernel_bytes=kernel,
            ramdisk_bytes=ramdisk,
            base=0x80000000,
            page_size=2048,
            kernel_offset=0x00008000,
            ramdisk_offset=0x01000000,
            tags_offset=0x00000100,
            cmdline="console=tty0",
        )
        with tempfile.TemporaryDirectory() as tmp:
            p = pathlib.Path(tmp) / "b02-conflict.img"
            p.write_bytes(img)
            with self.assertRaises(ValueError) as ctx:
                ab.unpack_and_verify(p)
            msg = str(ctx.exception)
            self.assertIn("misaligned", msg)
            self.assertIn("3899392 bytes", msg)
            self.assertIn("tags_dtb", msg)

    def test_rejects_arm64_2mib_misalignment(self) -> None:
        with self.assertRaises(ValueError) as ctx:
            ab.validate_memory_layout(
                kernel_addr=0x80008000,
                ramdisk_addr=0x83600000,
                tags_addr=0x83400000,
                compressed_kernel_size=10_000_000,
                effective_image_size=20_643_840,
                text_offset=0,
                ramdisk_size=1_000_000,
                dtb_size=100_000,
            )
        self.assertIn("misaligned", str(ctx.exception))

    def test_rejects_kernel_ramdisk_overlap(self) -> None:
        with self.assertRaises(ValueError) as ctx:
            ab.validate_memory_layout(
                kernel_addr=0x80000000,
                ramdisk_addr=0x81000000,
                tags_addr=0x83400000,
                compressed_kernel_size=10_000_000,
                effective_image_size=20_643_840,
                text_offset=0,
                ramdisk_size=1_000_000,
                dtb_size=100_000,
            )
        self.assertIn("kernel", str(ctx.exception))
        self.assertIn("ramdisk", str(ctx.exception))

    def test_rejects_kernel_tags_overlap(self) -> None:
        with self.assertRaises(ValueError) as ctx:
            ab.validate_memory_layout(
                kernel_addr=0x80000000,
                ramdisk_addr=0x83600000,
                tags_addr=0x81000000,
                compressed_kernel_size=10_000_000,
                effective_image_size=20_643_840,
                text_offset=0,
                ramdisk_size=1_000_000,
                dtb_size=100_000,
            )
        self.assertIn("tags_dtb", str(ctx.exception))

    def test_rejects_tags_ramdisk_overlap(self) -> None:
        with self.assertRaises(ValueError) as ctx:
            ab.validate_memory_layout(
                kernel_addr=0x80000000,
                ramdisk_addr=0x83480000,
                tags_addr=0x83400000,
                compressed_kernel_size=10_000_000,
                effective_image_size=20_643_840,
                text_offset=0,
                ramdisk_size=1_000_000,
                dtb_size=100_000,
            )
        self.assertIn("tags_dtb", str(ctx.exception))
        self.assertIn("ramdisk", str(ctx.exception))

    def test_rejects_reserved_memory_conflict_qseecom(self) -> None:
        with self.assertRaises(ValueError) as ctx:
            ab.validate_memory_layout(
                kernel_addr=0x80000000,
                ramdisk_addr=0x83600000,
                tags_addr=0x83400000,
                compressed_kernel_size=10_000_000,
                effective_image_size=20_643_840,
                text_offset=0,
                ramdisk_size=40_000_000,  # exceeds 37 MiB window before 0x85B00000
                dtb_size=100_000,
            )
        self.assertIn("qseecom_mem", str(ctx.exception))

    def test_rejects_bad_arm64_image_magic(self) -> None:
        kernel = make_fake_kernel_with_dtb(magic=b"BAD!")
        img = ab.pack_bootimg_v0(
            kernel,
            make_fake_ramdisk(),
            0x80000000,
            2048,
            0x00000000,
            0x03600000,
            0x03400000,
            "console=tty0",
        )
        with tempfile.TemporaryDirectory() as tmp:
            p = pathlib.Path(tmp) / "bad-arm64.img"
            p.write_bytes(img)
            with self.assertRaises(ValueError) as ctx:
                ab.unpack_and_verify(p)
            self.assertIn("ARM64 Image header magic", str(ctx.exception))

    def test_rejects_effective_size_smaller_than_raw(self) -> None:
        raw = make_fake_arm64_image(raw_size=4096, image_size=2048)
        with self.assertRaises(ValueError):
            ab.parse_arm64_image_header(raw)

    def test_rejects_bad_page_size(self) -> None:
        with self.assertRaises(ValueError):
            ab.pack_bootimg_v0(
                make_fake_kernel_with_dtb(),
                make_fake_ramdisk(),
                0x80000000,
                4096,
                0x00000000,
                0x03600000,
                0x03400000,
                "console=tty0",
            )

    def test_rejects_overlong_cmdline(self) -> None:
        with self.assertRaises(ValueError):
            ab.pack_bootimg_v0(
                make_fake_kernel_with_dtb(),
                make_fake_ramdisk(),
                0x80000000,
                2048,
                0x00000000,
                0x03600000,
                0x03400000,
                "a" * 512,
            )

    def test_rejects_missing_fdt_magic(self) -> None:
        kernel_no_dtb = gzip.compress(make_fake_arm64_image())
        img = ab.pack_bootimg_v0(
            kernel_no_dtb,
            make_fake_ramdisk(),
            0x80000000,
            2048,
            0x00000000,
            0x03600000,
            0x03400000,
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
            0x00000000,
            0x03600000,
            0x03400000,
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
            0x00000000,
            0x03600000,
            0x03400000,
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
                0x00000000,
                0x03600000,
                0x03400000,
                "console=tty0",
            )
        )
        struct.pack_into("<I", img, 40, 1)
        with tempfile.TemporaryDirectory() as tmp:
            p = pathlib.Path(tmp) / "v1.img"
            p.write_bytes(bytes(img))
            with self.assertRaises(ValueError):
                ab.unpack_and_verify(p)


if __name__ == "__main__":
    unittest.main()
