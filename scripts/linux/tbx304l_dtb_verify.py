#!/usr/bin/env python3
"""Semantic binary FDT verifier for Phase 13C TB-X304L diagnostic DTB.

Reuses the pure-stdlib FDT v16/v17 parser from lk2nd_dtb_verify.py and enforces:
  1. Exact physical panel compatible: ["lenovo,tbx304x-nt35521s-boe"]
     (rejects the generic lk2nd placeholder "lenovo,tbx304x-panel").
  2. Exact ramoops reserved-memory node matching verified live Android TB-X304L
     parameters: base=0x8ee00000, size=0x80000, no-map, record=0x4000,
     console=0x40000, pmsg=0x20000, ftrace=0x10000, ecc=0, power-of-two,
     and sum <= 0x80000, with zero overlap against any sibling reserved-memory node.
  3. Verified Goodix GT9xx/GT911 touchscreen @ 0x5d (800x1280).
  4. Console UART blsp1_uart2 (serial@78b0000) enabled ("okay").
  5. PMI8950 WLED backlight enabled ("okay", "qcom,pmi8950-wled").
  6. Saves decompiled DTS report BEFORE strict assertions (when --dts-out / dtc enabled).
"""

from __future__ import annotations

import argparse
import hashlib
import json
import pathlib
import struct
import subprocess
import sys
from typing import Any

SCRIPT_DIR = pathlib.Path(__file__).resolve().parent
if str(SCRIPT_DIR) not in sys.path:
    sys.path.insert(0, str(SCRIPT_DIR))

import lk2nd_dtb_verify as fdt  # noqa: E402

EXPECTED_PANEL_COMPAT = ["lenovo,tbx304x-nt35521s-boe"]
FORBIDDEN_PANEL_COMPAT = "lenovo,tbx304x-panel"

EXPECTED_RAMOOPS_BASE = 0x8EE0_0000
EXPECTED_RAMOOPS_SIZE = 0x0008_0000
EXPECTED_RAMOOPS_RECORD = 0x0000_4000
EXPECTED_RAMOOPS_CONSOLE = 0x0004_0000
EXPECTED_RAMOOPS_PMSG = 0x0002_0000
EXPECTED_RAMOOPS_FTRACE = 0x0001_0000
EXPECTED_RAMOOPS_ECC = 0

EXPECTED_TOUCH_COMPAT = ["goodix,gt911"]
EXPECTED_TOUCH_X = 800
EXPECTED_TOUCH_Y = 1280


def _is_power_of_two(n: int) -> bool:
    return n > 0 and (n & (n - 1)) == 0


def _decode_u64_pair_reg(raw: bytes) -> tuple[int, int]:
    """Decode <#address-cells=2, #size-cells=2> reg property into (base, size)."""
    if len(raw) != 16:
        raise ValueError(f"Expected 16-byte reg property (2+2 cells), got {len(raw)} bytes")
    addr_hi, addr_lo, size_hi, size_lo = struct.unpack(">4I", raw)
    return ((addr_hi << 32) | addr_lo), ((size_hi << 32) | size_lo)


