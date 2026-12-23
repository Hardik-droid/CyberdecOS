#!/usr/bin/env python3
"""Regression and static-safety tests for distro/init/tablet-diag-init.sh (Phase 12I)."""

from __future__ import annotations

import pathlib
import re
import shutil
import subprocess
import tempfile
import unittest

REPO_ROOT = pathlib.Path(__file__).resolve().parents[2]
INIT_SCRIPT = REPO_ROOT / "distro" / "init" / "tablet-diag-init.sh"


def find_bash() -> str:
    git_bash = pathlib.Path(r"C:\Program Files\Git\bin\bash.exe")
    if git_bash.is_file():
        return str(git_bash)
    which = shutil.which("bash")
    if which:
        return which
    raise RuntimeError("No usable bash interpreter found")


def run_sh(script: str, env: dict[str, str] | None = None) -> subprocess.CompletedProcess[str]:
    bash = find_bash()
    return subprocess.run(
        [bash, "-c", script],
        capture_output=True,
        text=True,
        env=env,
        timeout=15,
    )


def posix_path(p: pathlib.Path) -> str:
    s = p.resolve().as_posix()
    if len(s) >= 2 and s[1] == ":":
        return f"/{s[0].lower()}{s[2:]}"
    return s


class TestTabletDiagInit(unittest.TestCase):
    def setUp(self) -> None:
        self.text = INIT_SCRIPT.read_text(encoding="utf-8")
        self.lines = self.text.splitlines()
        self.init_posix = posix_path(INIT_SCRIPT)

    def test_bash_syntax_ok(self) -> None:
        r = subprocess.run([find_bash(), "-n", str(INIT_SCRIPT)], capture_output=True, text=True)
        self.assertEqual(r.returncode, 0, r.stderr)

    def test_no_dev_null_redirect_before_devtmpfs_verified(self) -> None:
        # Inside diag_find_cmd, diag_is_mounted_fstype, diag_mount_pseudo, and diag_mount_devtmpfs
        # there must be ZERO /dev/null redirections!
        for fn_name in ("diag_find_cmd", "diag_is_mounted_fstype", "diag_mount_pseudo", "diag_mount_devtmpfs"):
            m = re.search(rf"^{fn_name}\(\)\s*\{{(.*?)^\}}", self.text, re.MULTILINE | re.DOTALL)
            self.assertIsNotNone(m, f"Function {fn_name} not found")
            body = "\n".join(
                ln for ln in m.group(1).splitlines() if not ln.lstrip().startswith("#")
            )
            self.assertNotIn("/dev/null", body, f"Premature /dev/null redirect found in {fn_name}")

        # Also ensure diag_mount_devtmpfs never checks `-e` on DEV_NULL as sentinel.
        m_dev = re.search(r"^diag_mount_devtmpfs\(\)\s*\{(.*?)^\}", self.text, re.MULTILINE | re.DOTALL)
        assert m_dev is not None
        self.assertNotIn("-e \"${DEV_NULL}\"", m_dev.group(1))
        self.assertNotIn("-e /dev/null", m_dev.group(1))

    def test_no_storage_writes_or_unauthenticated_shell(self) -> None:
        code = "\n".join(ln for ln in self.lines if not ln.lstrip().startswith("#"))
        for bad_pat in (
            r"/dev/(mmcblk|sd|block|nvme)",
            r"\b(dd|mkfs|mke2fs|fdisk|parted|sfdisk|gdisk|wipefs|blkdiscard|losetup|swapon|fsck|e2fsck)\b",
            r"\b(telnetd|httpd|sshd|nc|netcat|socat|dropbear|getty|agetty|login)\b",
            r"(?<![A-Za-z0-9_])rw(?![A-Za-z0-9_])",
        ):
            self.assertIsNone(re.search(bad_pat, code), f"Forbidden pattern matched: {bad_pat}")

    def test_timeout_wraps_both_open_and_write_for_ttygs0(self) -> None:
        m = re.search(r"^diag_usb_cdc_emit_once\(\)\s*\{(.*?)^\}", self.text, re.MULTILINE | re.DOTALL)
        self.assertIsNotNone(m)
        body = m.group(1)
        # Ensure redirection to DEV_TTYGS0 occurs inside `sh -c '...'`, NOT outside `timeout`
        self.assertIn("timeout -k 1 2 sh -c 'exec cat -- \"$1\" > \"$2\"'", body)
        self.assertIn("</dev/null", body)

    def test_regression_empty_dev_mounts_devtmpfs_and_verifies_char(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = pathlib.Path(td)
            (root / "proc").mkdir()
            (root / "dev").mkdir()  # Initially EMPTY /dev!
            (root / "proc" / "mounts").write_text("rootfs / rootfs rw 0 0\n", encoding="utf-8")
            rp = posix_path(root)
            script = f"""
set -eu
CYBERDECK_DIAG_SOURCE_ONLY=1
CYBERDECK_DIAG_ROOT_PREFIX='{rp}'
. '{self.init_posix}'
MOUNT_CALLS=0
CHAR_DEV_PRESENT=0
diag_is_char_dev() {{ [ "$1" = "${{DEV_NULL}}" ] && [ "${{CHAR_DEV_PRESENT}}" -eq 1 ]; }}
mount() {{
  MOUNT_CALLS=$((MOUNT_CALLS + 1))
  [ "$1" = "-t" ] && [ "$2" = "devtmpfs" ] || return 1
  printf 'devtmpfs %s devtmpfs nosuid,noexec,mode=0755 0 0\\n' "${{DEV_DIR}}" >> "${{PROC_DIR}}/mounts"
  CHAR_DEV_PRESENT=1
}}
diag_mount_devtmpfs
[ "${{MOUNT_CALLS}}" -eq 1 ]
[ "${{DEV_OK}}" -eq 1 ]
[ ! -f "${{DEV_NULL}}" ]
echo "EMPTY_DEV_OK"
"""
            r = run_sh(script)
            self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
            self.assertIn("EMPTY_DEV_OK", r.stdout)

    def test_regression_regular_file_dev_null_does_not_skip_devtmpfs(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = pathlib.Path(td)
            (root / "proc").mkdir()
            (root / "dev").mkdir()
            (root / "dev" / "null").write_text("bogus regular file", encoding="utf-8")
            (root / "proc" / "mounts").write_text("rootfs / rootfs rw 0 0\n", encoding="utf-8")
            rp = posix_path(root)
            script = f"""
set -eu
CYBERDECK_DIAG_SOURCE_ONLY=1
CYBERDECK_DIAG_ROOT_PREFIX='{rp}'
. '{self.init_posix}'
MOUNT_CALLS=0
CHAR_DEV_PRESENT=0
diag_is_char_dev() {{ [ "$1" = "${{DEV_NULL}}" ] && [ "${{CHAR_DEV_PRESENT}}" -eq 1 ]; }}
mount() {{
  MOUNT_CALLS=$((MOUNT_CALLS + 1))
  [ "$1" = "-t" ] && [ "$2" = "devtmpfs" ] || return 1
  printf 'devtmpfs %s devtmpfs nosuid,noexec,mode=0755 0 0\\n' "${{DEV_DIR}}" >> "${{PROC_DIR}}/mounts"
  CHAR_DEV_PRESENT=1
}}
diag_mount_devtmpfs
[ "${{MOUNT_CALLS}}" -eq 1 ]
[ "${{DEV_OK}}" -eq 1 ]
echo "BOGUS_FILE_OVERRIDDEN_OK"
"""
            r = run_sh(script)
            self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
            self.assertIn("BOGUS_FILE_OVERRIDDEN_OK", r.stdout)

    def test_already_mounted_devtmpfs_skips_remount_and_verifies_char(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = pathlib.Path(td)
            (root / "proc").mkdir()
            (root / "dev").mkdir()
            rp = posix_path(root)
            (root / "proc" / "mounts").write_text(
                f"devtmpfs {rp}/dev devtmpfs nosuid,noexec,mode=0755 0 0\n", encoding="utf-8"
            )
            script = f"""
set -eu
CYBERDECK_DIAG_SOURCE_ONLY=1
CYBERDECK_DIAG_ROOT_PREFIX='{rp}'
. '{self.init_posix}'
MOUNT_CALLS=0
diag_is_char_dev() {{ [ "$1" = "${{DEV_NULL}}" ]; }}
mount() {{ MOUNT_CALLS=$((MOUNT_CALLS + 1)); return 1; }}
diag_mount_devtmpfs
[ "${{MOUNT_CALLS}}" -eq 0 ]
[ "${{DEV_OK}}" -eq 1 ]
echo "ALREADY_MOUNTED_OK"
"""
            r = run_sh(script)
            self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
            self.assertIn("ALREADY_MOUNTED_OK", r.stdout)

    def test_already_mounted_devtmpfs_fails_if_dev_null_not_char(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = pathlib.Path(td)
            (root / "proc").mkdir()
            (root / "dev").mkdir()
            (root / "dev" / "null").write_text("not a char device", encoding="utf-8")
            rp = posix_path(root)
            (root / "proc" / "mounts").write_text(
                f"devtmpfs {rp}/dev devtmpfs nosuid,noexec,mode=0755 0 0\n", encoding="utf-8"
            )
            script = f"""
set -eu
CYBERDECK_DIAG_SOURCE_ONLY=1
CYBERDECK_DIAG_ROOT_PREFIX='{rp}'
. '{self.init_posix}'
diag_is_char_dev() {{ return 1; }}
if diag_mount_devtmpfs; then
  echo "SHOULD_HAVE_FAILED"
  exit 1
fi
[ "${{FATAL_REASON}}" = "dev_null_not_char_on_devtmpfs" ]
[ "${{DEV_OK}}" -eq 0 ]
echo "FAIL_CLOSED_OK"
"""
            r = run_sh(script)
            self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
            self.assertIn("FAIL_CLOSED_OK", r.stdout)

    def test_wrong_fstype_tmpfs_on_dev_is_not_skipped(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = pathlib.Path(td)
            (root / "proc").mkdir()
            (root / "dev").mkdir()
            rp = posix_path(root)
            (root / "proc" / "mounts").write_text(
                f"tmpfs {rp}/dev tmpfs rw 0 0\n", encoding="utf-8"
            )
            script = f"""
set -eu
CYBERDECK_DIAG_SOURCE_ONLY=1
CYBERDECK_DIAG_ROOT_PREFIX='{rp}'
. '{self.init_posix}'
MOUNT_CALLS=0
CHAR_DEV_PRESENT=0
diag_is_char_dev() {{ [ "$1" = "${{DEV_NULL}}" ] && [ "${{CHAR_DEV_PRESENT}}" -eq 1 ]; }}
mount() {{
  MOUNT_CALLS=$((MOUNT_CALLS + 1))
  printf 'devtmpfs %s devtmpfs nosuid,noexec,mode=0755 0 0\\n' "${{DEV_DIR}}" >> "${{PROC_DIR}}/mounts"
  CHAR_DEV_PRESENT=1
}}
diag_mount_devtmpfs
[ "${{MOUNT_CALLS}}" -eq 1 ]
[ "${{DEV_OK}}" -eq 1 ]
echo "WRONG_FSTYPE_FIXED_OK"
"""
            r = run_sh(script)
            self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
            self.assertIn("WRONG_FSTYPE_FIXED_OK", r.stdout)

    def test_parse_timeout_clamping_and_defaults(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = pathlib.Path(td)
            (root / "proc").mkdir()
            rp = posix_path(root)
            cases = [
                ("console=tty0", "120"),
                ("cyberdeck.diag_timeout=45", "45"),
                ("cyberdeck.diag_timeout=3", "15"),
                ("cyberdeck.diag_timeout=9999", "600"),
                ("cyberdeck.diag_timeout=oops", "120"),
            ]
            for cmdline, expected in cases:
                (root / "proc" / "cmdline").write_text(cmdline + "\n", encoding="utf-8")
                script = f"""
set -eu
CYBERDECK_DIAG_SOURCE_ONLY=1
CYBERDECK_DIAG_ROOT_PREFIX='{rp}'
. '{self.init_posix}'
diag_parse_timeout
printf '%s' "${{DIAG_TIMEOUT}}"
"""
                r = run_sh(script)
                self.assertEqual(r.returncode, 0, r.stderr)
                self.assertEqual(r.stdout.strip(), expected, f"Failed for {cmdline!r}")

    def test_delayed_udc_retry_succeeds(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = pathlib.Path(td)
            (root / "proc").mkdir()
            (root / "sys" / "class" / "udc").mkdir(parents=True)
            cfg = root / "sys" / "kernel" / "config" / "usb_gadget"
            cfg.mkdir(parents=True)
            rp = posix_path(root)
            (root / "proc" / "mounts").write_text(
                f"configfs {rp}/sys/kernel/config configfs nodev,noexec,nosuid 0 0\n",
                encoding="utf-8",
            )
            script = f"""
set -eu
CYBERDECK_DIAG_SOURCE_ONLY=1
CYBERDECK_DIAG_ROOT_PREFIX='{rp}'
. '{self.init_posix}'
diag_usb_cdc_setup && exit 1 || true
[ "${{USB_GADGET_ACTIVE}}" -eq 0 ]
mkdir -p "${{SYS_DIR}}/class/udc/78db000.usb"
diag_usb_cdc_setup
[ "${{USB_GADGET_ACTIVE}}" -eq 1 ]
[ "${{USB_UDC_NAME}}" = "78db000.usb" ]
[ "$(cat "${{USB_GADGET_DIR}}/UDC")" = "78db000.usb" ]
diag_usb_cdc_teardown
[ "${{USB_GADGET_ACTIVE}}" -eq 0 ]
echo "DELAYED_UDC_OK"
"""
            r = run_sh(script)
            self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
            self.assertIn("DELAYED_UDC_OK", r.stdout)

    def test_headless_mode_continues_without_console(self) -> None:
        # Static + control-flow verification that console failure alone does NOT halt when RUN_OK=1.
        self.assertIn('if ! diag_setup_console && [ "${RUN_OK}" -ne 1 ]; then', self.text)
        self.assertIn('console_mode: HEADLESS', self.text)

    def test_heartbeat_marks_and_snapshot_logging(self) -> None:
        self.assertIn('HEARTBEAT_MARKS="1 5 10 15 30 60 120"', self.text)
        with tempfile.TemporaryDirectory() as td:
            root = pathlib.Path(td)
            (root / "proc" / "bus" / "input").mkdir(parents=True)
            (root / "sys" / "kernel" / "debug" / "clk").mkdir(parents=True)
            (root / "sys" / "class" / "udc" / "78db000.usb").mkdir(parents=True)
            (root / "sys" / "class" / "drm" / "card0-DSI-1").mkdir(parents=True)
            (root / "sys" / "class" / "graphics" / "fb0").mkdir(parents=True)
            (root / "run").mkdir()
            (root / "dev").mkdir()
            (root / "proc" / "uptime").write_text("10.05 38.12\n", encoding="utf-8")
            (root / "sys" / "kernel" / "debug" / "clk" / "clk_summary").write_text("hdr\nclk1\nclk2\n", encoding="utf-8")
            (root / "sys" / "kernel" / "debug" / "devices_deferred").write_text("1c00000.gpu\n", encoding="utf-8")
            (root / "sys" / "class" / "udc" / "78db000.usb" / "state").write_text("configured\n", encoding="utf-8")
            (root / "sys" / "class" / "drm" / "card0-DSI-1" / "status").write_text("connected\n", encoding="utf-8")
            (root / "sys" / "class" / "graphics" / "fb0" / "virtual_size").write_text("800,1280\n", encoding="utf-8")
            (root / "proc" / "bus" / "input" / "devices").write_text('N: Name="goodix-ts"\n', encoding="utf-8")
            (root / "dev" / "kmsg").write_text("", encoding="utf-8")
            rp = posix_path(root)
            script = f"""
set -eu
CYBERDECK_DIAG_SOURCE_ONLY=1
CYBERDECK_DIAG_ROOT_PREFIX='{rp}'
. '{self.init_posix}'
DEV_OK=1
RUN_OK=1
diag_is_char_dev() {{ [ "$1" = "${{DEV_KMSG}}" ]; }}
diag_log_heartbeat_snapshot 10
cat "${{LOG_FILE}}"
"""
            r = run_sh(script)
            self.assertEqual(r.returncode, 0, r.stderr)
            out = r.stdout
            for needle in (
                "HEARTBEAT t=10s",
                "hb_clk_summary_lines: 3",
                "hb_deferred: 1c00000.gpu",
                "hb_deferred_count: 1",
                "hb_usb_udc: 78db000.usb state=configured",
                "hb_drm: card0-DSI-1 status=connected",
                "hb_fb: fb0 virtual_size=800,1280",
                "hb_input_count: 1",
            ):
                self.assertIn(needle, out)
            kmsg_text = (root / "dev" / "kmsg").read_text(encoding="utf-8")
            self.assertIn("<6>[cyberdeck-diag] HEARTBEAT t=10s", kmsg_text)


if __name__ == "__main__":
    unittest.main()
