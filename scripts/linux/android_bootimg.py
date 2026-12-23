#!/usr/bin/env python3
"""Stdlib-only Android boot.img v0 packer and independent unpack/verifier.

Implements strict Phase 12F/12H checks for Lenovo TB-X304L (MSM8917):
- header_version = 0 (legacy Android boot image header, magic b"ANDROID!")
- page_size = 2048
- safe conflict-free MSM8917 defaults aligned with lk2nd platform/msm8952/include/platform/iomap.h:
    base           = 0x80000000
    kernel_offset  = 0x00000000  (kernel_addr  = 0x80000000; 2 MiB aligned for text_offset=0)
    tags_offset    = 0x03400000  (tags_addr    = 0x83400000; lk2nd ABOOT_FORCE_TAGS_ADDR)
    ramdisk_offset = 0x03600000  (ramdisk_addr = 0x83600000; lk2nd ABOOT_FORCE_RAMDISK_ADDR)
    second_addr    = 0           (second_size  = 0, unused)
- hard max image size = 67,108,864 bytes (64 MiB verified Phase 10 boot partition)
- page-size alignment check on total boot image size
- independent gzip decompression & ARM64 Linux Image header parsing
  (magic b"ARM\\x64", text_offset, effective image_size, flags)
- ARM64 2 MiB alignment enforcement: (kernel_addr - text_offset) % 0x200000 == 0
- strict interval non-overlap verification across kernel, DTB/tags, ramdisk,
  worst-case 0x80080000 LK shift, and pinned MSM8917/TB-X304x reserved-memory map
"""

from __future__ import annotations

import argparse
import hashlib
import json
import pathlib
import struct
import sys
import zlib

BOOT_MAGIC = b"ANDROID!"
MAX_BOOT_IMAGE_BYTES = 67_108_864  # Exact Phase 10 partition-size:boot (0x4000000)
FDT_MAGIC = b"\xd0\x0d\xfe\xed"
GZIP_MAGIC = b"\x1f\x8b"
ARM64_IMAGE_MAGIC = b"ARM\x64"
ARM64_ALIGN_BYTES = 0x0020_0000  # 2 MiB per Linux Documentation/arch/arm64/booting.rst
DDR_BASE = 0x8000_0000
LK_SHIFTED_KERNEL64_ADDR = 0x8008_0000  # lk2nd ABOOT_FORCE_KERNEL64_ADDR on msm8952
MIN_DTB_WINDOW_BYTES = 0x0010_0000  # 1 MiB minimum safe DTB/tags window

# Verified from msm89x7-mainline/linux @ ff52314fba7f37c54a1d859572ead3784be6e241
# (arch/arm64/boot/dts/qcom/msm8917.dtsi and msm8917-lenovo-tbx304x.dts),
# msm8916-mainline/lk2nd @ de1b35f4bf19b2ea47339fa30e2fd54ca4d0cfca
# (target/msm8952/rules.mk MEMBASE/MEMSIZE), and live rooted TB-X304L Android DT
# (ramoops_region@0: 0x8ee00000+0x80000, splash_region@83000000: 0x90000000+0x1400000).
RESERVED_MEMORY_REGIONS: tuple[tuple[str, int, int], ...] = (
    ("qseecom_mem", 0x85B0_0000, 0x8630_0000),
    ("smem", 0x8630_0000, 0x8640_0000),
    ("reserved_86400000", 0x8640_0000, 0x8680_0000),
    ("subsystem_alloc_pool", 0x8680_0000, 0x8E80_0000),
    ("android_ramoops_region", 0x8EE0_0000, 0x8EE8_0000),
    ("lk2nd_mem", 0x8F60_0000, 0x8F90_0000),
    ("android_splash_region", 0x9000_0000, 0x9140_0000),
    ("framebuffer_mem", 0x9000_1000, 0x902E_E000),
    ("rmtfs", 0x9210_0000, 0x9228_0000),
)

DEFAULT_CMDLINE = (
    "console=ttyMSM1,115200n8 console=tty0 earlycon=msm_serial_dm,0x78b0000 "
    "loglevel=7 clk_ignore_unused pd_ignore_unused cyberdeck.diag_timeout=300"
)


