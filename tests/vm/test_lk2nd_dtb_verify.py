#!/usr/bin/env python3
"""Positive and negative regression tests for scripts/linux/lk2nd_dtb_verify.py."""

from __future__ import annotations

import pathlib
import struct
import sys
import tempfile
import unittest

REPO_ROOT = pathlib.Path(__file__).resolve().parents[2]
sys.path.insert(0, str(REPO_ROOT / "scripts" / "linux"))

import lk2nd_dtb_verify as lv  # noqa: E402


def _pad4(data: bytes) -> bytes:
    rem = len(data) % 4
    return data if rem == 0 else data + (b"\x00" * (4 - rem))


class FdtBuilder:
    """Minimal pure-stdlib binary FDT v17 builder for unit tests."""

    def __init__(self) -> None:
        self._strings = bytearray()
        self._str_offsets: dict[str, int] = {}
        self._struct = bytearray()

    def _str_off(self, name: str) -> int:
        if name not in self._str_offsets:
            self._str_offsets[name] = len(self._strings)
            self._strings.extend(name.encode("ascii") + b"\x00")
        return self._str_offsets[name]

    def begin_node(self, name: str) -> None:
        self._struct.extend(struct.pack(">I", lv.FDT_BEGIN_NODE))
        self._struct.extend(_pad4(name.encode("ascii") + b"\x00"))

    def end_node(self) -> None:
        self._struct.extend(struct.pack(">I", lv.FDT_END_NODE))

    def prop(self, name: str, raw: bytes) -> None:
        self._struct.extend(struct.pack(">III", lv.FDT_PROP, len(raw), self._str_off(name)))
        self._struct.extend(_pad4(raw))

    def prop_strs(self, name: str, values: list[str]) -> None:
        self.prop(name, b"".join(v.encode("ascii") + b"\x00" for v in values))

    def prop_u32s(self, name: str, values: list[int]) -> None:
        self.prop(name, struct.pack(f">{len(values)}I", *values))

    def build(self) -> bytes:
        self._struct.extend(struct.pack(">I", lv.FDT_END))
        off_rsvmap = 40
        rsvmap = b"\x00" * 16
        off_struct = off_rsvmap + len(rsvmap)
        off_strings = off_struct + len(self._struct)
        totalsize = off_strings + len(self._strings)
        hdr = struct.pack(
            ">10I",
            0xD00DFEED,
            totalsize,
            off_struct,
            off_strings,
            off_rsvmap,
            17,
            16,
            0,
            len(self._strings),
            len(self._struct),
        )
        return hdr + rsvmap + bytes(self._struct) + bytes(self._strings)


def build_qrd_sku5_dtb(
    *,
    msm_id: int = 303,
    board_id: int = 0x1000B,
    panel_compat: list[str] | None = None,
    include_jd9364: bool = True,
    match_panel: bool = True,
) -> bytes:
    if panel_compat is None:
        panel_compat = ["lenovo,tbx304x-panel", "lk2nd,panel"]
    fb = FdtBuilder()
    fb.begin_node("")
    fb.prop_strs("model", ["msm8917-qrd-sku5"])
    fb.prop_u32s("qcom,msm-id", [msm_id, 0])
    fb.prop_u32s("qcom,board-id", [board_id, 0])
    fb.begin_node("lk2nd")
    fb.begin_node("lenovo-tbx304x")
    fb.prop_strs("model", ["Lenovo Tab 4 10 (TB-X304X)"])
    fb.prop_strs("compatible", ["lenovo,tbx304x"])
    fb.prop_strs("lk2nd,dtb-files", ["msm8917-lenovo-tbx304x"])
    if match_panel:
        fb.prop("lk2nd,match-panel", b"")
    fb.begin_node("panel")
    fb.prop_strs("compatible", panel_compat)
    fb.begin_node("qcom,mdss_dsi_nt35521s_wxga_video")
    fb.prop_strs("compatible", ["lenovo,tbx304x-nt35521s"])
    fb.end_node()
    fb.begin_node("qcom,mdss_dsi_nt35521s_boe_wxga_video")
    fb.prop_strs("compatible", ["lenovo,tbx304x-nt35521s-boe"])
    fb.end_node()
    if include_jd9364:
        fb.begin_node("qcom,mdss_dsi_jd9364_boe_video")
        fb.prop_strs("compatible", ["lenovo,tbx304x-jd9364-boe"])
        fb.end_node()
    fb.end_node()  # panel
    fb.begin_node("sdcard-regulator")
    fb.prop_strs("compatible", ["regulator-ldo"])
    fb.prop_u32s("id", [1 << 11])
    fb.end_node()
    fb.end_node()  # lenovo-tbx304x
    fb.end_node()  # lk2nd
    fb.end_node()  # /
    return fb.build()


def build_fake_lk2nd_img(dtb_blobs: list[bytes], *, with_trailer: bool = True, extra_unaligned: int = 0) -> bytes:
    page_size = 2048
    kernel_payload = (b"\x00" * 512) + b"".join(dtb_blobs)
    ramdisk = b"\x00"
    hdr = struct.pack(
        "<8s10I16s512s32s1024s",
        b"ANDROID!",
        len(kernel_payload),
        0x80008000,
        len(ramdisk),
        0x81000000,
        0,
        0,
        0x80000100,
        page_size,
        0,
        0,
        b"",
        b"lk2nd",
        b"\x00" * 32,
        b"",
    )
    def pad_page(b: bytes) -> bytes:
        rem = len(b) % page_size
        return b if rem == 0 else b + (b"\x00" * (page_size - rem))

    img = pad_page(hdr) + pad_page(kernel_payload) + pad_page(ramdisk)
    if extra_unaligned:
        img += b"\xaa" * extra_unaligned
    if with_trailer:
        img += lv.SEANDROID_TRAILER
    return img