def verify_tbx304l_dtb_nodes(nodes: dict[str, dict[str, bytes]]) -> dict[str, Any]:
    root = nodes.get("/")
    if root is None:
        raise ValueError("DTB missing root node '/'")

    model = fdt.decode_string_list(root["model"])[0] if "model" in root else None
    msm_ids = fdt.decode_u32_list(root["qcom,msm-id"]) if "qcom,msm-id" in root else []
    brd_ids = fdt.decode_u32_list(root["qcom,board-id"]) if "qcom,board-id" in root else []
    if not fdt.has_id_pair(msm_ids, 303, 0):
        raise ValueError(f"qcom,msm-id {msm_ids!r} missing (303, 0)")
    if not fdt.has_id_pair(brd_ids, 0x1000B, 0):
        raise ValueError(f"qcom,board-id {brd_ids!r} missing (0x1000b, 0)")

    # 1. Exact panel node check (reject lk2nd placeholder!)
    panel_hits: list[tuple[str, list[str]]] = []
    for path, props in sorted(nodes.items()):
        if path.endswith("/panel@0") and "compatible" in props:
            panel_hits.append((path, fdt.decode_string_list(props["compatible"])))
    if len(panel_hits) != 1:
        raise ValueError(f"Expected exactly 1 panel@0 node, found {panel_hits!r}")
    panel_path, panel_compat = panel_hits[0]
    if FORBIDDEN_PANEL_COMPAT in panel_compat:
        raise ValueError(
            f"Panel node {panel_path} still uses generic lk2nd placeholder {FORBIDDEN_PANEL_COMPAT!r}: "
            f"{panel_compat!r}"
        )
    if panel_compat != EXPECTED_PANEL_COMPAT:
        raise ValueError(
            f"Panel node {panel_path} compatible mismatch: got {panel_compat!r}, "
            f"expected {EXPECTED_PANEL_COMPAT!r}"
        )

    # 2. ramoops reserved-memory verification & sibling non-overlap check
    ramoops_path = "/reserved-memory/ramoops@8ee00000"
    if ramoops_path not in nodes:
        raise ValueError(f"Missing required node {ramoops_path}")
    rm = nodes[ramoops_path]
    rm_compat = fdt.decode_string_list(rm.get("compatible", b""))
    if rm_compat != ["ramoops"]:
        raise ValueError(f"{ramoops_path} compatible mismatch: got {rm_compat!r}, expected ['ramoops']")
    if "no-map" not in rm:
        raise ValueError(f"{ramoops_path} missing required 'no-map' property")
    rm_base, rm_size = _decode_u64_pair_reg(rm.get("reg", b""))
    if rm_base != EXPECTED_RAMOOPS_BASE or rm_size != EXPECTED_RAMOOPS_SIZE:
        raise ValueError(
            f"{ramoops_path} reg mismatch: got ({hex(rm_base)}, {hex(rm_size)}), "
            f"expected ({hex(EXPECTED_RAMOOPS_BASE)}, {hex(EXPECTED_RAMOOPS_SIZE)})"
        )
    rec = fdt.decode_u32_list(rm.get("record-size", b""))
    con = fdt.decode_u32_list(rm.get("console-size", b""))
    pmsg = fdt.decode_u32_list(rm.get("pmsg-size", b""))
    ft = fdt.decode_u32_list(rm.get("ftrace-size", b""))
    ecc = fdt.decode_u32_list(rm.get("ecc-size", b""))
    expected_sizes = {
        "record-size": (rec, EXPECTED_RAMOOPS_RECORD),
        "console-size": (con, EXPECTED_RAMOOPS_CONSOLE),
        "pmsg-size": (pmsg, EXPECTED_RAMOOPS_PMSG),
        "ftrace-size": (ft, EXPECTED_RAMOOPS_FTRACE),
    }
    buf_sum = 0
    for key, (got, exp) in expected_sizes.items():
        if got != [exp]:
            raise ValueError(f"{ramoops_path} {key} mismatch: got {got!r}, expected [{hex(exp)}]")
        if not _is_power_of_two(got[0]):
            raise ValueError(f"{ramoops_path} {key}={hex(got[0])} is not a power of two")
        buf_sum += got[0]
    if ecc != [EXPECTED_RAMOOPS_ECC]:
        raise ValueError(f"{ramoops_path} ecc-size mismatch: got {ecc!r}, expected [{EXPECTED_RAMOOPS_ECC}]")
    if buf_sum > rm_size:
        raise ValueError(f"{ramoops_path} buffer sum {hex(buf_sum)} exceeds region size {hex(rm_size)}")

    # Verify zero overlap against every other /reserved-memory child with a static reg
    rm_end = rm_base + rm_size
    reserved_checked: list[dict[str, str]] = []
    for path, props in sorted(nodes.items()):
        if not path.startswith("/reserved-memory/"):
            continue
        rel = path[len("/reserved-memory/"):]
        if "/" in rel or path == ramoops_path:
            continue
        if "reg" not in props or len(props["reg"]) != 16:
            continue
        s_base, s_size = _decode_u64_pair_reg(props["reg"])
        if s_size == 0:
            continue
        s_end = s_base + s_size
        if max(rm_base, s_base) < min(rm_end, s_end):
            raise ValueError(
                f"ramoops [{hex(rm_base)}, {hex(rm_end)}) overlaps {path} [{hex(s_base)}, {hex(s_end)})"
            )
        reserved_checked.append({"path": path, "start": hex(s_base), "end": hex(s_end)})

    # 3. Goodix GT911/GT9xx touchscreen @ 0x5d
    touch_hits = [p for p, pr in sorted(nodes.items()) if p.endswith("/touchscreen@5d") and "compatible" in pr]
    if len(touch_hits) != 1:
        raise ValueError(f"Expected 1 touchscreen@5d node, found {touch_hits!r}")
    tp = nodes[touch_hits[0]]
    t_compat = fdt.decode_string_list(tp["compatible"])
    t_reg = fdt.decode_u32_list(tp.get("reg", b""))
    t_x = fdt.decode_u32_list(tp.get("touchscreen-size-x", b""))
    t_y = fdt.decode_u32_list(tp.get("touchscreen-size-y", b""))
    if t_compat != EXPECTED_TOUCH_COMPAT:
        raise ValueError(f"{touch_hits[0]} compatible mismatch: {t_compat!r}")
    if t_reg != [0x5D]:
        raise ValueError(f"{touch_hits[0]} reg mismatch: {t_reg!r}")
    if t_x != [EXPECTED_TOUCH_X] or t_y != [EXPECTED_TOUCH_Y]:
        raise ValueError(f"{touch_hits[0]} dimensions mismatch: x={t_x!r} y={t_y!r}")

    # 4. Console UART serial@78b0000 (blsp1_uart2) enabled
    uart_hits = [p for p in sorted(nodes) if p.endswith("/serial@78b0000")]
    if len(uart_hits) != 1:
        raise ValueError(f"Expected 1 serial@78b0000 node, found {uart_hits!r}")
    u_status = fdt.decode_string_list(nodes[uart_hits[0]].get("status", b""))
    if u_status != ["okay"]:
        raise ValueError(f"{uart_hits[0]} status is {u_status!r}, expected ['okay']")

    # 5. PMI8950 WLED backlight enabled
    wled_hits = [
        p
        for p, pr in sorted(nodes.items())
        if "compatible" in pr and "qcom,pmi8950-wled" in fdt.decode_string_list(pr["compatible"])
    ]
    if len(wled_hits) != 1:
        raise ValueError(f"Expected 1 qcom,pmi8950-wled node, found {wled_hits!r}")
    w_status = fdt.decode_string_list(nodes[wled_hits[0]].get("status", b""))
    if w_status != ["okay"]:
        raise ValueError(f"{wled_hits[0]} status is {w_status!r}, expected ['okay']")

    # 6. Inspect simple-framebuffer node (do NOT assume SimpleDRM is active if status == "disabled")
    simplefb_hits = [
        p
        for p, pr in sorted(nodes.items())
        if "compatible" in pr and "simple-framebuffer" in fdt.decode_string_list(pr["compatible"])
    ]
    if simplefb_hits:
        sf_path = simplefb_hits[0]
        sf_props = nodes[sf_path]
        sf_status = fdt.decode_string_list(sf_props["status"])[0] if "status" in sf_props else "okay"
        sf_width = fdt.decode_u32_list(sf_props["width"])[0] if "width" in sf_props else None
        sf_height = fdt.decode_u32_list(sf_props["height"])[0] if "height" in sf_props else None
        sf_stride = fdt.decode_u32_list(sf_props["stride"])[0] if "stride" in sf_props else None
        sf_format = fdt.decode_string_list(sf_props["format"])[0] if "format" in sf_props else None
        simplefb_info: dict[str, Any] = {
            "present": True,
            "path": sf_path,
            "status": sf_status,
            "active_at_boot": sf_status == "okay",
            "width": sf_width,
            "height": sf_height,
            "stride": sf_stride,
            "format": sf_format,
            "note": (
                "SimpleDRM will bind only if bootloader (e.g. lk2nd) enables this node; "
                "primary display path is msm_drm + lenovo,tbx304x-nt35521s-boe + qcom,pmi8950-wled."
                if sf_status != "okay"
                else "SimpleDRM framebuffer node is enabled."
            ),
        }
    else:
        simplefb_info = {
            "present": False,
            "path": None,
            "status": "absent",
            "active_at_boot": False,
            "note": "No simple-framebuffer node in DTB; rely solely on msm_drm + panel + WLED.",
        }

    return {
        "model": model,
        "qcom_msm_id": 303,
        "qcom_board_id": "0x1000b",
        "panel_path": panel_path,
        "panel_compatible": panel_compat,
        "ramoops": {
            "path": ramoops_path,
            "base": hex(rm_base),
            "size": hex(rm_size),
            "no_map": True,
            "record_size": hex(EXPECTED_RAMOOPS_RECORD),
            "console_size": hex(EXPECTED_RAMOOPS_CONSOLE),
            "pmsg_size": hex(EXPECTED_RAMOOPS_PMSG),
            "ftrace_size": hex(EXPECTED_RAMOOPS_FTRACE),
            "ecc_size": EXPECTED_RAMOOPS_ECC,
            "buffer_sum": hex(buf_sum),
            "siblings_checked_non_overlapping": reserved_checked,
        },
        "touchscreen": {
            "path": touch_hits[0],
            "compatible": t_compat,
            "i2c_addr": "0x5d",
            "size_x": EXPECTED_TOUCH_X,
            "size_y": EXPECTED_TOUCH_Y,
        },
        "uart2_console": {
            "path": uart_hits[0],
            "status": "okay",
            "earlycon": "earlycon=msm_serial_dm,0x78b0000",
        },
        "backlight_wled": {
            "path": wled_hits[0],
            "compatible": "qcom,pmi8950-wled",
            "status": "okay",
        },
        "simple_framebuffer": simplefb_info,
    }


