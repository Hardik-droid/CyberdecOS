#!/usr/bin/env python3
"""Fail-closed pre-compilation kernel .config auditor for TB-X304L Phase 13E.

Validates the merged & olddefconfig-resolved .config BEFORE expensive ARM64
Image.gz compilation. Rejects:
  - Missing or non-built-in (=m or unset) required hardware providers
    including CONFIG_MSM_GCC_8917, CONFIG_PINCTRL_MSM8917,
    CONFIG_PHY_QCOM_USB_HS_28NM, CONFIG_CHARGER_QCOM_SMBCHG, and the
    verified Phase 13E USB/ConfigFS/SMBCHG guard symbols
    (CONFIG_USB_CHIPIDEA_MSM, CONFIG_CONFIGFS_FS, CONFIG_USB_LIBCOMPOSITE,
    CONFIG_USB_U_SERIAL, CONFIG_QCOM_PMIC_SEC_WRITE).
  - Mutually-exclusive CONFIG_DRM_SIMPLEDRM=y + CONFIG_FB_SIMPLE=y.
"""

from __future__ import annotations

import argparse
import pathlib
import sys

REQUIRED_BUILTIN: tuple[str, ...] = (
    # Core ARM64 / DT / Initramfs
    "CONFIG_ARM64",
    "CONFIG_ARCH_QCOM",
    "CONFIG_OF",
    "CONFIG_BLK_DEV_INITRD",
    "CONFIG_RD_GZIP",
    "CONFIG_DEVTMPFS",
    "CONFIG_DEVTMPFS_MOUNT",
    "CONFIG_PROC_FS",
    "CONFIG_SYSFS",
    "CONFIG_TMPFS",
    # Phase 13D MSM8917 SoC clock, pinctrl, APCS & IOMMU providers
    "CONFIG_MSM_GCC_8917",
    "CONFIG_PINCTRL_MSM8917",
    "CONFIG_QCOM_A53PLL",
    "CONFIG_QCOM_CLK_APCS_MSM8916",
    "CONFIG_QCOM_CLK_SMD_RPM",
    "CONFIG_QCOM_APCS_IPC",
    "CONFIG_QCOM_IOMMU",
    # Persistent crash logging & symbol resolution
    "CONFIG_PSTORE",
    "CONFIG_PSTORE_RAM",
    "CONFIG_PSTORE_CONSOLE",
    "CONFIG_PSTORE_PMSG",
    "CONFIG_KALLSYMS",
    "CONFIG_PRINTK",
    "CONFIG_PRINTK_TIME",
    # Serial & early console
    "CONFIG_SERIAL_EARLYCON",
    "CONFIG_SERIAL_MSM",
    "CONFIG_SERIAL_MSM_CONSOLE",
    # Display, DRM framebuffer console, exact panel & WLED backlight
    "CONFIG_BACKLIGHT_CLASS_DEVICE",
    "CONFIG_BACKLIGHT_QCOM_WLED",
    "CONFIG_DRM",
    "CONFIG_DRM_SIMPLEDRM",
    "CONFIG_DRM_FBDEV_EMULATION",
    "CONFIG_FRAMEBUFFER_CONSOLE",
    "CONFIG_DRM_MSM",
    "CONFIG_DRM_MSM_MDP5",
    "CONFIG_DRM_MSM_DSI",
    "CONFIG_DRM_MSM_DSI_28NM_PHY",
    "CONFIG_DRM_PANEL_LENOVO_TBX304X_NT35521S_BOE",
    # Touchscreen
    "CONFIG_INPUT_TOUCHSCREEN",
    "CONFIG_TOUCHSCREEN_GOODIX",
    # USB ChipIdea, 28nm Femto PHY, SMBCHG extcon/vbus & CDC-ACM gadget
    "CONFIG_USB_CHIPIDEA",
    "CONFIG_USB_CHIPIDEA_MSM",
    "CONFIG_USB_CHIPIDEA_UDC",
    "CONFIG_PHY_QCOM_USB_HS_28NM",
    "CONFIG_CHARGER_QCOM_SMBCHG",
    "CONFIG_QCOM_PMIC_SEC_WRITE",
    "CONFIG_USB_GADGET",
    "CONFIG_CONFIGFS_FS",
    "CONFIG_USB_LIBCOMPOSITE",
    "CONFIG_USB_U_SERIAL",
    "CONFIG_USB_CONFIGFS",
    "CONFIG_USB_CONFIGFS_ACM",
    "CONFIG_USB_F_ACM",
    "CONFIG_USB_CONFIGFS_SERIAL",
    # Storage
    "CONFIG_MMC_SDHCI_MSM",
)