class TestLk2ndDtbVerify(unittest.TestCase):
    def test_decode_nul_separated_string_list(self) -> None:
        raw = b"lenovo,tbx304x-panel\x00lk2nd,panel\x00"
        self.assertEqual(lv.decode_string_list(raw), ["lenovo,tbx304x-panel", "lk2nd,panel"])

    def test_decode_string_list_rejects_missing_nul(self) -> None:
        with self.assertRaises(ValueError):
            lv.decode_string_list(b"lenovo,tbx304x-panel")

    def test_decode_string_list_rejects_empty_element(self) -> None:
        with self.assertRaises(ValueError):
            lv.decode_string_list(b"lenovo,tbx304x-panel\x00\x00lk2nd,panel\x00")

    def test_valid_qrd_sku5_image_with_seandroid_trailer(self) -> None:
        other = FdtBuilder()
        other.begin_node("")
        other.prop_strs("model", ["msm8917-mtp"])
        other.prop_u32s("qcom,msm-id", [303, 0])
        other.prop_u32s("qcom,board-id", [8, 0, 8, 1])
        other.end_node()
        img = build_fake_lk2nd_img([other.build(), build_qrd_sku5_dtb()], with_trailer=True)
        with tempfile.TemporaryDirectory() as td:
            img_p = pathlib.Path(td) / "lk2nd-msm8952.img"
            out_d = pathlib.Path(td) / "out"
            img_p.write_bytes(img)
            rep = lv.verify_lk2nd_image(img_p, out_d, run_dtc=False)
            self.assertEqual(rep["embedded_dtb_count"], 2)
            self.assertEqual(rep["seandroid_trailer_bytes"], 16)
            self.assertEqual(rep["core_aligned_bytes"] % 2048, 0)
            m = rep["matched_qrd_sku5_dtb"]
            self.assertEqual(m["model"], "msm8917-qrd-sku5")
            self.assertEqual(m["qcom_msm_id"], 303)
            self.assertEqual(m["qcom_board_id"], "0x1000b")
            self.assertEqual(m["panel_node_path"], "/lk2nd/lenovo-tbx304x/panel")
            self.assertEqual(m["panel_compatible"], ["lenovo,tbx304x-panel", "lk2nd,panel"])
            self.assertEqual(len(m["panel_children"]), 3)
            self.assertTrue((out_d / "msm8917-qrd-sku5.dtb").is_file())
            self.assertTrue((out_d / "reports" / "lk2nd-embedded-dtbs.txt").is_file())

    def test_rejects_wrong_panel_compatible_order(self) -> None:
        dtb = build_qrd_sku5_dtb(panel_compat=["lk2nd,panel", "lenovo,tbx304x-panel"])
        with tempfile.TemporaryDirectory() as td:
            img_p = pathlib.Path(td) / "wrong-order.img"
            out_d = pathlib.Path(td) / "out"
            img_p.write_bytes(build_fake_lk2nd_img([dtb]))
            with self.assertRaises(ValueError) as ctx:
                lv.verify_lk2nd_image(img_p, out_d, run_dtc=False)
            self.assertIn("ordered list", str(ctx.exception))
            # Reports & extracted DTB MUST be saved before assertion fails!
            self.assertTrue((out_d / "msm8917-qrd-sku5.dtb").is_file())
            self.assertTrue((out_d / "reports" / "lk2nd-embedded-dtbs.txt").is_file())

    def test_rejects_missing_lk2nd_panel_compatible(self) -> None:
        dtb = build_qrd_sku5_dtb(panel_compat=["lenovo,tbx304x-panel"])
        with self.assertRaises(ValueError):
            lv.verify_qrd_sku5_tbx304x_dtb(lv.parse_fdt(dtb))

    def test_rejects_missing_third_panel_child(self) -> None:
        dtb = build_qrd_sku5_dtb(include_jd9364=False)
        with self.assertRaises(ValueError) as ctx:
            lv.verify_qrd_sku5_tbx304x_dtb(lv.parse_fdt(dtb))
        self.assertIn("jd9364", str(ctx.exception))

    def test_rejects_wrong_msm_or_board_id(self) -> None:
        with self.assertRaises(ValueError):
            lv.verify_qrd_sku5_tbx304x_dtb(lv.parse_fdt(build_qrd_sku5_dtb(msm_id=294)))
        with self.assertRaises(ValueError):
            lv.verify_qrd_sku5_tbx304x_dtb(lv.parse_fdt(build_qrd_sku5_dtb(board_id=0x1000C)))

    def test_rejects_unaligned_core_image(self) -> None:
        img = build_fake_lk2nd_img([build_qrd_sku5_dtb()], with_trailer=True, extra_unaligned=7)
        with tempfile.TemporaryDirectory() as td:
            img_p = pathlib.Path(td) / "unaligned.img"
            out_d = pathlib.Path(td) / "out"
            img_p.write_bytes(img)
            with self.assertRaises(ValueError) as ctx:
                lv.verify_lk2nd_image(img_p, out_d, run_dtc=False)
            self.assertIn("not aligned", str(ctx.exception))


if __name__ == "__main__":
    unittest.main()
