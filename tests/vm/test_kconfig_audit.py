#!/usr/bin/env python3
"""Positive and negative regression tests for scripts/linux/kconfig_audit.py."""

from __future__ import annotations

import pathlib
import sys
import unittest

REPO_ROOT = pathlib.Path(__file__).resolve().parents[2]
sys.path.insert(0, str(REPO_ROOT / "scripts" / "linux"))

import kconfig_audit as ka  # noqa: E402


def make_valid_config() -> dict[str, str]:
    cfg = {sym: "y" for sym in ka.REQUIRED_BUILTIN}
    cfg["CONFIG_FB"] = "y"
    cfg["CONFIG_FB_SIMPLE"] = "n"
    return cfg


class TestKconfigAudit(unittest.TestCase):
    def test_valid_config_passes(self) -> None:
        errors, lines = ka.audit_kconfig(make_valid_config())
        self.assertEqual(errors, [])
        self.assertIn("CONFIG_MSM_GCC_8917=y", lines)
        self.assertIn("CONFIG_PINCTRL_MSM8917=y", lines)
        self.assertIn("CONFIG_PHY_QCOM_USB_HS_28NM=y", lines)
        self.assertIn("CONFIG_CHARGER_QCOM_SMBCHG=y", lines)
        for guard in (
            "CONFIG_USB_CHIPIDEA_MSM",
            "CONFIG_CONFIGFS_FS",
            "CONFIG_USB_LIBCOMPOSITE",
            "CONFIG_USB_U_SERIAL",
            "CONFIG_QCOM_PMIC_SEC_WRITE",
        ):
            self.assertIn(f"{guard}=y", lines)

    def test_rejects_missing_msm_gcc_8917(self) -> None:
        cfg = make_valid_config()
        cfg["CONFIG_MSM_GCC_8917"] = "n"
        errors, _ = ka.audit_kconfig(cfg)
        self.assertTrue(any("CONFIG_MSM_GCC_8917" in e for e in errors))

    def test_rejects_module_msm_gcc_8917(self) -> None:
        cfg = make_valid_config()
        cfg["CONFIG_MSM_GCC_8917"] = "m"
        errors, _ = ka.audit_kconfig(cfg)
        self.assertTrue(any("CONFIG_MSM_GCC_8917" in e and "actual=m" in e for e in errors))

    def test_rejects_missing_pinctrl_msm8917(self) -> None:
        cfg = make_valid_config()
        del cfg["CONFIG_PINCTRL_MSM8917"]
        errors, _ = ka.audit_kconfig(cfg)
        self.assertTrue(any("CONFIG_PINCTRL_MSM8917" in e for e in errors))

    def test_rejects_missing_usb_28nm_femtophy(self) -> None:
        cfg = make_valid_config()
        cfg["CONFIG_PHY_QCOM_USB_HS_28NM"] = "n"
        errors, _ = ka.audit_kconfig(cfg)
        self.assertTrue(any("CONFIG_PHY_QCOM_USB_HS_28NM" in e for e in errors))

    def test_rejects_missing_smbchg_for_usb_extcon(self) -> None:
        cfg = make_valid_config()
        cfg["CONFIG_CHARGER_QCOM_SMBCHG"] = "n"
        errors, _ = ka.audit_kconfig(cfg)
        self.assertTrue(any("CONFIG_CHARGER_QCOM_SMBCHG" in e for e in errors))

    def test_rejects_missing_or_module_phase13e_usb_guards(self) -> None:
        guards = (
            "CONFIG_USB_CHIPIDEA_MSM",
            "CONFIG_CONFIGFS_FS",
            "CONFIG_USB_LIBCOMPOSITE",
            "CONFIG_USB_U_SERIAL",
            "CONFIG_QCOM_PMIC_SEC_WRITE",
        )
        for sym in guards:
            for bad_val in ("n", "m"):
                with self.subTest(sym=sym, bad_val=bad_val):
                    cfg = make_valid_config()
                    cfg[sym] = bad_val
                    errors, _ = ka.audit_kconfig(cfg)
                    self.assertTrue(
                        any(sym in e and f"actual={bad_val}" in e for e in errors),
                        f"Expected failure for {sym}={bad_val}, got {errors}",
                    )

    def test_rejects_drm_simpledrm_and_fb_simple_conflict(self) -> None:
        cfg = make_valid_config()
        cfg["CONFIG_FB_SIMPLE"] = "y"
        errors, _ = ka.audit_kconfig(cfg)
        self.assertTrue(any("CONFLICT:CONFIG_DRM_SIMPLEDRM=y_and_CONFIG_FB_SIMPLE=y" in e for e in errors))

    def test_rejects_actual_p13c_b02_config_if_present(self) -> None:
        p13c_cfg = REPO_ROOT / "artifacts" / "p13c-b02" / "reports" / "kernel.config"
        if not p13c_cfg.is_file():
            self.skipTest("Local p13c-b02 kernel.config not present")
        parsed = ka.parse_kconfig(p13c_cfg.read_text(encoding="utf-8", errors="replace"))
        errors, _ = ka.audit_kconfig(parsed)
        for missing in (
            "CONFIG_MSM_GCC_8917",
            "CONFIG_PINCTRL_MSM8917",
            "CONFIG_PHY_QCOM_USB_HS_28NM",
            "CONFIG_CHARGER_QCOM_SMBCHG",
        ):
            self.assertTrue(any(missing in e for e in errors), f"Expected failure for {missing}, got {errors}")


if __name__ == "__main__":
    unittest.main()
