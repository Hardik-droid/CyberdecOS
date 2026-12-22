#!/usr/bin/env python3
"""Stdlib-only Android boot.img v0 packer and independent unpack/verifier.

Implements strict Phase 12F checks for Lenovo TB-X304L (MSM8917):
- header_version = 0 (legacy Android boot image header, magic b"ANDROID!")
- page_size = 2048
- base = 0x80000000, kernel_offset = 0x00008000, ramdisk_offset = 0x01000000,
  tags_offset = 0x00000100
- hard max image size = 67,108,864 bytes (64 MiB verified Phase 10 boot partition)
- independent unpack verifying exact SHA-256 round-trip, gzip headers, and
  appended FDT magic (0xd00dfeed)
"""

from __future__ import annotations

import argparse
import hashlib
import json
import pathlib
import struct
import sys

BOOT_MAGIC = b"ANDROID!"
MAX_BOOT_IMAGE_BYTES = 67_108_864  # Exact Phase 10 partition-size:boot (0x4000000)
FDT_MAGIC = b"\xd0\x0d\xfe\xed"
GZIP_MAGIC = b"\x1f\x8b"


def sha256_bytes(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def align_up(size: int, page_size: int) -> int:
    return ((size + page_size - 1) // page_size) * page_size


def pack_bootimg_v0(
    kernel_bytes: bytes,
    ramdisk_bytes: bytes,
    base: int,
    page_size: int,
    kernel_offset: int,
    ramdisk_offset: int,
    tags_offset: int,
    cmdline: str,
) -> bytes:
    if page_size != 2048:
        raise ValueError(f"Unsupported page_size={page_size}; TB-X304L requires 2048")
    cmdline_bytes = cmdline.encode("ascii")
    if len(cmdline_bytes) > 511:
        raise ValueError(f"cmdline too long ({len(cmdline_bytes)} > 511)")

    kernel_addr = base + kernel_offset
    ramdisk_addr = base + ramdisk_offset
    second_addr = base + 0x00F00000
    tags_addr = base + tags_offset

    # Legacy Android boot header v0 (1632 bytes padded to page_size=2048)
    id_digest = hashlib.sha1()
    id_digest.update(kernel_bytes)
    id_digest.update(struct.pack("<I", len(kernel_bytes)))
    id_digest.update(ramdisk_bytes)
    id_digest.update(struct.pack("<I", len(ramdisk_bytes)))
    id_digest.update(b"\x00" * 4)  # second_size = 0
    boot_id = id_digest.digest() + b"\x00" * 12  # 32 bytes

    hdr = struct.pack(
        "<8s10I16s512s32s1024s",
        BOOT_MAGIC,
        len(kernel_bytes),
        kernel_addr,
        len(ramdisk_bytes),
        ramdisk_addr,
        0,  # second_size
        second_addr,
        tags_addr,
        page_size,
        0,  # header_version = 0
        0,  # os_version = 0
        b"",  # name (16 B)
        cmdline_bytes,  # cmdline (512 B)
        boot_id,  # id (32 B)
        b"",  # extra_cmdline (1024 B)
    )
    assert len(hdr) == 1632, f"Unexpected header length {len(hdr)}"

    out = bytearray()
    out.extend(hdr)
    out.extend(b"\x00" * (page_size - len(hdr)))

    out.extend(kernel_bytes)
    out.extend(b"\x00" * (align_up(len(kernel_bytes), page_size) - len(kernel_bytes)))

    out.extend(ramdisk_bytes)
    out.extend(b"\x00" * (align_up(len(ramdisk_bytes), page_size) - len(ramdisk_bytes)))

    if len(out) > MAX_BOOT_IMAGE_BYTES:
        raise ValueError(
            f"Boot image size {len(out)} exceeds 64 MiB boot partition ({MAX_BOOT_IMAGE_BYTES})"
        )
    return bytes(out)


def unpack_and_verify(image_path: pathlib.Path) -> dict:
    raw = image_path.read_bytes()
    total_size = len(raw)
    if total_size < 2048:
        raise ValueError(f"Boot image too small: {total_size}")
    if total_size > MAX_BOOT_IMAGE_BYTES:
        raise ValueError(f"Boot image exceeds 64 MiB limit: {total_size}")

    fields = struct.unpack("<8s10I16s512s32s1024s", raw[:1632])
    magic = fields[0]
    if magic != BOOT_MAGIC:
        raise ValueError(f"Invalid boot magic: {magic!r}")

    kernel_size, kernel_addr = fields[1], fields[2]
    ramdisk_size, ramdisk_addr = fields[3], fields[4]
    second_size = fields[5]
    tags_addr, page_size, header_version = fields[7], fields[8], fields[9]
    cmdline = fields[12].split(b"\x00", 1)[0].decode("ascii", errors="strict")

    if header_version != 0:
        raise ValueError(f"Expected header_version=0, got {header_version}")
    if page_size != 2048:
        raise ValueError(f"Expected page_size=2048, got {page_size}")
    if second_size != 0:
        raise ValueError(f"Unexpected second_size={second_size}")
    if total_size % page_size != 0:
        raise ValueError(f"Boot image size {total_size} is not aligned to page_size={page_size}")

    k_off = page_size
    k_end = k_off + kernel_size
    r_off = k_off + align_up(kernel_size, page_size)
    r_end = r_off + ramdisk_size
    if r_end > total_size:
        raise ValueError("Truncated boot image payload")

    kernel_bytes = raw[k_off:k_end]
    ramdisk_bytes = raw[r_off:r_end]

    has_gzip_kernel = kernel_bytes.startswith(GZIP_MAGIC)
    has_gzip_ramdisk = ramdisk_bytes.startswith(GZIP_MAGIC)
    fdt_offset = kernel_bytes.rfind(FDT_MAGIC)

    if not has_gzip_kernel:
        raise ValueError("Kernel payload does not start with gzip magic (1f 8b)")
    if not has_gzip_ramdisk:
        raise ValueError("Ramdisk payload does not start with gzip magic (1f 8b)")
    if fdt_offset < 0:
        raise ValueError("Appended FDT magic (d0 0d fe ed) not found in Image.gz-dtb")

    return {
        "image_path": str(image_path),
        "total_size_bytes": total_size,
        "partition_limit_bytes": MAX_BOOT_IMAGE_BYTES,
        "within_64mib_limit": total_size <= MAX_BOOT_IMAGE_BYTES,
        "image_sha256": sha256_bytes(raw),
        "header_version": header_version,
        "page_size": page_size,
        "kernel_addr": hex(kernel_addr),
        "ramdisk_addr": hex(ramdisk_addr),
        "tags_addr": hex(tags_addr),
        "cmdline": cmdline,
        "kernel_size_bytes": kernel_size,
        "kernel_sha256": sha256_bytes(kernel_bytes),
        "kernel_gzip_header": has_gzip_kernel,
        "appended_dtb_offset": fdt_offset,
        "appended_dtb_size_bytes": kernel_size - fdt_offset,
        "ramdisk_size_bytes": ramdisk_size,
        "ramdisk_sha256": sha256_bytes(ramdisk_bytes),
        "ramdisk_gzip_header": has_gzip_ramdisk,
        "allow_flash": False,
        "hardware_boot": "NOT_STARTED",
    }


def main() -> int:
    parser = argparse.ArgumentParser(description="Android boot.img v0 packer/verifier for TB-X304L")
    sub = parser.add_subparsers(dest="cmd", required=True)

    p_pack = sub.add_parser("pack")
    p_pack.add_argument("--kernel", required=True, type=pathlib.Path)
    p_pack.add_argument("--ramdisk", required=True, type=pathlib.Path)
    p_pack.add_argument("--out", required=True, type=pathlib.Path)
    p_pack.add_argument("--base", default="0x80000000")
    p_pack.add_argument("--pagesize", type=int, default=2048)
    p_pack.add_argument("--kernel-offset", default="0x00008000")
    p_pack.add_argument("--ramdisk-offset", default="0x01000000")
    p_pack.add_argument("--tags-offset", default="0x00000100")
    p_pack.add_argument(
        "--cmdline",
        default="console=tty0 earlycon=msm_hsl_uart,0x78B0000 clk_ignore_unused pd_ignore_unused",
    )
    p_pack.add_argument("--verify-json", type=pathlib.Path, default=None)

    p_ver = sub.add_parser("verify")
    p_ver.add_argument("--image", required=True, type=pathlib.Path)
    p_ver.add_argument("--json-out", type=pathlib.Path, default=None)

    args = parser.parse_args()
    if args.cmd == "pack":
        k_bytes = args.kernel.read_bytes()
        r_bytes = args.ramdisk.read_bytes()
        img = pack_bootimg_v0(
            kernel_bytes=k_bytes,
            ramdisk_bytes=r_bytes,
            base=int(args.base, 0),
            page_size=args.pagesize,
            kernel_offset=int(args.kernel_offset, 0),
            ramdisk_offset=int(args.ramdisk_offset, 0),
            tags_offset=int(args.tags_offset, 0),
            cmdline=args.cmdline,
        )
        args.out.parent.mkdir(parents=True, exist_ok=True)
        args.out.write_bytes(img)
        report = unpack_and_verify(args.out)
        if report["kernel_sha256"] != sha256_bytes(k_bytes):
            raise ValueError("Round-trip kernel SHA-256 mismatch")
        if report["ramdisk_sha256"] != sha256_bytes(r_bytes):
            raise ValueError("Round-trip ramdisk SHA-256 mismatch")
        if args.verify_json:
            args.verify_json.write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")
        print(json.dumps(report, indent=2))
        return 0

    report = unpack_and_verify(args.image)
    if args.json_out:
        args.json_out.write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")
    print(json.dumps(report, indent=2))
    return 0


if __name__ == "__main__":
    sys.exit(main())