def sha256_bytes(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def align_up(size: int, page_size: int) -> int:
    return ((size + page_size - 1) // page_size) * page_size


def intervals_overlap(a_start: int, a_end: int, b_start: int, b_end: int) -> bool:
    return max(a_start, b_start) < min(a_end, b_end)


def overlap_bytes(a_start: int, a_end: int, b_start: int, b_end: int) -> int:
    return max(0, min(a_end, b_end) - max(a_start, b_start))


def decompress_kernel_and_dtb(kernel_gz_dtb: bytes) -> tuple[bytes, bytes]:
    if not kernel_gz_dtb.startswith(GZIP_MAGIC):
        raise ValueError("Kernel payload does not start with gzip magic (1f 8b)")
    decomp = zlib.decompressobj(16 + zlib.MAX_WBITS)
    try:
        raw_image = decomp.decompress(kernel_gz_dtb)
        raw_image += decomp.flush()
    except zlib.error as exc:
        raise ValueError(f"Failed to decompress gzip kernel stream: {exc}") from exc
    if not decomp.eof:
        raise ValueError("Truncated gzip kernel stream (missing EOF trailer)")
    dtb_bytes = decomp.unused_data
    if not dtb_bytes.startswith(FDT_MAGIC):
        raise ValueError("Appended FDT magic (d0 0d fe ed) not found immediately after Image.gz stream")
    if len(dtb_bytes) < 40:
        raise ValueError(f"Appended DTB too small ({len(dtb_bytes)} bytes)")
    fdt_totalsize = struct.unpack_from(">I", dtb_bytes, 4)[0]
    if fdt_totalsize <= 0 or fdt_totalsize > len(dtb_bytes):
        raise ValueError(
            f"Appended DTB totalsize ({fdt_totalsize}) exceeds trailing bytes ({len(dtb_bytes)})"
        )
    return raw_image, dtb_bytes[:fdt_totalsize]


def parse_arm64_image_header(raw_image: bytes) -> dict:
    if len(raw_image) < 64:
        raise ValueError(f"Decompressed ARM64 Image too small for 64-byte header ({len(raw_image)} bytes)")
    magic = raw_image[56:60]
    if magic != ARM64_IMAGE_MAGIC:
        raise ValueError(f"Invalid ARM64 Image header magic at offset 56: {magic!r} (expected b'ARM\\x64')")
    code0, code1 = struct.unpack_from("<II", raw_image, 0)
    text_offset, image_size, flags = struct.unpack_from("<QQQ", raw_image, 8)
    raw_len = len(raw_image)
    if image_size == 0:
        effective_size = raw_len
    else:
        if image_size < raw_len:
            raise ValueError(
                f"ARM64 Image header image_size ({image_size}) is smaller than raw Image ({raw_len})"
            )
        effective_size = image_size
    return {
        "magic": "ARMd",
        "code0": hex(code0),
        "code1": hex(code1),
        "text_offset": text_offset,
        "text_offset_hex": hex(text_offset),
        "image_size_bytes": image_size,
        "raw_image_bytes": raw_len,
        "effective_image_size_bytes": effective_size,
        "flags": hex(flags),
        "big_endian": bool(flags & 0x1),
        "page_size_code": (flags >> 1) & 0x3,
        "phys_place_anywhere": bool((flags >> 3) & 0x1),
    }


def validate_memory_layout(
    *,
    kernel_addr: int,
    ramdisk_addr: int,
    tags_addr: int,
    compressed_kernel_size: int,
    effective_image_size: int,
    text_offset: int,
    ramdisk_size: int,
    dtb_size: int,
    ddr_base: int = DDR_BASE,
    check_lk_shift: bool = True,
) -> dict:
    errors: list[str] = []

    if kernel_addr < ddr_base:
        errors.append(f"kernel_addr {hex(kernel_addr)} is below DDR_BASE {hex(ddr_base)}")
    if tags_addr < ddr_base:
        errors.append(f"tags_addr {hex(tags_addr)} is below DDR_BASE {hex(ddr_base)}")
    if ramdisk_addr < ddr_base:
        errors.append(f"ramdisk_addr {hex(ramdisk_addr)} is below DDR_BASE {hex(ddr_base)}")

    if (kernel_addr - text_offset) % ARM64_ALIGN_BYTES != 0:
        errors.append(
            f"kernel_addr {hex(kernel_addr)} is misaligned for ARM64 text_offset={hex(text_offset)} "
            f"(kernel_addr - text_offset must be 2 MiB aligned)"
        )

    dtb_span = max(dtb_size, MIN_DTB_WINDOW_BYTES)
    kernel_end = kernel_addr + max(effective_image_size, compressed_kernel_size)
    tags_end = tags_addr + dtb_span
    ramdisk_end = ramdisk_addr + ramdisk_size

    regions: list[tuple[str, int, int]] = [
        ("kernel", kernel_addr, kernel_end),
        ("tags_dtb", tags_addr, tags_end),
        ("ramdisk", ramdisk_addr, ramdisk_end),
    ]
    if check_lk_shift and kernel_addr < LK_SHIFTED_KERNEL64_ADDR:
        shifted_end = LK_SHIFTED_KERNEL64_ADDR + max(effective_image_size, compressed_kernel_size)
        regions.append(("kernel_lk_shifted_0x80080000", LK_SHIFTED_KERNEL64_ADDR, shifted_end))
    else:
        shifted_end = None

    for i in range(len(regions)):
        name_a, a_s, a_e = regions[i]
        for j in range(i + 1, len(regions)):
            name_b, b_s, b_e = regions[j]
            if {name_a, name_b} == {"kernel", "kernel_lk_shifted_0x80080000"}:
                continue
            ov = overlap_bytes(a_s, a_e, b_s, b_e)
            if ov > 0:
                shortfall = ""
                if a_s < b_s < a_e:
                    shortfall = f" (shortfall past {name_b}_start: {a_e - b_s} bytes)"
                elif b_s < a_s < b_e:
                    shortfall = f" (shortfall past {name_a}_start: {b_e - a_s} bytes)"
                errors.append(
                    f"Memory overlap between {name_a} [{hex(a_s)}, {hex(a_e)}) "
                    f"and {name_b} [{hex(b_s)}, {hex(b_e)}): {ov} bytes{shortfall}"
                )

    for name_a, a_s, a_e in regions:
        for res_name, r_s, r_e in RESERVED_MEMORY_REGIONS:
            ov = overlap_bytes(a_s, a_e, r_s, r_e)
            if ov > 0:
                errors.append(
                    f"Reserved-memory conflict between {name_a} [{hex(a_s)}, {hex(a_e)}) "
                    f"and {res_name} [{hex(r_s)}, {hex(r_e)}): {ov} bytes"
                )

    if errors:
        raise ValueError("Boot image memory layout invalid: " + "; ".join(errors))

    return {
        "ddr_base": hex(ddr_base),
        "kernel_start": hex(kernel_addr),
        "kernel_end": hex(kernel_end),
        "kernel_lk_shifted_end": hex(shifted_end) if shifted_end is not None else None,
        "tags_start": hex(tags_addr),
        "tags_reserved_end": hex(tags_end),
        "dtb_size_bytes": dtb_size,
        "ramdisk_start": hex(ramdisk_addr),
        "ramdisk_end": hex(ramdisk_end),
        "headroom_kernel_to_tags_bytes": tags_addr - kernel_end if tags_addr >= kernel_end else None,
        "headroom_kernel_to_ramdisk_bytes": ramdisk_addr - kernel_end if ramdisk_addr >= kernel_end else None,
        "headroom_ramdisk_to_qseecom_bytes": RESERVED_MEMORY_REGIONS[0][1] - ramdisk_end,
        "arm64_2mib_aligned": True,
        "reserved_memory_conflicts": 0,
    }


def pack_bootimg_v0(
    kernel_bytes: bytes,
    ramdisk_bytes: bytes,
    base: int,
    page_size: int,
    kernel_offset: int,
    ramdisk_offset: int,
    tags_offset: int,
    cmdline: str,
    validate_layout: bool = False,
) -> bytes:
    if page_size != 2048:
        raise ValueError(f"Unsupported page_size={page_size}; TB-X304L requires 2048")
    cmdline_bytes = cmdline.encode("ascii")
    if len(cmdline_bytes) > 511:
        raise ValueError(f"cmdline too long ({len(cmdline_bytes)} > 511)")

    kernel_addr = base + kernel_offset
    ramdisk_addr = base + ramdisk_offset
    second_addr = 0  # second_size is always 0 (unused)
    tags_addr = base + tags_offset

    if validate_layout:
        raw_image, dtb_bytes = decompress_kernel_and_dtb(kernel_bytes)
        arm64_hdr = parse_arm64_image_header(raw_image)
        validate_memory_layout(
            kernel_addr=kernel_addr,
            ramdisk_addr=ramdisk_addr,
            tags_addr=tags_addr,
            compressed_kernel_size=len(kernel_bytes),
            effective_image_size=arm64_hdr["effective_image_size_bytes"],
            text_offset=arm64_hdr["text_offset"],
            ramdisk_size=len(ramdisk_bytes),
            dtb_size=len(dtb_bytes),
        )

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
    if not has_gzip_kernel:
        raise ValueError("Kernel payload does not start with gzip magic (1f 8b)")
    if not has_gzip_ramdisk:
        raise ValueError("Ramdisk payload does not start with gzip magic (1f 8b)")

    raw_image, dtb_bytes = decompress_kernel_and_dtb(kernel_bytes)
    arm64_header = parse_arm64_image_header(raw_image)
    fdt_offset = len(kernel_bytes) - len(dtb_bytes)

    memory_layout = validate_memory_layout(
        kernel_addr=kernel_addr,
        ramdisk_addr=ramdisk_addr,
        tags_addr=tags_addr,
        compressed_kernel_size=kernel_size,
        effective_image_size=arm64_header["effective_image_size_bytes"],
        text_offset=arm64_header["text_offset"],
        ramdisk_size=ramdisk_size,
        dtb_size=len(dtb_bytes),
    )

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
        "appended_dtb_size_bytes": len(dtb_bytes),
        "ramdisk_size_bytes": ramdisk_size,
        "ramdisk_sha256": sha256_bytes(ramdisk_bytes),
        "ramdisk_gzip_header": has_gzip_ramdisk,
        "arm64_header": arm64_header,
        "memory_layout": memory_layout,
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
    p_pack.add_argument("--kernel-offset", default="0x00000000")
    p_pack.add_argument("--ramdisk-offset", default="0x03600000")
    p_pack.add_argument("--tags-offset", default="0x03400000")
    p_pack.add_argument("--cmdline", default=DEFAULT_CMDLINE)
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
            validate_layout=True,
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
