#!/usr/bin/env python3
"""Stdlib-only binary Android boot.img + FDT semantic verifier for lk2nd-msm8952 (TB-X304L).

Inspects raw binary Flattened Device Tree (FDT v16/v17) structure and strings blocks
directly — NEVER relies on decompiled DTS text formatting for multi-string properties.
Also saves extracted DTB and decompiled DTS reports BEFORE running semantic assertions
so any failure remains fully inspectable.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import pathlib
import re
import struct
import subprocess
import sys
from typing import Any

BOOT_MAGIC = b"ANDROID!"
SEANDROID_TRAILER = b"SEANDROIDENFORCE"
MAX_BOOT_IMAGE_BYTES = 67_108_864
FDT_MAGIC = b"\xd0\x0d\xfe\xed"

FDT_BEGIN_NODE = 0x00000001
FDT_END_NODE = 0x00000002
FDT_PROP = 0x00000003
FDT_NOP = 0x00000004
FDT_END = 0x00000009

EXPECTED_MSM_ID = 303  # QCOM_ID_MSM8917 (0x12f)
EXPECTED_BOARD_ID = 0x1000B  # QCOM_BOARD_ID(QRD, 1, 0)
EXPECTED_PANEL_COMPAT = ["lenovo,tbx304x-panel", "lk2nd,panel"]
EXPECTED_PANEL_CHILDREN: dict[str, list[str]] = {
    "qcom,mdss_dsi_nt35521s_wxga_video": ["lenovo,tbx304x-nt35521s"],
    "qcom,mdss_dsi_nt35521s_boe_wxga_video": ["lenovo,tbx304x-nt35521s-boe"],
    "qcom,mdss_dsi_jd9364_boe_video": ["lenovo,tbx304x-jd9364-boe"],
}
EXPECTED_SDCARD_REG_LDO12 = 1 << 11  # REG_LDO12 = BIT(11) = 0x800


def align4(offset: int) -> int:
    return (offset + 3) & ~3


def sha256_bytes(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def decode_string_list(raw_prop: bytes) -> list[str]:
    """Decode a NUL-separated FDT stringlist property preserving exact order."""
    if not raw_prop:
        return []
    if not raw_prop.endswith(b"\x00"):
        raise ValueError(f"FDT stringlist property missing trailing NUL byte: {raw_prop!r}")
    parts = raw_prop[:-1].split(b"\x00")
    out: list[str] = []
    for part in parts:
        if part == b"":
            raise ValueError(f"FDT stringlist contains empty element: {raw_prop!r}")
        out.append(part.decode("ascii", errors="strict"))
    return out


def decode_u32_list(raw_prop: bytes) -> list[int]:
    if len(raw_prop) % 4 != 0:
        raise ValueError(f"FDT u32-array length {len(raw_prop)} is not a multiple of 4")
    if not raw_prop:
        return []
    return list(struct.unpack(f">{len(raw_prop) // 4}I", raw_prop))


def parse_fdt(blob: bytes) -> dict[str, dict[str, bytes]]:
    """Parse a binary FDT blob into {node_path: {prop_name: raw_bytes}}."""
    if len(blob) < 40:
        raise ValueError(f"FDT blob too small ({len(blob)} bytes)")
    (
        magic,
        totalsize,
        off_struct,
        off_strings,
        _off_rsvmap,
        version,
        last_comp_version,
        _boot_cpuid,
        size_strings,
        size_struct,
    ) = struct.unpack_from(">10I", blob, 0)
    if struct.pack(">I", magic) != FDT_MAGIC:
        raise ValueError(f"Invalid FDT magic: 0x{magic:08x}")
    if totalsize > len(blob) or totalsize < 40:
        raise ValueError(f"Invalid FDT totalsize={totalsize} for blob len={len(blob)}")
    if not (16 <= version <= 17) or last_comp_version > version:
        raise ValueError(f"Unsupported FDT version={version} last_comp={last_comp_version}")
    if off_struct + size_struct > totalsize or off_strings + size_strings > totalsize:
        raise ValueError("FDT struct/strings block out of bounds")

    strings_end = off_strings + size_strings if size_strings > 0 else totalsize
    pos = off_struct
    end = off_struct + size_struct if size_struct > 0 else totalsize
    stack: list[str] = []
    nodes: dict[str, dict[str, bytes]] = {}
    saw_end = False

    while pos + 4 <= end:
        token = struct.unpack_from(">I", blob, pos)[0]
        pos += 4
        if token == FDT_BEGIN_NODE:
            nul = blob.find(b"\x00", pos, end)
            if nul < 0:
                raise ValueError("Unterminated FDT_BEGIN_NODE name")
            name = blob[pos:nul].decode("ascii", errors="strict")
            pos = align4(nul + 1)
            stack.append(name)
            path = "/" if len(stack) == 1 else "/" + "/".join(p for p in stack[1:])
            nodes.setdefault(path, {})
        elif token == FDT_END_NODE:
            if not stack:
                raise ValueError("Unmatched FDT_END_NODE")
            stack.pop()
        elif token == FDT_PROP:
            if pos + 8 > end:
                raise ValueError("Truncated FDT_PROP header")
            prop_len, nameoff = struct.unpack_from(">II", blob, pos)
            pos += 8
            if pos + prop_len > end:
                raise ValueError("Truncated FDT_PROP value")
            prop_val = blob[pos : pos + prop_len]
            pos = align4(pos + prop_len)
            str_pos = off_strings + nameoff
            str_nul = blob.find(b"\x00", str_pos, strings_end)
            if str_pos >= strings_end or str_nul < 0:
                raise ValueError(f"FDT_PROP nameoff {nameoff} out of strings block bounds")
            prop_name = blob[str_pos:str_nul].decode("ascii", errors="strict")
            if not stack:
                raise ValueError("FDT_PROP outside node")
            cur_path = "/" if len(stack) == 1 else "/" + "/".join(p for p in stack[1:])
            nodes[cur_path][prop_name] = prop_val
        elif token == FDT_NOP:
            continue
        elif token == FDT_END:
            saw_end = True
            break
        else:
            raise ValueError(f"Unknown FDT token 0x{token:08x} at offset {pos - 4}")

    if not saw_end:
        raise ValueError("Missing FDT_END token")
    if stack:
        raise ValueError(f"Unclosed FDT nodes at EOF: {stack}")
    return nodes


def has_id_pair(cells: list[int], target_id: int, target_rev: int) -> bool:
    if any(cells[i] == target_id and cells[i + 1] == target_rev for i in range(0, len(cells) - 1, 2)):
        return True
    if len(cells) >= 3 and len(cells) % 3 == 0:
        return any(cells[i] == target_id and cells[i + 1] == target_rev for i in range(0, len(cells) - 2, 3))
    return False


def verify_panel_compatible_list(nodes: dict[str, dict[str, bytes]], device_path: str) -> tuple[str, list[str], dict[str, list[str]]]:
    """Semantically discover panel node under device_path and verify ordered compatibles."""
    panel_prefix = device_path.rstrip("/") + "/"
    panel_candidates: list[tuple[str, list[str]]] = []
    for path, props in sorted(nodes.items()):
        if not path.startswith(panel_prefix):
            continue
        rel = path[len(panel_prefix):]
        if "/" in rel:
            continue
        if rel == "panel" and "compatible" in props:
            compat_list = decode_string_list(props["compatible"])
            panel_candidates.append((path, compat_list))

    if len(panel_candidates) != 1:
        raise ValueError(
            f"Expected exactly 1 panel node under {device_path}, found {len(panel_candidates)}: "
            f"{[p for p, _ in panel_candidates]}"
        )

    panel_path, panel_compat = panel_candidates[0]
    if panel_compat != EXPECTED_PANEL_COMPAT:
        raise ValueError(
            f"Panel node {panel_path} compatible mismatch: got {panel_compat!r}, "
            f"expected ordered list {EXPECTED_PANEL_COMPAT!r}"
        )

    found_panels: dict[str, list[str]] = {}
    child_prefix = panel_path.rstrip("/") + "/"
    for child_name, expected_compat in EXPECTED_PANEL_CHILDREN.items():
        child_path = child_prefix + child_name
        if child_path not in nodes:
            raise ValueError(f"Missing expected panel child node: {child_path}")
        raw_compat = nodes[child_path].get("compatible")
        if raw_compat is None:
            raise ValueError(f"Panel child node {child_path} missing 'compatible' property")
        actual_compat = decode_string_list(raw_compat)
        if actual_compat != expected_compat:
            raise ValueError(
                f"Panel child node {child_path} compatible mismatch: "
                f"got {actual_compat!r}, expected {expected_compat!r}"
            )
        found_panels[child_path] = actual_compat

    return panel_path, panel_compat, found_panels


def verify_qrd_sku5_tbx304x_dtb(nodes: dict[str, dict[str, bytes]]) -> dict[str, Any]:
    """Validate all required TB-X304L QRD SKU5 properties from parsed binary FDT nodes."""
    root = nodes.get("/")
    if root is None:
        raise ValueError("DTB missing root node '/'")

    model = decode_string_list(root["model"])[0] if "model" in root else None
    msm_ids = decode_u32_list(root["qcom,msm-id"]) if "qcom,msm-id" in root else []
    brd_ids = decode_u32_list(root["qcom,board-id"]) if "qcom,board-id" in root else []

    if not has_id_pair(msm_ids, EXPECTED_MSM_ID, 0):
        raise ValueError(f"DTB qcom,msm-id {msm_ids!r} missing ({EXPECTED_MSM_ID}, 0)")
    if not has_id_pair(brd_ids, EXPECTED_BOARD_ID, 0):
        raise ValueError(f"DTB qcom,board-id {brd_ids!r} missing (0x{EXPECTED_BOARD_ID:x}, 0)")

    # Locate the lenovo,tbx304x device node semantically (e.g., /lk2nd/lenovo-tbx304x)
    dev_matches: list[str] = []
    for path, props in sorted(nodes.items()):
        if "compatible" not in props:
            continue
        compat = decode_string_list(props["compatible"])
        if "lenovo,tbx304x" in compat:
            dev_matches.append(path)
    if len(dev_matches) != 1:
        raise ValueError(f"Expected exactly 1 'lenovo,tbx304x' node, found {dev_matches!r}")

    dev_path = dev_matches[0]
    dev_props = nodes[dev_path]
    dev_compat = decode_string_list(dev_props["compatible"])
    if dev_compat != ["lenovo,tbx304x"]:
        raise ValueError(f"Unexpected compatible on {dev_path}: {dev_compat!r}")

    dtb_files = decode_string_list(dev_props["lk2nd,dtb-files"]) if "lk2nd,dtb-files" in dev_props else []
    if dtb_files != ["msm8917-lenovo-tbx304x"]:
        raise ValueError(f"Unexpected lk2nd,dtb-files on {dev_path}: {dtb_files!r}")

    if "lk2nd,match-panel" not in dev_props:
        raise ValueError(f"Missing required boolean property 'lk2nd,match-panel' on {dev_path}")

    panel_path, panel_compat, found_panels = verify_panel_compatible_list(nodes, dev_path)

    sd_path = dev_path.rstrip("/") + "/sdcard-regulator"
    if sd_path not in nodes:
        raise ValueError(f"Missing expected node: {sd_path}")
    sd_compat = decode_string_list(nodes[sd_path].get("compatible", b""))
    sd_ids = decode_u32_list(nodes[sd_path].get("id", b""))
    if sd_compat != ["regulator-ldo"]:
        raise ValueError(f"Unexpected compatible on {sd_path}: {sd_compat!r}")
    if sd_ids != [EXPECTED_SDCARD_REG_LDO12]:
        raise ValueError(f"Unexpected regulator id on {sd_path}: {sd_ids!r} (expected [{EXPECTED_SDCARD_REG_LDO12}])")

    return {
        "model": model,
        "qcom_msm_id": EXPECTED_MSM_ID,
        "qcom_board_id": hex(EXPECTED_BOARD_ID),
        "device_node_path": dev_path,
        "compatible": dev_compat,
        "dtb_files": dtb_files,
        "match_panel": True,
        "panel_node_path": panel_path,
        "panel_compatible": panel_compat,
        "panel_children": found_panels,
        "sdcard_regulator_path": sd_path,
        "sdcard_regulator_id": hex(EXPECTED_SDCARD_REG_LDO12),
        "sdcard_regulator_verified": True,
    }


def extract_embedded_dtbs(raw: bytes, start_offset: int) -> list[dict[str, Any]]:
    """Scan boot image payload for valid, binary-parseable FDT blobs."""
    total_size = len(raw)
    extracted: list[dict[str, Any]] = []
    seen_hashes: set[str] = set()
    pos = start_offset
    while True:
        idx = raw.find(FDT_MAGIC, pos)
        if idx < 0:
            break
        if idx + 40 <= total_size:
            totalsize = struct.unpack_from(">I", raw, idx + 4)[0]
            if 40 <= totalsize <= (total_size - idx) and totalsize <= 524_288:
                blob = raw[idx : idx + totalsize]
                try:
                    nodes = parse_fdt(blob)
                except ValueError:
                    nodes = None
                if nodes is not None and "/" in nodes:
                    sha = sha256_bytes(blob)
                    if sha not in seen_hashes:
                        seen_hashes.add(sha)
                        root = nodes["/"]
                        try:
                            model = decode_string_list(root["model"])[0] if "model" in root else "<no-model>"
                        except ValueError:
                            model = "<invalid-model>"
                        try:
                            msm_ids = decode_u32_list(root["qcom,msm-id"]) if "qcom,msm-id" in root else []
                        except ValueError:
                            msm_ids = []
                        try:
                            brd_ids = decode_u32_list(root["qcom,board-id"]) if "qcom,board-id" in root else []
                        except ValueError:
                            brd_ids = []
                        has_tbx304x = False
                        for props in nodes.values():
                            if "compatible" in props:
                                try:
                                    if "lenovo,tbx304x" in decode_string_list(props["compatible"]):
                                        has_tbx304x = True
                                        break
                                except ValueError:
                                    continue
                        extracted.append(
                            {
                                "index": len(extracted),
                                "offset": idx,
                                "offset_hex": hex(idx),
                                "size_bytes": totalsize,
                                "sha256": sha,
                                "model": model,
                                "msm_ids": msm_ids,
                                "brd_ids": brd_ids,
                                "has_tbx304x": has_tbx304x,
                                "blob": blob,
                                "nodes": nodes,
                            }
                        )
                    pos = idx + totalsize
                    continue
        pos = idx + 4
    return extracted


def verify_lk2nd_image(
    image_path: pathlib.Path,
    out_dir: pathlib.Path,
    *,
    lk2nd_commit: str = "de1b35f4bf19b2ea47339fa30e2fd54ca4d0cfca",
    run_dtc: bool = True,
) -> dict[str, Any]:
    reports_dir = out_dir / "reports"
    dtbs_dir = out_dir / "extracted-dtbs"
    reports_dir.mkdir(parents=True, exist_ok=True)
    dtbs_dir.mkdir(parents=True, exist_ok=True)

    raw = image_path.read_bytes()
    total_size = len(raw)
    if total_size < 2048:
        raise ValueError(f"lk2nd.img too small: {total_size}")
    if total_size > MAX_BOOT_IMAGE_BYTES:
        raise ValueError(f"lk2nd.img exceeds 64 MiB boot partition: {total_size}")

    fields = struct.unpack("<8s10I16s512s32s1024s", raw[:1632])
    magic = fields[0]
    if magic != BOOT_MAGIC:
        raise ValueError(f"Invalid Android boot magic: {magic!r}")

    kernel_size, kernel_addr = fields[1], fields[2]
    ramdisk_size, ramdisk_addr = fields[3], fields[4]
    second_size, second_addr = fields[5], fields[6]
    tags_addr, page_size, word9 = fields[7], fields[8], fields[9]
    cmdline = fields[12].split(b"\x00", 1)[0].decode("ascii", errors="replace")

    if page_size == 0 or (page_size & (page_size - 1)) != 0:
        raise ValueError(f"Invalid page_size: {page_size}")

    has_seandroid_trailer = raw.endswith(SEANDROID_TRAILER)
    core_size = total_size - (len(SEANDROID_TRAILER) if has_seandroid_trailer else 0)

    # Save header debug BEFORE running extraction/assertions.
    debug_lines = [
        f"total_size={total_size}",
        f"page_size={page_size}",
        f"core_size={core_size}",
        f"seandroid_trailer={has_seandroid_trailer}",
        f"core_page_aligned={core_size % page_size == 0}",
        f"kernel_size={kernel_size}",
        f"kernel_addr={hex(kernel_addr)}",
        f"ramdisk_size={ramdisk_size}",
        f"ramdisk_addr={hex(ramdisk_addr)}",
        f"second_size={second_size}",
        f"second_addr={hex(second_addr)}",
        f"tags_addr={hex(tags_addr)}",
        f"word9={word9}",
        f"cmdline={cmdline!r}",
    ]
    (reports_dir / "lk2nd-verify-debug.txt").write_text("\n".join(debug_lines) + "\n", encoding="utf-8")

    extracted = extract_embedded_dtbs(raw, page_size)
    inv_lines = [
        f"# Embedded DTBs extracted from {image_path.name} (commit {lk2nd_commit})",
        f"# Total valid DTBs found: {len(extracted)}",
        "",
    ]
    for e in extracted:
        safe_name = re.sub(r"[^A-Za-z0-9._-]+", "_", e["model"])[:48]
        dtb_file = dtbs_dir / f"{e['index']:02d}-{safe_name}.dtb"
        dtb_file.write_bytes(e["blob"])
        msm_s = " ".join(hex(x) for x in e["msm_ids"]) if e["msm_ids"] else "none"
        brd_s = " ".join(hex(x) for x in e["brd_ids"]) if e["brd_ids"] else "none"
        inv_lines.append(
            f"[{e['index']:02d}] offset={e['offset_hex']} size={e['size_bytes']} B "
            f"model={e['model']!r} msm-id=<{msm_s}> board-id=<{brd_s}> "
            f"tbx304x={e['has_tbx304x']} sha256={e['sha256']}"
        )
    (reports_dir / "lk2nd-embedded-dtbs.txt").write_text("\n".join(inv_lines) + "\n", encoding="utf-8")

    if not extracted:
        raise ValueError("Zero valid embedded DTBs extracted from lk2nd.img!")

    matched = [
        e
        for e in extracted
        if has_id_pair(e["msm_ids"], EXPECTED_MSM_ID, 0)
        and has_id_pair(e["brd_ids"], EXPECTED_BOARD_ID, 0)
        and e["has_tbx304x"]
    ]

    # Save candidate QRD SKU5 DTB and decompiled DTS BEFORE semantic assertions!
    if len(matched) == 1:
        qrd = matched[0]
        qrd_dtb_path = out_dir / "msm8917-qrd-sku5.dtb"
        qrd_dtb_path.write_bytes(qrd["blob"])
        if run_dtc:
            proc = subprocess.run(
                ["dtc", "-I", "dtb", "-O", "dts", str(qrd_dtb_path)],
                capture_output=True,
                check=False,
            )
            if proc.returncode == 0 and proc.stdout:
                (reports_dir / "msm8917-qrd-sku5.dts").write_bytes(proc.stdout)
            else:
                (reports_dir / "msm8917-qrd-sku5.dts.err").write_bytes(proc.stderr)

    # Strict assertions (fail closed — never bypass!)
    if core_size % page_size != 0:
        raise ValueError(
            f"lk2nd.img core image ({core_size} B, seandroid_trailer={has_seandroid_trailer}) "
            f"is not aligned to page_size ({page_size})"
        )
    if len(matched) != 1:
        raise ValueError(
            f"Expected exactly 1 embedded msm8917-qrd-sku5 / lenovo,tbx304x DTB, found {len(matched)}"
        )

    qrd = matched[0]
    semantic = verify_qrd_sku5_tbx304x_dtb(qrd["nodes"])

    # Independent libfdt / fdtget cross-check when available on Linux CI
    fdtget_compat: list[str] | None = None
    if run_dtc:
        fg = subprocess.run(
            ["fdtget", "-t", "s", str(out_dir / "msm8917-qrd-sku5.dtb"), semantic["panel_node_path"], "compatible"],
            capture_output=True,
            text=True,
            check=False,
        )
        if fg.returncode != 0:
            raise ValueError(f"fdtget failed on {semantic['panel_node_path']} compatible: {fg.stderr.strip()}")
        fdtget_compat = fg.stdout.strip().split()
        if fdtget_compat != EXPECTED_PANEL_COMPAT:
            raise ValueError(
                f"fdtget panel compatible mismatch: got {fdtget_compat!r}, expected {EXPECTED_PANEL_COMPAT!r}"
            )

    report = {
        "schema_version": 1,
        "target": "tablet-tbx304l-lk2nd",
        "lk2nd_repo": "https://github.com/msm8916-mainline/lk2nd",
        "lk2nd_commit": lk2nd_commit,
        "make_target": "lk2nd-msm8952",
        "image_file": image_path.name,
        "image_sha256": sha256_bytes(raw),
        "image_bytes": total_size,
        "core_aligned_bytes": core_size,
        "seandroid_trailer_bytes": len(SEANDROID_TRAILER) if has_seandroid_trailer else 0,
        "within_512kib_partition_slot": total_size <= 524_288,
        "within_64mib_boot_partition": total_size <= MAX_BOOT_IMAGE_BYTES,
        "android_boot_header": {
            "magic": "ANDROID!",
            "page_size": page_size,
            "kernel_size": kernel_size,
            "kernel_addr": hex(kernel_addr),
            "ramdisk_size": ramdisk_size,
            "ramdisk_addr": hex(ramdisk_addr),
            "second_size": second_size,
            "second_addr": hex(second_addr),
            "tags_addr": hex(tags_addr),
            "word9_header_version_or_dt_size": word9,
            "cmdline": cmdline,
        },
        "embedded_dtb_count": len(extracted),
        "matched_qrd_sku5_dtb": {
            "index": qrd["index"],
            "offset": qrd["offset_hex"],
            "size_bytes": qrd["size_bytes"],
            "sha256": qrd["sha256"],
            "fdtget_panel_compatible": fdtget_compat,
            **semantic,
        },
        "allow_flash": False,
        "hardware_boot": "NOT_STARTED",
        "ram_only_temporary_boot_only": True,
    }
    (reports_dir / "lk2nd-verify.json").write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")
    (out_dir / "manifest.json").write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")
    return report


def main() -> int:
    parser = argparse.ArgumentParser(description="Binary FDT verifier for lk2nd-msm8952.img")
    parser.add_argument("--image", required=True, type=pathlib.Path)
    parser.add_argument("--out-dir", required=True, type=pathlib.Path)
    parser.add_argument("--commit", default="de1b35f4bf19b2ea47339fa30e2fd54ca4d0cfca")
    parser.add_argument("--no-dtc", action="store_true")
    args = parser.parse_args()

    report = verify_lk2nd_image(
        args.image,
        args.out_dir,
        lk2nd_commit=args.commit,
        run_dtc=not args.no_dtc,
    )
    print(json.dumps(report, indent=2))
    print("LK2ND_QRD_SKU5_AND_3_PANELS_VERIFIED_OK")
    return 0


if __name__ == "__main__":
    sys.exit(main())