def main() -> int:
    parser = argparse.ArgumentParser(description="Verify Phase 13C TB-X304L binary DTB")
    parser.add_argument("--dtb", required=True, type=pathlib.Path)
    parser.add_argument("--dts-out", type=pathlib.Path, default=None)
    parser.add_argument("--json-out", type=pathlib.Path, default=None)
    parser.add_argument("--no-dtc", action="store_true")
    args = parser.parse_args()

    blob = args.dtb.read_bytes()
    if args.dts_out and not args.no_dtc:
        args.dts_out.parent.mkdir(parents=True, exist_ok=True)
        proc = subprocess.run(["dtc", "-I", "dtb", "-O", "dts", str(args.dtb)], capture_output=True, check=False)
        if proc.returncode == 0 and proc.stdout:
            args.dts_out.write_bytes(proc.stdout)
        else:
            args.dts_out.with_suffix(".dts.err").write_bytes(proc.stderr)

    nodes = fdt.parse_fdt(blob)
    result = verify_tbx304l_dtb_nodes(nodes)
    result["dtb_file"] = args.dtb.name
    result["dtb_bytes"] = len(blob)
    result["dtb_sha256"] = hashlib.sha256(blob).hexdigest()

    if args.json_out:
        args.json_out.parent.mkdir(parents=True, exist_ok=True)
        args.json_out.write_text(json.dumps(result, indent=2) + "\n", encoding="utf-8")

    print(json.dumps(result, indent=2))
    print("TBX304L_PHASE13C_DTB_VERIFIED_OK")
    return 0


if __name__ == "__main__":
    sys.exit(main())
