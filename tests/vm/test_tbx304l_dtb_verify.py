#!/usr/bin/env python3
"""Positive and negative regression tests for scripts/linux/tbx304l_dtb_verify.py."""

from __future__ import annotations

import pathlib
import sys
import unittest

REPO_ROOT = pathlib.Path(__file__).resolve().parents[2]
sys.path.insert(0, str(REPO_ROOT / "scripts" / "linux"))
sys.path.insert(0, str(REPO_ROOT / "tests" / "vm"))

import lk2nd_dtb_verify as lv  # noqa: E402
import tbx304l_dtb_verify as tv  # noqa: E402
from test_lk2nd_dtb_verify import FdtBuilder  # noqa: E402


def build_p13c_dtb(
    *,
    panel_compat: str = "lenovo,tbx304x-nt35521s-boe",
    ramoops_base: int = 0x8EE0_0000,
    ramoops_size: int = 0x0008_0000,
    record_size: int = 0x4000,
    console_size: int = 0x40000,
    pmsg_size: int = 0x20000,
    ftrace_size: int = 0x10000,
    ecc_size: int = 0,
    include_no_map: bool = True,
    sibling_overlap: bool = False,
    uart2_status: str = "okay",
    wled_status: str = "okay",
) -> bytes:
    fb = FdtBuilder()
    fb.begin_node("")
    fb.prop_strs("model", ["Lenovo Tab 4 10 LTE (TB-X304L, CyberDeck Phase 13C)"])
    fb.prop_u32s("qcom,msm-id", [303, 0])
    fb.prop_u32s("qcom,board-id", [0x1000B, 0])

    fb.begin_node("chosen")
    fb.begin_node("framebuffer@90001000")
    fb.prop_strs("compatible", ["simple-framebuffer"])
    fb.prop_u32s("width", [800])
    fb.prop_u32s("height", [1280])
    fb.prop_u32s("stride", [2400])
    fb.prop_strs("format", ["r8g8b8"])
    fb.prop_strs("status", ["disabled"])
    fb.end_node()
    fb.end_node()  # chosen

    fb.begin_node("reserved-memory")
    fb.begin_node("ramoops@8ee00000")
    fb.prop_strs("compatible", ["ramoops"])
    fb.prop_u32s("reg", [0, ramoops_base, 0, ramoops_size])
    if include_no_map:
        fb.prop("no-map", b"")
    fb.prop_u32s("record-size", [record_size])
    fb.prop_u32s("console-size", [console_size])
    fb.prop_u32s("pmsg-size", [pmsg_size])
    fb.prop_u32s("ftrace-size", [ftrace_size])
    fb.prop_u32s("ecc-size", [ecc_size])
    fb.end_node()
    fb.begin_node("framebuffer@90001000")
    fb.prop_u32s("reg", [0, 0x9000_1000, 0, 1280 * 800 * 3])
    fb.end_node()
    if sibling_overlap:
        fb.begin_node("conflict@8ee40000")
        fb.prop_u32s("reg", [0, 0x8EE4_0000, 0, 0x10000])
        fb.end_node()
    fb.end_node()  # reserved-memory

    fb.begin_node("soc@0")
    fb.begin_node("serial@78b0000")
    fb.prop_strs("status", [uart2_status])
    fb.end_node()
    fb.begin_node("i2c@78b7000")
    fb.begin_node("touchscreen@5d")
    fb.prop_strs("compatible", ["goodix,gt911"])
    fb.prop_u32s("reg", [0x5D])
    fb.prop_u32s("touchscreen-size-x", [800])
    fb.prop_u32s("touchscreen-size-y", [1280])
    fb.end_node()
    fb.end_node()
    fb.begin_node("dsi@1a94000")
    fb.begin_node("panel@0")
    fb.prop_strs("compatible", [panel_compat])
    fb.end_node()
    fb.end_node()
    fb.begin_node("spmi@200f000")
    fb.begin_node("leds@d800")
    fb.prop_strs("compatible", ["qcom,pmi8950-wled"])
    fb.prop_strs("status", [wled_status])
    fb.end_node()
    fb.end_node()
    fb.end_node()  # soc@0

    fb.end_node()  # /
    return fb.build()


class TestTbX304lDtbVerify(unittest.TestCase):
    def test_valid_p13c_dtb_passes(self) -> None:
        rep = tv.verify_tbx304l_dtb_nodes(lv.parse_fdt(build_p13c_dtb()))
        self.assertEqual(rep["panel_compatible"], ["lenovo,tbx304x-nt35521s-boe"])
        self.assertEqual(rep["ramoops"]["base"], "0x8ee00000")
        self.assertEqual(rep["ramoops"]["size"], "0x80000")
        self.assertEqual(rep["ramoops"]["buffer_sum"], "0x74000")
        self.assertEqual(rep["touchscreen"]["i2c_addr"], "0x5d")
        self.assertEqual(rep["uart2_console"]["status"], "okay")
        self.assertEqual(rep["backlight_wled"]["status"], "okay")
        self.assertTrue(rep["simple_framebuffer"]["present"])
        self.assertEqual(rep["simple_framebuffer"]["status"], "disabled")
        self.assertFalse(rep["simple_framebuffer"]["active_at_boot"])
        self.assertEqual(rep["simple_framebuffer"]["width"], 800)
        self.assertEqual(rep["simple_framebuffer"]["height"], 1280)

    def test_rejects_generic_lk2nd_panel_placeholder(self) -> None:
        with self.assertRaises(ValueError) as ctx:
            tv.verify_tbx304l_dtb_nodes(lv.parse_fdt(build_p13c_dtb(panel_compat="lenovo,tbx304x-panel")))
        self.assertIn("placeholder", str(ctx.exception))

    def test_rejects_wrong_panel_variant(self) -> None:
        with self.assertRaises(ValueError):
            tv.verify_tbx304l_dtb_nodes(lv.parse_fdt(build_p13c_dtb(panel_compat="lenovo,tbx304x-jd9364-boe")))

    def test_rejects_non_power_of_two_ramoops_record(self) -> None:
        with self.assertRaises(ValueError):
            tv.verify_tbx304l_dtb_nodes(lv.parse_fdt(build_p13c_dtb(record_size=0x5000)))

    def test_rejects_ramoops_missing_no_map(self) -> None:
        with self.assertRaises(ValueError) as ctx:
            tv.verify_tbx304l_dtb_nodes(lv.parse_fdt(build_p13c_dtb(include_no_map=False)))
        self.assertIn("no-map", str(ctx.exception))

    def test_rejects_ramoops_sibling_overlap(self) -> None:
        with self.assertRaises(ValueError) as ctx:
            tv.verify_tbx304l_dtb_nodes(lv.parse_fdt(build_p13c_dtb(sibling_overlap=True)))
        self.assertIn("overlaps", str(ctx.exception))

    def test_rejects_disabled_uart2_or_wled(self) -> None:
        with self.assertRaises(ValueError):
            tv.verify_tbx304l_dtb_nodes(lv.parse_fdt(build_p13c_dtb(uart2_status="disabled")))
        with self.assertRaises(ValueError):
            tv.verify_tbx304l_dtb_nodes(lv.parse_fdt(build_p13c_dtb(wled_status="disabled")))


if __name__ == "__main__":
    unittest.main()
