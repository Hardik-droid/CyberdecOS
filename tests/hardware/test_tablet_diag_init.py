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
        timeout=60,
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
        # Serial writes are serialized solely through diag_serial_beacon_worker (persistent FD 3
        # after bounded open check); diag_usb_worker must NOT call diag_usb_cdc_emit_once.
        m_open = re.search(r"^diag_serial_open_fd_bounded\(\)\s*\{(.*?)^\}", self.text, re.MULTILINE | re.DOTALL)
        self.assertIsNotNone(m_open)
        open_body = m_open.group(1)
        self.assertIn("timeout -k 1 2 sh -c ': > \"$1\"'", open_body)
        self.assertIn("</dev/null", open_body)
        self.assertIn("SERIAL_BEACON_ERR_FILE", open_body)
        self.assertIn('exec 3>"${DEV_TTYGS0}"', open_body)

        m_uw = re.search(r"^diag_usb_worker\(\)\s*\{(.*?)^\}", self.text, re.MULTILINE | re.DOTALL)
        self.assertIsNotNone(m_uw)
        uw_code = "\n".join(ln for ln in m_uw.group(1).splitlines() if not ln.lstrip().startswith("#"))
        self.assertNotIn("diag_usb_cdc_emit_once", uw_code)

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
                ("console=tty0", "300"),
                ("cyberdeck.diag_timeout=45", "45"),
                ("cyberdeck.diag_timeout=3", "15"),
                ("cyberdeck.diag_timeout=9999", "600"),
                ("cyberdeck.diag_timeout=oops", "300"),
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
        # Static + dynamic verification that console failure alone does NOT halt when RUN_OK=1.
        self.assertIn('elif [ "${RUN_OK}" -ne 1 ]; then', self.text)
        self.assertIn("CD_STAGE_05_CONSOLE_READY_FAIL reason=console_unavailable_headless", self.text)
        self.assertIn("console_mode: HEADLESS", self.text)
        with tempfile.TemporaryDirectory() as td:
            root = pathlib.Path(td)
            rp = self._prepare_mock_root(root, with_usb=False, cmdline="cyberdeck.diag_timeout=15")
            script = f"""
set -eu
CYBERDECK_DIAG_SOURCE_ONLY=1
CYBERDECK_DIAG_ROOT_PREFIX='{rp}'
. '{self.init_posix}'
diag_is_char_dev() {{ [ "$1" = "${{DEV_KMSG}}" ] || [ "$1" = "${{DEV_NULL}}" ]; }}
diag_setup_console() {{ CONSOLE_OK=0; return 1; }}
diag_usb_worker() {{ diag_usb_cdc_setup || true; exit 0; }}
sleep() {{ :; }}
main
"""
            r = run_sh(script)
            self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
            log_text = (root / "run" / "cyberdeck-diag.log").read_text(encoding="utf-8")
            self.assertIn("CD_STAGE_05_CONSOLE_READY_FAIL reason=console_unavailable_headless", log_text)
            self.assertIn("console_mode: HEADLESS", log_text)
            self.assertIn("CD_STAGE_10_RUNTIME_READY", log_text)
            self.assertIn("HEARTBEAT t=15s", log_text)

    def test_heartbeat_marks_and_snapshot_logging(self) -> None:
        self.assertIn('HEARTBEAT_MARKS="1 5 10 15 30 60 120 180 240 300"', self.text)
        self.assertIn("DIAG_TIMEOUT_DEFAULT=300", self.text)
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
            (root / "proc" / "meminfo").write_text(
                "MemTotal:        2048000 kB\nMemFree:          512000 kB\nMemAvailable:    1500000 kB\n",
                encoding="utf-8",
            )
            (root / "proc" / "cpuinfo").write_text(
                "processor\t: 0\nprocessor\t: 1\nprocessor\t: 2\nprocessor\t: 3\n",
                encoding="utf-8",
            )
            (root / "sys" / "kernel" / "debug" / "clk" / "clk_summary").write_text("hdr\nclk1\nclk2\n", encoding="utf-8")
            (root / "sys" / "kernel" / "debug" / "devices_deferred").write_text("1c00000.gpu\n", encoding="utf-8")
            (root / "sys" / "class" / "udc" / "78db000.usb" / "state").write_text("configured\n", encoding="utf-8")
            (root / "sys" / "class" / "drm" / "card0-DSI-1" / "status").write_text("connected\n", encoding="utf-8")
            (root / "sys" / "class" / "graphics" / "fb0" / "virtual_size").write_text("800,1280\n", encoding="utf-8")
            (root / "proc" / "bus" / "input" / "devices").write_text('N: Name="goodix-ts"\n', encoding="utf-8")
            (root / "dev" / "kmsg").write_text("", encoding="utf-8")
            (root / "run" / "usb-diag.state").write_text(
                "state=FAILED\nreason=configfs_dir_missing\nudc=none\ngadget_state=unavailable\nstages=06_FAIL:configfs_dir_missing\nattempts=1\n",
                encoding="utf-8",
            )
            rp = posix_path(root)
            script = f"""
set -eu
CYBERDECK_DIAG_SOURCE_ONLY=1
CYBERDECK_DIAG_ROOT_PREFIX='{rp}'
CYBERDECK_BUILD_ID='p13e-test-99'
. '{self.init_posix}'
DEV_OK=1
RUN_OK=1
BOOT_ID='test-boot-id-123'
diag_is_char_dev() {{ [ "$1" = "${{DEV_KMSG}}" ]; }}
diag_log_heartbeat_snapshot 10
cat "${{LOG_FILE}}"
"""
            r = run_sh(script)
            self.assertEqual(r.returncode, 0, r.stderr)
            out = r.stdout
            for needle in (
                "HEARTBEAT t=10s hb_count=1 build_id=p13e-test-99 boot_id=test-boot-id-123",
                "hb_ram: total='2048000 kB' avail='1500000 kB' free='512000 kB'",
                "hb_cpu_count: 4",
                "hb_clk_summary_lines: 3",
                "hb_deferred: 1c00000.gpu",
                "hb_deferred_count: 1",
                "hb_usb_diag: state=FAILED udc=none gadget_state=unavailable reason=configfs_dir_missing stages=06_FAIL:configfs_dir_missing attempts=1",
                "hb_usb_udc: 78db000.usb state=configured",
                "hb_drm: card0-DSI-1 status=connected",
                "hb_fb: fb0 virtual_size=800,1280",
                'hb_touchscreen: "goodix-ts"',
                "hb_input_count: 1",
            ):
                self.assertIn(needle, out)
            kmsg_text = (root / "dev" / "kmsg").read_text(encoding="utf-8")
            self.assertIn("<6>[cyberdeck-diag] HEARTBEAT t=10s hb_count=1 build_id=p13e-test-99 boot_id=test-boot-id-123", kmsg_text)

    def test_build_and_boot_id_startup_and_fallback(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = pathlib.Path(td)
            (root / "proc" / "sys" / "kernel" / "random").mkdir(parents=True)
            (root / "proc" / "sys" / "kernel" / "random" / "boot_id").write_text(
                "11111111-2222-3333-4444-555555555555\n", encoding="utf-8"
            )
            (root / "proc" / "uptime").write_text("4.20 12.00\n", encoding="utf-8")
            rp = posix_path(root)

            # Default BUILD_ID and real boot_id
            r1 = run_sh(f"""
set -eu
CYBERDECK_DIAG_SOURCE_ONLY=1
CYBERDECK_DIAG_ROOT_PREFIX='{rp}'
. '{self.init_posix}'
diag_init_boot_id
printf 'BUILD=%s BOOT=%s' "${{BUILD_ID}}" "${{BOOT_ID}}"
""")
            self.assertEqual(r1.returncode, 0, r1.stderr)
            self.assertEqual(r1.stdout.strip(), "BUILD=p13e-b03 BOOT=11111111-2222-3333-4444-555555555555")

            # Custom BUILD_ID and fallback boot_id when file is absent
            (root / "proc" / "sys" / "kernel" / "random" / "boot_id").unlink()
            r2 = run_sh(f"""
set -eu
CYBERDECK_DIAG_SOURCE_ONLY=1
CYBERDECK_DIAG_ROOT_PREFIX='{rp}'
CYBERDECK_BUILD_ID='p13e-custom-07'
. '{self.init_posix}'
uname() {{ printf '6.12.0-tbx304l\\n'; }}
diag_init_boot_id
printf 'BUILD=%s BOOT=%s' "${{BUILD_ID}}" "${{BOOT_ID}}"
""")
            self.assertEqual(r2.returncode, 0, r2.stderr)
            self.assertIn("BUILD=p13e-custom-07", r2.stdout)
            self.assertIn("BOOT=6.12.0-tbx304l-4.20-", r2.stdout)

    def test_usb_stage_failure_reasons_logged_explicitly(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = pathlib.Path(td)
            (root / "proc").mkdir()
            (root / "run").mkdir()
            (root / "sys" / "class" / "udc").mkdir(parents=True)
            (root / "dev").mkdir()
            (root / "dev" / "kmsg").write_text("", encoding="utf-8")
            rp = posix_path(root)

            # Case 1: configfs directory missing
            r1 = run_sh(f"""
set -eu
CYBERDECK_DIAG_SOURCE_ONLY=1
CYBERDECK_DIAG_ROOT_PREFIX='{rp}'
. '{self.init_posix}'
DEV_OK=1
RUN_OK=1
diag_is_char_dev() {{ [ "$1" = "${{DEV_KMSG}}" ]; }}
diag_usb_cdc_setup && exit 1 || true
cat "${{USB_STATE_FILE}}"
cat "${{LOG_FILE}}"
""")
            self.assertEqual(r1.returncode, 0, r1.stdout + r1.stderr)
            self.assertIn("state=FAILED", r1.stdout)
            self.assertIn("reason=configfs_dir_missing", r1.stdout)
            self.assertIn("CD_STAGE_06_CONFIGFS_READY_FAIL reason=configfs_dir_missing", r1.stdout)

            # Case 2: configfs exists but usb_gadget subsystem missing
            (root / "sys" / "kernel" / "config").mkdir(parents=True)
            (root / "proc" / "mounts").write_text(
                f"configfs {rp}/sys/kernel/config configfs nodev,noexec,nosuid 0 0\n",
                encoding="utf-8",
            )
            (root / "run" / "cyberdeck-diag.log").write_text("", encoding="utf-8")
            r2 = run_sh(f"""
set -eu
CYBERDECK_DIAG_SOURCE_ONLY=1
CYBERDECK_DIAG_ROOT_PREFIX='{rp}'
. '{self.init_posix}'
DEV_OK=1
RUN_OK=1
diag_is_char_dev() {{ [ "$1" = "${{DEV_KMSG}}" ]; }}
diag_usb_cdc_setup && exit 1 || true
cat "${{USB_STATE_FILE}}"
cat "${{LOG_FILE}}"
""")
            self.assertEqual(r2.returncode, 0, r2.stdout + r2.stderr)
            self.assertIn("state=FAILED", r2.stdout)
            self.assertIn("reason=usb_gadget_subsystem_missing", r2.stdout)
            self.assertIn("CD_STAGE_06_CONFIGFS_READY_FAIL reason=usb_gadget_subsystem_missing", r2.stdout)

            # Case 3: configfs + usb_gadget ready, no UDC controller -> WAIT
            (root / "sys" / "kernel" / "config" / "usb_gadget").mkdir(parents=True)
            (root / "run" / "cyberdeck-diag.log").write_text("", encoding="utf-8")
            r3 = run_sh(f"""
set -eu
CYBERDECK_DIAG_SOURCE_ONLY=1
CYBERDECK_DIAG_ROOT_PREFIX='{rp}'
. '{self.init_posix}'
DEV_OK=1
RUN_OK=1
diag_is_char_dev() {{ [ "$1" = "${{DEV_KMSG}}" ]; }}
diag_usb_cdc_setup && exit 1 || true
cat "${{USB_STATE_FILE}}"
cat "${{LOG_FILE}}"
""")
            self.assertEqual(r3.returncode, 0, r3.stdout + r3.stderr)
            self.assertIn("state=WAIT", r3.stdout)
            self.assertIn("reason=no_udc_controller", r3.stdout)
            self.assertIn("CD_STAGE_06_CONFIGFS_READY", r3.stdout)
            self.assertIn("CD_STAGE_07_UDC_DISCOVERED_FAIL reason=no_udc_controller", r3.stdout)

            # Case 4: UDC discovered, acm.gs0 mkdir fails -> FAILED
            (root / "sys" / "class" / "udc" / "78db000.usb").mkdir(parents=True)
            (root / "run" / "cyberdeck-diag.log").write_text("", encoding="utf-8")
            r4 = run_sh(f"""
set -eu
CYBERDECK_DIAG_SOURCE_ONLY=1
CYBERDECK_DIAG_ROOT_PREFIX='{rp}'
. '{self.init_posix}'
DEV_OK=1
RUN_OK=1
diag_is_char_dev() {{ [ "$1" = "${{DEV_KMSG}}" ]; }}
mkdir() {{
  case "$*" in
    *functions/acm.gs0*) return 1 ;;
  esac
  command mkdir "$@"
}}
diag_usb_cdc_setup && exit 1 || true
cat "${{USB_STATE_FILE}}"
cat "${{LOG_FILE}}"
""")
            self.assertEqual(r4.returncode, 0, r4.stdout + r4.stderr)
            self.assertIn("state=FAILED", r4.stdout)
            self.assertIn("reason=acm_function_unavailable", r4.stdout)
            self.assertIn("CD_STAGE_07_UDC_DISCOVERED udc=78db000.usb", r4.stdout)
            self.assertIn("CD_STAGE_08_GADGET_CONFIGURED_FAIL reason=acm_function_unavailable", r4.stdout)

            # Case 5: UDC bind fails -> WAIT
            (root / "run" / "cyberdeck-diag.log").write_text("", encoding="utf-8")
            r5 = run_sh(f"""
set -eu
CYBERDECK_DIAG_SOURCE_ONLY=1
CYBERDECK_DIAG_ROOT_PREFIX='{rp}'
. '{self.init_posix}'
DEV_OK=1
RUN_OK=1
diag_is_char_dev() {{ [ "$1" = "${{DEV_KMSG}}" ]; }}
timeout() {{ return 1; }}
diag_usb_cdc_setup && exit 1 || true
cat "${{USB_STATE_FILE}}"
cat "${{LOG_FILE}}"
""")
            self.assertEqual(r5.returncode, 0, r5.stdout + r5.stderr)
            self.assertIn("state=WAIT", r5.stdout)
            self.assertIn("reason=udc_bind_failed_78db000.usb", r5.stdout)
            self.assertIn("CD_STAGE_08_GADGET_CONFIGURED", r5.stdout)
            self.assertIn("CD_STAGE_09_GADGET_BOUND_FAIL reason=udc_bind_failed_78db000.usb", r5.stdout)

    def _prepare_mock_root(self, root: pathlib.Path, with_usb: bool, cmdline: str = "console=tty0") -> str:
        (root / "proc" / "sys" / "kernel" / "random").mkdir(parents=True)
        (root / "proc" / "bus" / "input").mkdir(parents=True)
        (root / "sys" / "kernel" / "debug" / "clk").mkdir(parents=True)
        (root / "sys" / "class" / "drm" / "card0-DSI-1").mkdir(parents=True)
        (root / "sys" / "class" / "graphics" / "fb0").mkdir(parents=True)
        (root / "sys" / "class" / "udc").mkdir(parents=True)
        (root / "dev").mkdir()
        (root / "run").mkdir()
        (root / "dev" / "kmsg").write_text("", encoding="utf-8")
        (root / "proc" / "sys" / "kernel" / "random" / "boot_id").write_text(
            "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee\n", encoding="utf-8"
        )
        (root / "proc" / "cmdline").write_text(cmdline + "\n", encoding="utf-8")
        (root / "proc" / "uptime").write_text("5.00 19.00\n", encoding="utf-8")
        (root / "proc" / "version").write_text("Linux version 6.12.0-tbx304l\n", encoding="utf-8")
        (root / "proc" / "meminfo").write_text(
            "MemTotal:        2048000 kB\nMemFree:          400000 kB\nMemAvailable:    1400000 kB\n",
            encoding="utf-8",
        )
        (root / "proc" / "cpuinfo").write_text("processor\t: 0\nprocessor\t: 1\n", encoding="utf-8")
        (root / "proc" / "bus" / "input" / "devices").write_text('N: Name="goodix-ts"\n', encoding="utf-8")
        (root / "sys" / "kernel" / "debug" / "clk" / "clk_summary").write_text("h\nc1\n", encoding="utf-8")
        (root / "sys" / "kernel" / "debug" / "devices_deferred").write_text("", encoding="utf-8")
        (root / "sys" / "class" / "drm" / "card0-DSI-1" / "status").write_text("connected\n", encoding="utf-8")
        (root / "sys" / "class" / "graphics" / "fb0" / "virtual_size").write_text("800,1280\n", encoding="utf-8")
        rp = posix_path(root)
        mounts = [
            f"proc {rp}/proc proc nodev,noexec,nosuid 0 0",
            f"devtmpfs {rp}/dev devtmpfs nosuid,noexec,mode=0755 0 0",
            f"sysfs {rp}/sys sysfs nodev,noexec,nosuid 0 0",
            f"tmpfs {rp}/run tmpfs nodev,noexec,nosuid,mode=0755,size=16m 0 0",
        ]
        if with_usb:
            (root / "sys" / "kernel" / "config" / "usb_gadget").mkdir(parents=True)
            (root / "sys" / "class" / "udc" / "78db000.usb").mkdir(parents=True)
            (root / "sys" / "class" / "udc" / "78db000.usb" / "state").write_text("configured\n", encoding="utf-8")
            mounts.append(f"configfs {rp}/sys/kernel/config configfs nodev,noexec,nosuid 0 0")
        (root / "proc" / "mounts").write_text("\n".join(mounts) + "\n", encoding="utf-8")
        return rp

    def test_all_ten_stage_markers_in_order_and_default_300s_schedule(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = pathlib.Path(td)
            rp = self._prepare_mock_root(root, with_usb=True)
            script = f"""
set -eu
CYBERDECK_DIAG_SOURCE_ONLY=1
CYBERDECK_DIAG_ROOT_PREFIX='{rp}'
CYBERDECK_BUILD_ID='p13e-b01'
. '{self.init_posix}'
diag_is_char_dev() {{ [ "$1" = "${{DEV_KMSG}}" ] || [ "$1" = "${{DEV_NULL}}" ]; }}
diag_setup_console() {{ CONSOLE_OK=1; return 0; }}
diag_usb_worker() {{
  diag_usb_cdc_setup || true
  exit 0
}}
# Replace only sleep so the full 300s schedule executes instantaneously, and let worker finish before shutdown.
sleep() {{ :; }}
main
"""
            r = run_sh(script)
            self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
            log_text = (root / "run" / "cyberdeck-diag.log").read_text(encoding="utf-8")
            kmsg_text = (root / "dev" / "kmsg").read_text(encoding="utf-8")

            # Early & runtime stages strictly in chronological order on BOTH log and kmsg
            core_order = [
                "CD_STAGE_01_INIT_ENTERED",
                "CD_STAGE_02_PROC_MOUNTED",
                "CD_STAGE_03_DEVTMPFS_READY",
                "CD_STAGE_04_SYSFS_READY",
                "CD_STAGE_05_CONSOLE_READY",
                "CD_STAGE_10_RUNTIME_READY",
            ]
            for sink_name, text in (("log", log_text), ("kmsg", kmsg_text)):
                positions = [text.find(marker) for marker in core_order]
                for marker, pos in zip(core_order, positions):
                    self.assertGreaterEqual(pos, 0, f"Missing {marker} in {sink_name}")
                self.assertEqual(positions, sorted(positions), f"Out-of-order stages in {sink_name}: {positions}")

            # USB stages 06..09 also emitted and recorded in state
            for marker in (
                "CD_STAGE_06_CONFIGFS_READY",
                "CD_STAGE_07_UDC_DISCOVERED",
                "CD_STAGE_08_GADGET_CONFIGURED",
                "CD_STAGE_09_GADGET_BOUND",
            ):
                self.assertIn(marker, log_text)
                self.assertIn(marker, kmsg_text)

            # Exact 300s monotonic heartbeat schedule: 1 5 10 15 30 60 120 180 240 300
            expected_marks = [1, 5, 10, 15, 30, 60, 120, 180, 240, 300]
            for idx, mark in enumerate(expected_marks, start=1):
                self.assertIn(f"HEARTBEAT t={mark}s hb_count={idx} build_id=p13e-b01 boot_id=aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee", log_text)

            self.assertIn("FINAL_SUMMARY build_id=p13e-b01 boot_id=aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee timeout_s=300 elapsed_s=300 hb_count=10", log_text)
            self.assertIn("CD_DIAG_SHUTDOWN build_id=p13e-b01 boot_id=aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee", log_text)
            self.assertIn("SAFE_HALT reason=diagnostic_complete", log_text)

    def test_nonblocking_usb_worker_heartbeats_continue_on_usb_failure(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = pathlib.Path(td)
            rp = self._prepare_mock_root(root, with_usb=False, cmdline="cyberdeck.diag_timeout=15")
            script = f"""
set -eu
CYBERDECK_DIAG_SOURCE_ONLY=1
CYBERDECK_DIAG_ROOT_PREFIX='{rp}'
. '{self.init_posix}'
diag_is_char_dev() {{ [ "$1" = "${{DEV_KMSG}}" ] || [ "$1" = "${{DEV_NULL}}" ]; }}
diag_setup_console() {{ CONSOLE_OK=1; return 0; }}
diag_usb_worker() {{
  diag_usb_cdc_setup || true
  exit 0
}}
sleep() {{ command sleep 0.05; }}
main
"""
            r = run_sh(script)
            self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
            log_text = (root / "run" / "cyberdeck-diag.log").read_text(encoding="utf-8")
            self.assertIn("CD_STAGE_06_CONFIGFS_READY_FAIL reason=configfs_dir_missing", log_text)
            self.assertIn("CD_STAGE_10_RUNTIME_READY", log_text)
            self.assertIn("HEARTBEAT t=15s hb_count=4", log_text)
            self.assertIn("reason=configfs_dir_missing", log_text)
            self.assertIn("CD_DIAG_SHUTDOWN", log_text)

    def test_required_applets_covers_mv_rm_and_no_extra_tools(self) -> None:
        m = re.search(r'^REQUIRED_APPLETS="([^"]+)"', self.text, re.MULTILINE)
        self.assertIsNotNone(m)
        applets = set(m.group(1).split())
        self.assertIn("mv", applets)
        self.assertIn("rm", applets)
        code = "\n".join(ln for ln in self.lines if not ln.lstrip().startswith("#"))
        for bad_tool in ("touch", "mktemp", "date", "stat", "pgrep", "pkill", "tee", "seq", "logger"):
            self.assertIsNone(
                re.search(rf"(?<![A-Za-z0-9_.-]){bad_tool}\s", code),
                f"Unlisted external utility referenced: {bad_tool}",
            )

    def test_no_premature_dev_null_in_stage_helpers(self) -> None:
        for fn_name in ("diag_emit_stage", "diag_flush_early_buffers", "diag_init_boot_id", "diag_write_usb_state"):
            m = re.search(rf"^{fn_name}\(\)\s*\{{(.*?)^\}}", self.text, re.MULTILINE | re.DOTALL)
            self.assertIsNotNone(m, f"Function {fn_name} not found")
            body = m.group(1)
            # Every /dev/null reference must appear strictly inside a DEV_OK=1 guarded branch
            if "/dev/null" in body:
                self.assertIn('if [ "${DEV_OK}" -eq 1 ]', body, f"Unguarded /dev/null in {fn_name}")

    def test_runtime_ready_and_t0_heartbeat_before_hw_probes_and_usb(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = pathlib.Path(td)
            rp = self._prepare_mock_root(root, with_usb=True, cmdline="cyberdeck.diag_timeout=15")
            script = f"""
set -eu
CYBERDECK_DIAG_SOURCE_ONLY=1
CYBERDECK_DIAG_ROOT_PREFIX='{rp}'
CYBERDECK_BUILD_ID='p13e-b02'
. '{self.init_posix}'
diag_is_char_dev() {{ [ "$1" = "${{DEV_KMSG}}" ] || [ "$1" = "${{DEV_NULL}}" ]; }}
diag_setup_console() {{ CONSOLE_OK=1; return 0; }}
diag_hw_probes_worker() {{
  diag_emit "MARKER_HW_PROBES_STARTED"
  exit 0
}}
diag_usb_worker() {{
  diag_emit "MARKER_USB_WORKER_STARTED"
  exit 0
}}
sleep() {{ command sleep 0.05; }}
main
"""
            r = run_sh(script)
            self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
            log_text = (root / "run" / "cyberdeck-diag.log").read_text(encoding="utf-8")
            kmsg_text = (root / "dev" / "kmsg").read_text(encoding="utf-8")

            for sink_name, text in (("log", log_text), ("kmsg", kmsg_text)):
                pos_ready = text.find("CD_STAGE_10_RUNTIME_READY")
                pos_t0 = text.find("HEARTBEAT t=0s hb_count=0 build_id=p13e-b02")
                pos_probes = text.find("MARKER_HW_PROBES_STARTED")
                pos_usb = text.find("MARKER_USB_WORKER_STARTED")
                self.assertGreaterEqual(pos_ready, 0, f"Missing CD_STAGE_10_RUNTIME_READY in {sink_name}")
                self.assertGreaterEqual(pos_t0, 0, f"Missing t=0s heartbeat in {sink_name}")
                self.assertGreaterEqual(pos_probes, 0, f"Missing hw probes marker in {sink_name}")
                self.assertGreaterEqual(pos_usb, 0, f"Missing usb worker marker in {sink_name}")
                self.assertLess(pos_ready, pos_t0, f"t=0s heartbeat must follow CD_STAGE_10_RUNTIME_READY in {sink_name}")
                self.assertLess(pos_t0, pos_probes, f"t=0s heartbeat must precede hw probes in {sink_name}")
                self.assertLess(pos_t0, pos_usb, f"t=0s heartbeat must precede usb worker in {sink_name}")

    def test_snapshot_worker_busy_emits_busy_or_dstate_without_blocking(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = pathlib.Path(td)
            (root / "proc").mkdir()
            (root / "run").mkdir()
            (root / "dev").mkdir()
            (root / "dev" / "kmsg").write_text("", encoding="utf-8")
            (root / "proc" / "uptime").write_text("12.00 40.00\n", encoding="utf-8")
            (root / "run" / "hw-snapshot.state").write_text("line=hb_fb: fb0 virtual_size=800,1280\n", encoding="utf-8")
            rp = posix_path(root)
            script = f"""
set -eu
CYBERDECK_DIAG_SOURCE_ONLY=1
CYBERDECK_DIAG_ROOT_PREFIX='{rp}'
. '{self.init_posix}'
DEV_OK=1
RUN_OK=1
diag_is_char_dev() {{ [ "$1" = "${{DEV_KMSG}}" ]; }}
SPAWN_COUNT_FILE="${{RUN_DIR}}/spawn.count"
: > "${{SPAWN_COUNT_FILE}}"
diag_collect_hw_snapshot_to_file() {{
  printf 'x\n' >> "${{SPAWN_COUNT_FILE}}"
  command sleep 5
}}
diag_spawn_hw_snapshot_worker
FIRST_PID="${{HW_SNAPSHOT_PID}}"
# Second call while first worker is still alive must NOT block or spawn another worker.
diag_spawn_hw_snapshot_worker
[ "${{HW_SNAPSHOT_PID}}" = "${{FIRST_PID}}" ]
diag_log_heartbeat_pure_proc 15 1
COUNT="$(wc -l < "${{SPAWN_COUNT_FILE}}")"
[ "${{COUNT}}" -eq 1 ]
diag_stop_bg_pid_nowait "hw_snapshot_worker" "${{HW_SNAPSHOT_PID}}" 1
cat "${{LOG_FILE}}"
"""
            r = run_sh(script)
            self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
            self.assertIn("hw_snapshot=BUSY_OR_DSTATE pid=", r.stdout)
            self.assertIn("HEARTBEAT t=15s hb_count=1", r.stdout)
            self.assertIn("hb_fb: fb0 virtual_size=800,1280", r.stdout)

    def test_usb_teardown_is_async_bounded_nowait(self) -> None:
        m = re.search(r"^diag_usb_cdc_teardown\(\)\s*\{(.*?)^\}", self.text, re.MULTILINE | re.DOTALL)
        self.assertIsNotNone(m)
        body = "\n".join(ln for ln in m.group(1).splitlines() if not ln.lstrip().startswith("#"))
        self.assertNotIn("timeout -k 1 2", body)
        self.assertNotRegex(body, r"\bwait\s")
        self.assertIn("diag_wait_bg_pid_bounded_nowait", body)
        self.assertIn("&", body)

        m_wait = re.search(r"^diag_wait_bg_pid_bounded_nowait\(\)\s*\{(.*?)^\}", self.text, re.MULTILINE | re.DOTALL)
        self.assertIsNotNone(m_wait)
        wait_body = "\n".join(ln for ln in m_wait.group(1).splitlines() if not ln.lstrip().startswith("#"))
        self.assertNotRegex(wait_body, r"\bwait\s")
        self.assertIn("KILL_SENT_NO_WAIT", wait_body)

        with tempfile.TemporaryDirectory() as td:
            root = pathlib.Path(td)
            (root / "run").mkdir()
            (root / "dev").mkdir()
            (root / "dev" / "kmsg").write_text("", encoding="utf-8")
            gadget = root / "sys" / "kernel" / "config" / "usb_gadget" / "cyberdeck_diag"
            gadget.mkdir(parents=True)
            udc_file = gadget / "UDC"
            udc_file.write_text("78db000.usb\n", encoding="utf-8")
            (root / "run" / "usb-diag.state").write_text(
                "state=ACTIVE\nreason=active\nudc=78db000.usb\ngadget_state=configured\nstages=09_OK\nattempts=1\n",
                encoding="utf-8",
            )
            rp = posix_path(root)
            script = f"""
set -eu
CYBERDECK_DIAG_SOURCE_ONLY=1
CYBERDECK_DIAG_ROOT_PREFIX='{rp}'
. '{self.init_posix}'
DEV_OK=1
RUN_OK=1
diag_is_char_dev() {{ [ "$1" = "${{DEV_KMSG}}" ]; }}
diag_usb_cdc_teardown
cat "${{LOG_FILE}}"
printf 'UDC_AFTER=[%s]\\n' "$(cat "${{USB_GADGET_DIR}}/UDC")"
# Also prove diag_wait_bg_pid_bounded_nowait does not hang on a long-lived child
command sleep 10 &
STUCK_PID=$!
diag_wait_bg_pid_bounded_nowait "stuck_unbind" "${{STUCK_PID}}" 1
cat "${{LOG_FILE}}"
"""
            r = run_sh(script)
            self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
            self.assertIn("usb_diag: UNBOUND", r.stdout)
            self.assertIn("UDC_AFTER=[]", r.stdout)
            self.assertIn("stuck_unbind: KILL_SENT_NO_WAIT", r.stdout)

    def test_p13e_b03_build_id_and_marker_contracts(self) -> None:
        self.assertIn('BUILD_ID="${CYBERDECK_BUILD_ID:-p13e-b03}"', self.text)
        for marker in (
            "CD_RUNTIME_300S_PASS",
            "CD_RUNTIME_HOLD_BEGIN",
            "CD_RUNTIME_HOLD_END",
            "CD_SHUTDOWN_REQUESTED",
            "CYBERDECK_SERIAL_ALIVE\\r\\nBUILD_ID=%s\\r\\nUPTIME=%s",
            "CYBERDECK_RUNTIME_HOLD_SECONDS:-20",
        ):
            self.assertIn(marker, self.text)
        # Marker order in main: runtime pass -> hold -> shutdown requested -> bounded shutdown.
        pos_pass = self.text.find('diag_emit "CD_RUNTIME_300S_PASS')
        pos_hb = self.text.find('diag_emit "CD_RUNTIME_HOLD_BEGIN')
        pos_he = self.text.find('diag_emit "CD_RUNTIME_HOLD_END')
        pos_sr = self.text.find('diag_emit "CD_SHUTDOWN_REQUESTED')
        pos_ab = self.text.find('diag_async_bounded_shutdown "diagnostic_complete"')
        self.assertTrue(0 < pos_pass < pos_hb < pos_he < pos_sr < pos_ab)
        # Monolithic diag_spawn_hw_snapshot_worker must NOT be called inside main().
        m_main = re.search(r"^main\(\)\s*\{(.*?)^\}", self.text, re.MULTILINE | re.DOTALL)
        self.assertIsNotNone(m_main)
        main_code = "\n".join(ln for ln in m_main.group(1).splitlines() if not ln.lstrip().startswith("#"))
        self.assertNotIn("diag_spawn_hw_snapshot_worker", main_code)
        # Serial transmission is optional: beacon failures are trapped/ignored.
        self.assertIn("diag_serial_beacon_emit_once || true", self.text)

    def test_p13e_b03_serial_beacon_state_and_late_attach_retry(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = pathlib.Path(td)
            (root / "proc").mkdir()
            (root / "run").mkdir()
            (root / "dev").mkdir()
            (root / "proc" / "uptime").write_text("42.00 80.00\n", encoding="utf-8")
            (root / "run" / "usb-diag.state").write_text(
                "state=ACTIVE\nreason=active\nudc=ci_hdrc.0\ngadget_state=not attached\nstages=09_OK\nattempts=1\n",
                encoding="utf-8",
            )
            (root / "run" / "cyberdeck-diag.log").write_bytes(b"LOG_LINE_1\nLOG_LINE_2\n")
            rp = posix_path(root)
            script = f"""
set -eu
CYBERDECK_DIAG_SOURCE_ONLY=1
CYBERDECK_DIAG_ROOT_PREFIX='{rp}'
. '{self.init_posix}'
DEV_OK=1
RUN_OK=1
diag_is_char_dev() {{ [ "$1" = "${{DEV_TTYGS0}}" ] && [ -f "${{DEV_TTYGS0}}" ]; }}
# Late attachment 1: no ttyGS0 node yet.
diag_serial_beacon_emit_once && exit 1 || true
cat "${{SERIAL_BEACON_STATE_FILE}}"
printf 'SEP1\\n'
# Late attachment 2: ttyGS0 appears, but UDC not configured yet.
: > "${{DEV_TTYGS0}}"
diag_serial_beacon_emit_once && exit 1 || true
cat "${{SERIAL_BEACON_STATE_FILE}}"
printf 'SEP2\\n'
# Now UDC is configured: persistent FD 3 opens, writes 3-line CRLF beacon + bounded incremental chunk.
printf 'state=ACTIVE\\nreason=active\\nudc=ci_hdrc.0\\ngadget_state=configured\\nstages=09_OK\\nattempts=1\\n' > "${{USB_STATE_FILE}}"
diag_serial_beacon_emit_once
[ "${{SERIAL_BEACON_FD_OPEN}}" -eq 1 ]
cat "${{SERIAL_BEACON_STATE_FILE}}"
# Second tick reuses persistent FD 3 and does not re-send already-sent log bytes.
printf 'SEP3\\n'
diag_serial_beacon_emit_once
[ "${{SERIAL_BEACON_FD_OPEN}}" -eq 1 ]
cat "${{SERIAL_BEACON_STATE_FILE}}"
diag_serial_close_fd
"""
            r = run_sh(script)
            self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
            self.assertIn("writer_state=WAITING_TTY", r.stdout)
            self.assertIn("tty_present=0", r.stdout)
            self.assertIn("reason=ttygs0_missing", r.stdout)
            self.assertIn("writer_state=WAIT_UDC", r.stdout)
            self.assertIn("reason=udc_not_configured", r.stdout)
            self.assertIn("writer_state=ACTIVE", r.stdout)
            self.assertIn("tty_present=1", r.stdout)
            self.assertIn("tty_mode=", r.stdout)
            self.assertIn("writes_ok=2", r.stdout)
            self.assertIn("last_ok_uptime=42", r.stdout)
            self.assertIn("sent_bytes=22", r.stdout)
            self.assertIn("reason=ok", r.stdout)
            tty_bytes = (root / "dev" / "ttyGS0").read_bytes()
            self.assertIn(b"CYBERDECK_SERIAL_ALIVE\r\nBUILD_ID=p13e-b03\r\nUPTIME=42\r\n", tty_bytes)
            self.assertNotIn(b"\r\r\n", tty_bytes)
            self.assertEqual(tty_bytes.count(b"LOG_LINE_1\n"), 1)

    def test_p13e_b03_serial_beacon_captures_stderr_and_timeout(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = pathlib.Path(td)
            (root / "proc").mkdir()
            (root / "run").mkdir()
            (root / "dev").mkdir()
            (root / "proc" / "uptime").write_text("15.00 30.00\n", encoding="utf-8")
            (root / "dev" / "ttyGS0").write_text("", encoding="utf-8")
            (root / "run" / "usb-diag.state").write_text(
                "state=ACTIVE\nreason=active\nudc=ci_hdrc.0\ngadget_state=configured\nstages=09_OK\nattempts=1\n",
                encoding="utf-8",
            )
            rp = posix_path(root)
            script = f"""
set -eu
CYBERDECK_DIAG_SOURCE_ONLY=1
CYBERDECK_DIAG_ROOT_PREFIX='{rp}'
. '{self.init_posix}'
DEV_OK=1
RUN_OK=1
diag_is_char_dev() {{ [ "$1" = "${{DEV_TTYGS0}}" ]; }}
timeout() {{
  printf 'permission_denied_test\\n' >&2
  return 1
}}
diag_serial_beacon_emit_once && exit 1 || true
cat "${{SERIAL_BEACON_STATE_FILE}}"
printf 'SEP\\n'
timeout() {{ return 124; }}
diag_serial_beacon_emit_once && exit 1 || true
cat "${{SERIAL_BEACON_STATE_FILE}}"
"""
            r = run_sh(script)
            self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
            self.assertIn("reason=write_error:permission_denied_test", r.stdout)
            self.assertIn("reason=open_or_write_timeout", r.stdout)
            self.assertIn("writes_fail=2", r.stdout)

    def test_p13e_b03_per_probe_isolation_tracks_blocked_probe(self) -> None:
        for name in ("clk_summary", "devices_deferred", "udc", "drm", "fb", "input"):
            self.assertIn(name, self.text)
        for field in (
            "name=", "start_time=", "elapsed_time=", "state=",
            "pid=", "wchan=", "proc_state=", "summary=", "reason=",
        ):
            self.assertIn(field, self.text)
        with tempfile.TemporaryDirectory() as td:
            root = pathlib.Path(td)
            (root / "proc").mkdir()
            (root / "run" / "probes").mkdir(parents=True)
            (root / "dev").mkdir()
            (root / "proc" / "uptime").write_text("30.00 50.00\n", encoding="utf-8")
            rp = posix_path(root)
            script = f"""
set -eu
CYBERDECK_DIAG_SOURCE_ONLY=1
CYBERDECK_DIAG_ROOT_PREFIX='{rp}'
. '{self.init_posix}'
DEV_OK=1
RUN_OK=1
diag_is_char_dev() {{ return 1; }}
# Use this shell PID with a synthetic /proc entry showing D-state wchan and spaces in (comm).
FAKE_PID=$$
mkdir -p "${{PROC_DIR}}/${{FAKE_PID}}"
printf 'sysfs_read\\n' > "${{PROC_DIR}}/${{FAKE_PID}}/wchan"
printf '%s (fb worker test) D 1 2 3\\n' "${{FAKE_PID}}" > "${{PROC_DIR}}/${{FAKE_PID}}/stat"
CONSOLE_OK=1
diag_probe_set_tracking fb "${{FAKE_PID}}" 10
diag_refresh_probe_states
cat "${{PROBE_STATE_DIR}}/fb.state"
printf 'SEP\\n'
diag_emit_probe_summary
"""
            r = run_sh(script)
            self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
            self.assertIn("name=fb", r.stdout)
            self.assertIn("start_time=10", r.stdout)
            self.assertIn("elapsed_time=20", r.stdout)
            self.assertIn("state=BLOCKED", r.stdout)
            self.assertIn("wchan=sysfs_read", r.stdout)
            self.assertIn("proc_state=D", r.stdout)
            self.assertIn("reason=d_state_wchan_sysfs_read", r.stdout)
            self.assertIn("probe_state name=fb", r.stdout)

    def test_p13e_b03_completed_probe_freezes_elapsed_time_and_safe_halt_cleans_up(self) -> None:
        m_halt = re.search(r"^diag_safe_halt\(\)\s*\{(.*?)^\}", self.text, re.MULTILINE | re.DOTALL)
        self.assertIsNotNone(m_halt)
        halt_body = m_halt.group(1)
        self.assertIn("diag_stop_serial_beacon", halt_body)
        self.assertIn("PROBE_NAMES", halt_body)

        with tempfile.TemporaryDirectory() as td:
            root = pathlib.Path(td)
            (root / "proc").mkdir()
            (root / "run" / "probes").mkdir(parents=True)
            (root / "dev").mkdir()
            (root / "proc" / "uptime").write_text("12.00 20.00\n", encoding="utf-8")
            (root / "run" / "probes" / "udc.done").write_text(
                "status=DONE\nreason=pre_usb_bind\nsummary=NONE_PRE_BIND\ndone_time=11\n",
                encoding="utf-8",
            )
            rp = posix_path(root)
            script = f"""
set -eu
CYBERDECK_DIAG_SOURCE_ONLY=1
CYBERDECK_DIAG_ROOT_PREFIX='{rp}'
. '{self.init_posix}'
DEV_OK=1
RUN_OK=1
diag_is_char_dev() {{ return 1; }}
diag_probe_set_tracking udc 999999 10
diag_refresh_probe_states
cat "${{PROBE_STATE_DIR}}/udc.state"
printf 'SEP\\n'
# Advance uptime to 300s; elapsed_time MUST stay frozen at 1.
printf '300.00 600.00\\n' > "${{PROC_DIR}}/uptime"
diag_refresh_probe_states
cat "${{PROBE_STATE_DIR}}/udc.state"
"""
            r = run_sh(script)
            self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
            parts = r.stdout.split("SEP")
            self.assertEqual(len(parts), 2)
            for p in parts:
                self.assertIn("elapsed_time=1", p)
                self.assertIn("state=DONE", p)
                self.assertIn("summary=NONE_PRE_BIND", p)
                self.assertIn("reason=pre_usb_bind", p)

    def test_p13e_b03_single_slot_probe_no_unlimited_spawns(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = pathlib.Path(td)
            (root / "proc").mkdir()
            (root / "run").mkdir()
            (root / "dev").mkdir()
            (root / "dev" / "kmsg").write_text("", encoding="utf-8")
            (root / "proc" / "uptime").write_text("20.00 40.00\n", encoding="utf-8")
            rp = posix_path(root)
            script = f"""
set -eu
CYBERDECK_DIAG_SOURCE_ONLY=1
CYBERDECK_DIAG_ROOT_PREFIX='{rp}'
. '{self.init_posix}'
DEV_OK=1
RUN_OK=1
diag_is_char_dev() {{ return 1; }}
SPAWN_FILE="${{RUN_DIR}}/spawn.count"
: > "${{SPAWN_FILE}}"
diag_probe_emit_isolated() {{
  printf 'spawn:%s\\n' "$1" >> "${{SPAWN_FILE}}"
  exit 0
}}
diag_spawn_probe fb
diag_spawn_probe fb
diag_spawn_probe fb
sleep 0.2
diag_refresh_probe_states
cat "${{SPAWN_FILE}}"
printf 'SEP\\n'
cat "${{LOG_FILE}}"
"""
            r = run_sh(script)
            self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
            spawns = [ln for ln in r.stdout.splitlines() if ln == "spawn:fb"]
            self.assertEqual(len(spawns), 1, r.stdout)
            self.assertIn("probe_fb=SINGLE_SLOT_ALREADY_STARTED", r.stdout)
            self.assertIn("name=fb", (root / "run" / "probes" / "fb.state").read_text(encoding="utf-8"))

    def test_p13e_b03_final_markers_order_and_hold_in_main(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = pathlib.Path(td)
            rp = self._prepare_mock_root(root, with_usb=False, cmdline="cyberdeck.diag_timeout=15")
            (root / "run" / "probes").mkdir(parents=True)
            (root / "run" / "probes" / "clk_summary.state").write_text(
                "name=clk_summary\nstart_time=1\nelapsed_time=1\nstate=DONE\npid=99\nwchan=-\nproc_state=-\nreason=ok\n",
                encoding="utf-8",
            )
            script = f"""
set -eu
CYBERDECK_DIAG_SOURCE_ONLY=1
CYBERDECK_DIAG_ROOT_PREFIX='{rp}'
CYBERDECK_RUNTIME_HOLD_SECONDS=0
. '{self.init_posix}'
diag_is_char_dev() {{ [ "$1" = "${{DEV_KMSG}}" ] || [ "$1" = "${{DEV_NULL}}" ]; }}
diag_setup_console() {{ CONSOLE_OK=1; return 0; }}
diag_usb_worker() {{ exit 0; }}
diag_spawn_probe() {{ :; }}
diag_serial_beacon_worker() {{ exit 0; }}
sleep() {{ command sleep 0.01; }}
main
"""
            r = run_sh(script)
            self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
            log_text = (root / "run" / "cyberdeck-diag.log").read_text(encoding="utf-8")
            order = [
                "CD_RUNTIME_PASS build_id=p13e-b03",
                "CD_RUNTIME_HOLD_BEGIN hold_s=0",
                "CD_RUNTIME_HOLD_END build_id=p13e-b03",
                "CD_SHUTDOWN_REQUESTED build_id=p13e-b03",
                "SAFE_HALT reason=diagnostic_complete",
            ]
            positions = [log_text.find(m) for m in order]
            for m, p in zip(order, positions):
                self.assertGreaterEqual(p, 0, f"Missing {m}")
            self.assertEqual(positions, sorted(positions), positions)
            self.assertIn("hb_serial_beacon: writer_state=", log_text)
            self.assertIn("probe_state name=clk_summary", log_text)


if __name__ == "__main__":
    unittest.main()