def parse_kconfig(text: str) -> dict[str, str]:
    values: dict[str, str] = {}
    for raw_line in text.splitlines():
        line = raw_line.strip()
        if line.startswith("# ") and line.endswith(" is not set"):
            sym = line[2 : -len(" is not set")].strip()
            values[sym] = "n"
        elif "=" in line and not line.startswith("#"):
            sym, val = line.split("=", 1)
            values[sym.strip()] = val.strip()
    return values


def audit_kconfig(config_values: dict[str, str]) -> tuple[list[str], list[str]]:
    errors: list[str] = []
    report_lines: list[str] = []

    y_count = sum(1 for v in config_values.values() if v == "y")
    m_count = sum(1 for v in config_values.values() if v == "m")
    report_lines.append("# TB-X304L Phase 13E PRE-COMPILE Kernel Config Audit (msm89x7-mainline/linux @ ff52314fba7f)")
    report_lines.append(f"# Built-in count (=y): {y_count}")
    report_lines.append(f"# Module count (=m): {m_count}")

    if config_values.get("CONFIG_DRM_SIMPLEDRM") == "y" and config_values.get("CONFIG_FB_SIMPLE") == "y":
        msg = "CONFLICT:CONFIG_DRM_SIMPLEDRM=y_and_CONFIG_FB_SIMPLE=y"
        errors.append(msg)
        report_lines.append(msg)

    report_lines.append("# DRM/FB path check:")
    for sym in (
        "CONFIG_DRM_SIMPLEDRM",
        "CONFIG_FB_SIMPLE",
        "CONFIG_FB",
        "CONFIG_DRM_FBDEV_EMULATION",
        "CONFIG_FRAMEBUFFER_CONSOLE",
    ):
        report_lines.append(f"  {sym}={config_values.get(sym, 'unset')}")

    report_lines.append(f"# Mandatory built-in check ({len(REQUIRED_BUILTIN)} symbols):")
    for sym in REQUIRED_BUILTIN:
        actual = config_values.get(sym, "unset")
        if actual != "y":
            msg = f"MISSING_BUILTIN:{sym} (actual={actual})"
            errors.append(msg)
            report_lines.append(msg)
        else:
            report_lines.append(f"{sym}=y")

    return errors, report_lines


def main() -> int:
    parser = argparse.ArgumentParser(description="Fail-closed Kconfig auditor for TB-X304L Phase 13E")
    parser.add_argument("--config", required=True, type=pathlib.Path)
    parser.add_argument("--report-out", type=pathlib.Path, default=None)
    args = parser.parse_args()

    cfg = parse_kconfig(args.config.read_text(encoding="utf-8", errors="replace"))
    errors, lines = audit_kconfig(cfg)
    report_text = "\n".join(lines) + "\n"
    if args.report_out:
        args.report_out.parent.mkdir(parents=True, exist_ok=True)
        args.report_out.write_text(report_text, encoding="utf-8")
    sys.stdout.write(report_text)
    if errors:
        print(f"ERROR: Kconfig audit FAILED with {len(errors)} error(s).", file=sys.stderr)
        return 1
    print("PRECOMPILE_KCONFIG_AUDIT_OK")
    return 0


if __name__ == "__main__":
    sys.exit(main())
