#!/usr/bin/env python3
"""Unit tests for CyberDeck OS Phase 02 artifact verification and Linux templates.

NOTE: These tests run against synthetic temp-directory fixtures ONLY. They do
NOT build a Debian 13 rootfs, execute e2fsck/file on Linux, or boot QEMU.

The verifier logic tested here is extracted directly from
`scripts/linux/verify-artifacts.sh` (between BEGIN/END markers) so there is zero
drift between the shell wrapper and this test suite. When Git Bash is installed
(never WSL system32\\bash.exe), CLI tests also invoke `verify-artifacts.sh`.
"""

from __future__ import annotations

import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import types
import unittest

REPO_ROOT = Path(__file__).resolve().parents[2]
SOURCES_LOCK = REPO_ROOT / "config" / "sources.lock.json"
COMMON_SH = REPO_ROOT / "scripts" / "linux" / "common.sh"
VERIFY_SH = REPO_ROOT / "scripts" / "linux" / "verify-artifacts.sh"
BUILD_SH = REPO_ROOT / "scripts" / "linux" / "build-virtual.sh"
QEMU_SMOKE_PY = REPO_ROOT / "scripts" / "ci" / "qemu_smoke.py"
SMOKE_SH = REPO_ROOT / "distro" / "init" / "cyberdeck-smoke-test.sh"
SMOKE_SERVICE = REPO_ROOT / "distro" / "init" / "cyberdeck-smoke-test.service"
DEV_LOGIN_SH = REPO_ROOT / "distro" / "init" / "cyberdeck-dev-login.sh"
DEV_LOGIN_SERVICE = REPO_ROOT / "distro" / "init" / "cyberdeck-dev-login.service"
PHASE04_SMOKE_SH = REPO_ROOT / "distro" / "init" / "cyberdeck-phase04-smoke.sh"
PHASE04_SMOKE_SERVICE = REPO_ROOT / "distro" / "init" / "cyberdeck-phase04-smoke.service"
PHASE05_SMOKE_SH = REPO_ROOT / "distro" / "init" / "cyberdeck-phase05-smoke.sh"
PHASE05_SMOKE_SERVICE = REPO_ROOT / "distro" / "init" / "cyberdeck-phase05-smoke.service"
SESSION_PROFILE_SH = REPO_ROOT / "distro" / "overlay" / "etc" / "profile.d" / "cyberdeck-session.sh"
SESSION_LAUNCHER = REPO_ROOT / "distro" / "overlay" / "usr" / "local" / "bin" / "cyberdeck-session"
FSTAB = REPO_ROOT / "distro" / "overlay" / "etc" / "fstab"
DAEMON_SERVICE = REPO_ROOT / "distro" / "packages" / "cyberdeck-daemon.service"
OVERLAY_DIR = REPO_ROOT / "distro" / "overlay"
INIT_DIR = REPO_ROOT / "distro" / "init"

BEGIN_MARKER = "# --- BEGIN CYBERDECK VERIFY PYTHON ---"
END_MARKER = "# --- END CYBERDECK VERIFY PYTHON ---"

GIT_BASH_CANDIDATES = (
    Path(r"C:\Program Files\Git\bin\bash.exe"),
    Path(r"C:\Program Files\Git\usr\bin\bash.exe"),
)

FAKE_COMMIT = "abcdef123456"
FAKE_LOCK_SHA = hashlib.sha256(b"synthetic-lock-fixture-not-real").hexdigest()
PAYLOAD_NAMES = (
    "kernel",
    "initramfs",
    "rootfs.ext4",
    "package-manifest.txt",
    "build.log",
    "boot-instructions.md",
)


def _find_non_wsl_bash() -> str | None:
    if os.name == "nt":
        for candidate in GIT_BASH_CANDIDATES:
            if candidate.is_file():
                return str(candidate)
        return None
    found = shutil.which("bash")
    return found


def _load_embedded_verifier() -> types.ModuleType:
    text = VERIFY_SH.read_text(encoding="utf-8")
    start = text.index(BEGIN_MARKER)
    end = text.index(END_MARKER)
    source = text[start:end]
    module = types.ModuleType("cyberdeck_verify_embedded")
    exec(compile(source, str(VERIFY_SH), "exec"), module.__dict__)
    return module


def _sha256_bytes(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def _create_synthetic_bundle(target_dir: Path, *, include_vm_serial: bool = False) -> dict:
    """Create a synthetic artifact bundle strictly for unit tests (not a real OS image)."""
    payloads: dict[str, bytes] = {
        "kernel": b"FAKE-KERNEL-FIXTURE-UNIT-TEST-ONLY\n",
        "initramfs": b"FAKE-INITRAMFS-FIXTURE-UNIT-TEST-ONLY\n",
        "rootfs.ext4": b"FAKE-ROOTFS-FIXTURE-UNIT-TEST-ONLY\n",
        "package-manifest.txt": b"systemd-sysv\t0.0-test\tamd64\t1\tii \n",
        "build.log": b"[2026-12-21T00:00:00Z] SYNTHETIC UNIT TEST FIXTURE\n",
        "boot-instructions.md": (
            "# Synthetic Fixture\n\n"
            "This is a QEMU direct-kernel-boot bundle, not a standalone bootable ISO.\n"
        ).encode("utf-8"),
    }

    files_meta = []
    sums_lines = []
    for name in PAYLOAD_NAMES:
        data = payloads[name]
        (target_dir / name).write_bytes(data)
        digest = _sha256_bytes(data)
        files_meta.append({"name": name, "size_bytes": len(data), "sha256": digest})
        sums_lines.append(f"{digest}  {name}")

    manifest = {
        "schema_version": 1,
        "target": "virtual-x86_64",
        "architecture": "x86_64",
        "boot_method": "qemu-direct-linux",
        "standalone_iso": False,
        "build_id": "virtual-x86_64-20261221T000000Z-abcdef123456",
        "profile": "console",
        "source_commit": FAKE_COMMIT,
        "built_at_utc": "2026-12-21T00:00:00Z",
        "distribution": "debian",
        "debian_release": "13",
        "suite": "trixie",
        "debian_arch": "amd64",
        "source_lock_sha256": FAKE_LOCK_SHA,
        "kernel_version": "6.12.10-amd64",
        "files": files_meta,
        "verification": {
            "build": "PASS",
            "vm_boot": "NOT_STARTED",
            "hardware_boot": "NOT_APPLICABLE",
        },
    }

    manifest_bytes = (json.dumps(manifest, indent=2) + "\n").encode("utf-8")
    (target_dir / "manifest.json").write_bytes(manifest_bytes)
    sums_lines.append(f"{_sha256_bytes(manifest_bytes)}  manifest.json")
    sums_text = "\n".join(sorted(sums_lines, key=lambda s: s.split("  ", 1)[1])) + "\n"
    (target_dir / "SHA256SUMS").write_bytes(sums_text.encode("utf-8"))

    if include_vm_serial:
        (target_dir / "vm-serial.log").write_bytes(b"SYNTHETIC SERIAL LOG FIXTURE\n")

    return manifest


def _rewrite_manifest_and_sums(target_dir: Path, manifest: dict) -> None:
    manifest_bytes = (json.dumps(manifest, indent=2) + "\n").encode("utf-8")
    (target_dir / "manifest.json").write_bytes(manifest_bytes)
    sums_lines = []
    for name in sorted(PAYLOAD_NAMES + ("manifest.json",)):
        digest = _sha256_bytes((target_dir / name).read_bytes())
        sums_lines.append(f"{digest}  {name}")
    (target_dir / "SHA256SUMS").write_bytes(("\n".join(sums_lines) + "\n").encode("utf-8"))


VERIFIER = _load_embedded_verifier()
NON_WSL_BASH = _find_non_wsl_bash()


class TestEmbeddedVerifier(unittest.TestCase):
    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory(prefix="cyberdeck-verify-test-")
        self.bundle = Path(self._tmp.name)

    def tearDown(self) -> None:
        self._tmp.cleanup()

    def test_valid_bundle_passes(self) -> None:
        manifest = _create_synthetic_bundle(self.bundle)
        result = VERIFIER.verify_bundle(self.bundle)
        self.assertEqual(result["target"], "virtual-x86_64")
        self.assertEqual(result["architecture"], "x86_64")
        self.assertEqual(result["debian_arch"], "amd64")
        self.assertEqual(result["build_id"], manifest["build_id"])
        self.assertEqual(result["verification"]["vm_boot"], "NOT_STARTED")
        self.assertEqual(result["verification"]["hardware_boot"], "NOT_APPLICABLE")

    def test_valid_bundle_with_optional_vm_serial_passes(self) -> None:
        _create_synthetic_bundle(self.bundle, include_vm_serial=True)
        result = VERIFIER.verify_bundle(self.bundle)
        self.assertIn("vm-serial.log", result["files_verified"])

    def test_valid_bundle_profiles_console_desktop_and_omitted(self) -> None:
        for profile in ("console", "desktop", None):
            with self.subTest(profile=profile):
                with tempfile.TemporaryDirectory() as tmp:
                    d = Path(tmp)
                    manifest = _create_synthetic_bundle(d)
                    if profile is None:
                        manifest.pop("profile", None)
                    else:
                        manifest["profile"] = profile
                    _rewrite_manifest_and_sums(d, manifest)
                    result = VERIFIER.verify_bundle(d)
                    self.assertEqual(result["target"], "virtual-x86_64")

    def test_cross_check_with_qemu_smoke_verifier_if_present(self) -> None:
        qemu_smoke_path = REPO_ROOT / "scripts" / "ci" / "qemu_smoke.py"
        if not qemu_smoke_path.is_file():
            self.skipTest("scripts/ci/qemu_smoke.py not present")
        _create_synthetic_bundle(self.bundle)
        sys.path.insert(0, str(qemu_smoke_path.parent))
        try:
            import qemu_smoke  # type: ignore

            smoke_verified = qemu_smoke.verify_artifact_bundle(self.bundle)
            embedded_verified = VERIFIER.verify_bundle(self.bundle)
            self.assertEqual(smoke_verified.build_id, embedded_verified["build_id"])
        finally:
            sys.path.remove(str(qemu_smoke_path.parent))

    def test_missing_each_required_file_fails(self) -> None:
        for req in VERIFIER.REQUIRED_FILES:
            with self.subTest(missing=req):
                with tempfile.TemporaryDirectory() as tmp:
                    d = Path(tmp)
                    _create_synthetic_bundle(d)
                    (d / req).unlink()
                    with self.assertRaises(VERIFIER.VerificationError):
                        VERIFIER.verify_bundle(d)

    def test_extra_unexpected_payloads_rejected(self) -> None:
        for extra in ("cyberdeck.iso", "board.dtb", "extra.img", "notes.txt", ".hidden"):
            with self.subTest(extra=extra):
                with tempfile.TemporaryDirectory() as tmp:
                    d = Path(tmp)
                    _create_synthetic_bundle(d)
                    (d / extra).write_bytes(b"unexpected")
                    with self.assertRaises(VERIFIER.VerificationError):
                        VERIFIER.verify_bundle(d)

    def test_unexpected_subdirectory_rejected(self) -> None:
        _create_synthetic_bundle(self.bundle)
        (self.bundle / "subdir").mkdir()
        with self.assertRaises(VERIFIER.VerificationError):
            VERIFIER.verify_bundle(self.bundle)

    def test_symlink_rejected_when_supported(self) -> None:
        _create_synthetic_bundle(self.bundle)
        link_path = self.bundle / "vm-serial.log"
        try:
            link_path.symlink_to(self.bundle / "build.log")
        except (OSError, NotImplementedError):
            self.skipTest("OS/privilege level does not allow creating symlinks")
        with self.assertRaises(VERIFIER.VerificationError):
            VERIFIER.verify_bundle(self.bundle)

    def test_malformed_and_duplicate_key_manifest_rejected(self) -> None:
        _create_synthetic_bundle(self.bundle)
        (self.bundle / "manifest.json").write_text("{bad json", encoding="utf-8")
        with self.assertRaises(VERIFIER.VerificationError):
            VERIFIER.verify_bundle(self.bundle)

        (self.bundle / "manifest.json").write_text("[]\n", encoding="utf-8")
        with self.assertRaises(VERIFIER.VerificationError):
            VERIFIER.verify_bundle(self.bundle)

        dup_text = '{"schema_version":1,"schema_version":1,"target":"virtual-x86_64"}\n'
        (self.bundle / "manifest.json").write_text(dup_text, encoding="utf-8")
        with self.assertRaises(VERIFIER.VerificationError):
            VERIFIER.verify_bundle(self.bundle)

    def test_manifest_identity_and_enum_mismatches_rejected(self) -> None:
        bad_cases = [
            ("schema_version", 2),
            ("schema_version", True),
            ("target", "tablet-tbx304l"),
            ("architecture", "aarch64"),
            ("debian_arch", "arm64"),
            ("distribution", "ubuntu"),
            ("debian_release", "12"),
            ("suite", "bookworm"),
            ("boot_method", "iso-bios"),
            ("standalone_iso", True),
            ("build_id", "<computed>"),
            ("build_id", "PENDING-01"),
            ("build_id", "bad/id"),
            ("source_commit", "0000000"),
            ("source_commit", "<actual>"),
            ("source_lock_sha256", "0" * 64),
            ("source_lock_sha256", "not-a-hash"),
            ("kernel_version", "<actual>"),
            ("profile", "gnome"),
            ("profile", "tablet"),
            ("profile", 123),
        ]
        for field, bad_val in bad_cases:
            with self.subTest(field=field, bad_val=bad_val):
                with tempfile.TemporaryDirectory() as tmp:
                    d = Path(tmp)
                    manifest = _create_synthetic_bundle(d)
                    manifest[field] = bad_val
                    _rewrite_manifest_and_sums(d, manifest)
                    with self.assertRaises(VERIFIER.VerificationError):
                        VERIFIER.verify_bundle(d)

    def test_invalid_hardware_boot_state_rejected(self) -> None:
        manifest = _create_synthetic_bundle(self.bundle)
        manifest["verification"]["hardware_boot"] = "PASS"
        _rewrite_manifest_and_sums(self.bundle, manifest)
        with self.assertRaises(VERIFIER.VerificationError):
            VERIFIER.verify_bundle(self.bundle)

    def test_forbidden_command_fields_rejected(self) -> None:
        for bad_key in ("flash_command", "command", "exec", "shell"):
            with self.subTest(bad_key=bad_key):
                with tempfile.TemporaryDirectory() as tmp:
                    d = Path(tmp)
                    manifest = _create_synthetic_bundle(d)
                    manifest[bad_key] = "echo nope"
                    _rewrite_manifest_and_sums(d, manifest)
                    with self.assertRaises(VERIFIER.VerificationError):
                        VERIFIER.verify_bundle(d)

    def test_path_traversal_and_absolute_paths_rejected(self) -> None:
        bad_names = [
            "../kernel",
            "..",
            ".",
            "/etc/passwd",
            r"C:\Windows\win.ini",
            r"sub\kernel",
            "sub/kernel",
            ".hidden",
            " kernel",
        ]
        for bad_name in bad_names:
            with self.subTest(bad_name=bad_name):
                with tempfile.TemporaryDirectory() as tmp:
                    d = Path(tmp)
                    manifest = _create_synthetic_bundle(d)
                    manifest["files"][0]["name"] = bad_name
                    _rewrite_manifest_and_sums(d, manifest)
                    with self.assertRaises(VERIFIER.VerificationError):
                        VERIFIER.verify_bundle(d)

    def test_duplicate_manifest_entry_and_self_entry_rejected(self) -> None:
        manifest = _create_synthetic_bundle(self.bundle)
        manifest["files"].append(dict(manifest["files"][0]))
        _rewrite_manifest_and_sums(self.bundle, manifest)
        with self.assertRaises(VERIFIER.VerificationError):
            VERIFIER.verify_bundle(self.bundle)

        with tempfile.TemporaryDirectory() as tmp:
            d = Path(tmp)
            manifest2 = _create_synthetic_bundle(d)
            m_bytes = (d / "manifest.json").read_bytes()
            manifest2["files"].append(
                {
                    "name": "manifest.json",
                    "size_bytes": len(m_bytes),
                    "sha256": _sha256_bytes(m_bytes),
                }
            )
            _rewrite_manifest_and_sums(d, manifest2)
            with self.assertRaises(VERIFIER.VerificationError):
                VERIFIER.verify_bundle(d)

    def test_tampered_payload_digest_and_size_rejected(self) -> None:
        _create_synthetic_bundle(self.bundle)
        kernel_path = self.bundle / "kernel"
        kernel_path.write_bytes(kernel_path.read_bytes() + b"TAMPER")
        with self.assertRaises(VERIFIER.VerificationError):
            VERIFIER.verify_bundle(self.bundle)

    def test_manifest_and_sha256sums_disagreement_rejected(self) -> None:
        manifest = _create_synthetic_bundle(self.bundle)
        manifest["files"][0]["sha256"] = "a" * 63 + "b"
        manifest_bytes = (json.dumps(manifest, indent=2) + "\n").encode("utf-8")
        (self.bundle / "manifest.json").write_bytes(manifest_bytes)
        with self.assertRaises(VERIFIER.VerificationError):
            VERIFIER.verify_bundle(self.bundle)

    def test_sha256sums_edge_cases_rejected(self) -> None:
        _create_synthetic_bundle(self.bundle)
        valid_sums = (self.bundle / "SHA256SUMS").read_text(encoding="utf-8")

        # Duplicate line
        first_line = valid_sums.splitlines()[0]
        (self.bundle / "SHA256SUMS").write_bytes((valid_sums + first_line + "\n").encode("utf-8"))
        with self.assertRaises(VERIFIER.VerificationError):
            VERIFIER.verify_bundle(self.bundle)

        # Path traversal line
        fake_sha = "1234567890abcdef" * 4
        (self.bundle / "SHA256SUMS").write_bytes(
            (valid_sums + f"{fake_sha}  ../kernel\n").encode("utf-8")
        )
        with self.assertRaises(VERIFIER.VerificationError):
            VERIFIER.verify_bundle(self.bundle)

        # Self entry
        (self.bundle / "SHA256SUMS").write_bytes(
            (valid_sums + f"{fake_sha}  SHA256SUMS\n").encode("utf-8")
        )
        with self.assertRaises(VERIFIER.VerificationError):
            VERIFIER.verify_bundle(self.bundle)

        # Missing manifest.json entry
        no_manifest = "\n".join(
            line for line in valid_sums.splitlines() if not line.endswith("  manifest.json")
        ) + "\n"
        (self.bundle / "SHA256SUMS").write_bytes(no_manifest.encode("utf-8"))
        with self.assertRaises(VERIFIER.VerificationError):
            VERIFIER.verify_bundle(self.bundle)

        # CRLF line endings rejected
        (self.bundle / "SHA256SUMS").write_bytes(
            valid_sums.replace("\n", "\r\n").encode("utf-8")
        )
        with self.assertRaises(VERIFIER.VerificationError):
            VERIFIER.verify_bundle(self.bundle)

    def test_boot_instructions_false_iso_claim_rejected(self) -> None:
        _create_synthetic_bundle(self.bundle)
        boot_doc = self.bundle / "boot-instructions.md"
        boot_doc.write_text("This image is a standalone bootable ISO.\n", encoding="utf-8")
        manifest = json.loads((self.bundle / "manifest.json").read_text(encoding="utf-8"))
        for item in manifest["files"]:
            if item["name"] == "boot-instructions.md":
                raw = boot_doc.read_bytes()
                item["size_bytes"] = len(raw)
                item["sha256"] = _sha256_bytes(raw)
        _rewrite_manifest_and_sums(self.bundle, manifest)
        with self.assertRaises(VERIFIER.VerificationError):
            VERIFIER.verify_bundle(self.bundle)

        with tempfile.TemporaryDirectory() as tmp:
            d = Path(tmp)
            manifest = _create_synthetic_bundle(d)
            boot_doc = d / "boot-instructions.md"
            boot_doc.write_text(
                "This is not a standalone image, yet another line claims it is a standalone bootable ISO.\n",
                encoding="utf-8",
            )
            for item in manifest["files"]:
                if item["name"] == "boot-instructions.md":
                    raw = boot_doc.read_bytes()
                    item["size_bytes"] = len(raw)
                    item["sha256"] = _sha256_bytes(raw)
            _rewrite_manifest_and_sums(d, manifest)
            with self.assertRaises(VERIFIER.VerificationError):
                VERIFIER.verify_bundle(d)


class TestStaticContracts(unittest.TestCase):
    def test_all_owned_linux_files_use_lf(self) -> None:
        files = [BUILD_SH, VERIFY_SH, SMOKE_SH, SMOKE_SERVICE]
        files.extend(p for p in OVERLAY_DIR.rglob("*") if p.is_file())
        files.extend(p for p in INIT_DIR.rglob("*") if p.is_file())
        for path in files:
            raw = path.read_bytes()
            self.assertNotIn(b"\r", raw, f"CR byte found in Linux file: {path}")

    def test_shell_scripts_strict_mode_and_no_insecure_apt_flags(self) -> None:
        for script in (
            BUILD_SH,
            VERIFY_SH,
            SMOKE_SH,
            DEV_LOGIN_SH,
            PHASE04_SMOKE_SH,
            PHASE05_SMOKE_SH,
            SESSION_LAUNCHER,
        ):
            text = script.read_text(encoding="utf-8")
            self.assertIn("set -euo pipefail", text, f"Missing strict mode in {script}")
            code_only = "\n".join(
                line for line in text.splitlines() if not line.lstrip().startswith("#")
            )
            self.assertNotIn("--no-check-gpg", code_only, f"Insecure flag in {script}")
            self.assertNotIn("--allow-unauthenticated", code_only, f"Insecure flag in {script}")
            if script == DEV_LOGIN_SH:
                self.assertIn("chpasswd -e", code_only)
            elif script == BUILD_SH:
                # build-virtual.sh only checks that guest tool 'chpasswd' exists; never invokes it.
                for line in code_only.splitlines():
                    if "chpasswd" in line:
                        self.assertIn("for acct_cmd in", line, f"Unexpected chpasswd call in {script}: {line}")
            else:
                self.assertNotIn("chpasswd", code_only, f"Unexpected chpasswd use in {script}")

    def test_build_script_key_invariants(self) -> None:
        text = BUILD_SH.read_text(encoding="utf-8")
        for required in (
            "--profile console",
            "--telemetry-deb",
            "--shell-bin",
            "--keyring",
            "--include=ca-certificates",
            "Acquire::Check-Valid-Until=false",
            "safe.directory=",
            "install_temp_resolv_conf",
            "restore_guest_resolv_conf",
            "cd_chroot lsinitramfs",
            "policy-rc.d",
            "systemd-sysv",
            "udev",
            "dbus",
            "linux-image-amd64",
            "initramfs-tools",
            "ca-certificates",
            "desktop_packages",
            "virtio_pci",
            "virtio_blk",
            "ext4",
            "mke2fs -t ext4",
            "e2fsck -n -f",
            "passwd -l cyber",
            "chpasswd",
            "readelf -h",
            "cyberdeck-dev-login.service",
            "cyberdeck-phase04-smoke.service",
            "cyberdeck-phase05-smoke.service",
            '"vm_boot": "NOT_STARTED"',
            "LOCK_NOT_VERIFIED",
            "machine-id",
            "serial-getty@ttyS0.service",
            "rm -rf --one-file-system --",
            "unmount_failed=1",
            "10#${IMAGE_SIZE_MB}",
            "chmod 0755 \"${OUT_DIR}\"",
        ):
            self.assertIn(required, text, f"Missing required build invariant: {required}")
        self.assertNotIn("--cyberdeck-deb", text)
        self.assertNotIn("cyberdeck-desktop-smoke", text)
        # Ensure DESKTOP_SPECS apt-get install appears strictly once between apt-get update and restore_guest_resolv_conf.
        self.assertEqual(text.count("readarray -t DESKTOP_SPECS"), 1)
        update_pos = text.index("apt-get update >>")
        desktop_pos = text.index("readarray -t DESKTOP_SPECS")
        restore_pos = text.index("\nrestore_guest_resolv_conf\n")
        self.assertGreater(desktop_pos, update_pos)
        self.assertLess(desktop_pos, restore_pos)

    def test_cleanup_refuses_delete_when_mounts_active_or_unverified(self) -> None:
        text = BUILD_SH.read_text(encoding="utf-8")
        start = text.index("cd_cleanup() {")
        end = text.index("trap cd_cleanup EXIT")
        cleanup_fn = text[start:end]
        self.assertIn("unmount_failed=0", cleanup_fn)
        self.assertIn("unmount_failed=1", cleanup_fn)
        self.assertIn("if ! command -v mountpoint", cleanup_fn)
        self.assertIn('if [[ "${unmount_failed}" -ne 0 ]]; then', cleanup_fn)
        self.assertIn("return \"${rc}\"", cleanup_fn)
        self.assertIn('rm -rf --one-file-system -- "${STAGING_ROOT}"', cleanup_fn)
        self.assertLess(
            cleanup_fn.index('if [[ "${unmount_failed}" -ne 0 ]]; then'),
            cleanup_fn.index("rm -rf --one-file-system"),
        )
        # Ensure bare `rm -rf -- "${STAGING_ROOT}"` without --one-file-system is gone.
        self.assertNotIn('rm -rf -- "${STAGING_ROOT}"', cleanup_fn)

        # Behavior test in non-WSL bash with mocked mountpoint/umount returning busy.
        if NON_WSL_BASH is not None:
            with tempfile.TemporaryDirectory() as tmp:
                sentinel = Path(tmp) / "staging"
                mp = sentinel / "dev"
                mp.mkdir(parents=True)
                marker = mp / "MUST_SURVIVE"
                marker.write_text("keep", encoding="utf-8")
                harness = (
                    f"set -euo pipefail\n"
                    f"STAGING_ROOT={sentinel.as_posix()!r}\n"
                    f"TRACKED_MOUNTS=({mp.as_posix()!r})\n"
                    "mountpoint() { return 0; }\n"
                    "umount() { return 1; }\n"
                    f"{cleanup_fn}\n"
                    "cd_cleanup\n"
                )
                res = subprocess.run(
                    [NON_WSL_BASH, "-c", harness],
                    capture_output=True,
                    text=True,
                    timeout=15,
                    check=False,
                )
                self.assertNotEqual(res.returncode, 0, "Expected nonzero exit when umount fails")
                self.assertTrue(marker.exists(), "cd_cleanup deleted staging dir while mount active!")
                self.assertIn("Refusing to remove staging root", res.stderr)

    def test_smoke_service_and_script_contract(self) -> None:
        unit = SMOKE_SERVICE.read_text(encoding="utf-8")
        self.assertIn("ConditionKernelCommandLine=cyberdeck.smoke=1", unit)
        self.assertIn("After=local-fs.target dbus.service systemd-udevd.service", unit)
        self.assertIn("Type=oneshot", unit)

        script = SMOKE_SH.read_text(encoding="utf-8")
        self.assertIn("CYBERDECK_BOOT_OK:", script)
        self.assertIn("CYBERDECK_BOOT_FAIL:", script)
        code_only = "\n".join(
            line for line in script.splitlines() if not line.lstrip().startswith("#")
        )
        self.assertNotIn("source ", code_only)

    def test_overlay_preserves_os_release(self) -> None:
        self.assertFalse((OVERLAY_DIR / "etc" / "os-release").exists())
        self.assertTrue((OVERLAY_DIR / "etc" / "hostname").is_file())
        self.assertTrue((OVERLAY_DIR / "etc" / "fstab").is_file())
        self.assertTrue((OVERLAY_DIR / "etc" / "cyberdeck" / "build-metadata.template").is_file())

    def test_dev_login_unit_and_script_contracts(self) -> None:
        unit = DEV_LOGIN_SERVICE.read_text(encoding="utf-8")
        self.assertIn("ConditionKernelCommandLine=cyberdeck.dev_login=1", unit)
        self.assertIn("TimeoutStartSec=30s", unit)
        self.assertIn(
            "Before=getty@tty1.service serial-getty@ttyS0.service cyberdeck-firstboot-password.service",
            unit,
        )
        self.assertNotIn("PrivateDevices=yes", unit)
        self.assertNotIn("ProtectSystem=strict", unit)

        script = DEV_LOGIN_SH.read_text(encoding="utf-8")
        self.assertIn("bs=4096 count=1", script)
        self.assertIn("CYBERDECK_DEV_AUTH_V1", script)
        self.assertIn("device_writable", script)
        self.assertIn("/dev/disk/by-id/virtio-cddevauth", script)
        self.assertIn("chpasswd -e", script)
        self.assertIn("CYBERDECK_DEV_LOGIN_CONFIGURED", script)
        self.assertNotIn("mount ", _strip_comments(script))

    def test_phase04_smoke_unit_and_script_contracts(self) -> None:
        sections = _parse_ini_section_kv(PHASE04_SMOKE_SERVICE.read_text(encoding="utf-8"))
        unit_sec = sections.get("Unit", {})
        svc_sec = sections.get("Service", {})
        self.assertEqual(unit_sec.get("ConditionKernelCommandLine"), "cyberdeck.phase04_smoke=1")
        for dep in ("local-fs.target", "dbus.service", "systemd-udevd.service", "cyberdeck-daemon.service"):
            self.assertIn(dep, unit_sec.get("After", ""))
        self.assertNotEqual(svc_sec.get("NoNewPrivileges"), "yes")

        script = PHASE04_SMOKE_SH.read_text(encoding="utf-8")
        for required in (
            "750:cyberdeck:cyberdeck",
            "660:cyberdeck:cyberdeck",
            "unauthorized_nobody_allowed",
            "/usr/bin/cyberdeckctl",
            "memory_total_bytes",
            "uptime_seconds",
            "battery_percent",
            "systemctl restart cyberdeck-daemon.service",
            "systemd-analyze verify",
            "/proc/${daemon_pid}/status",
            'printf \'CYBERDECK_PHASE04_OK:%s \\n\'',
            'printf \'CYBERDECK_PHASE04_FAIL:%s \\n\'',
        ):
            self.assertIn(required, script)

    def test_phase05_smoke_unit_and_script_contracts(self) -> None:
        sections = _parse_ini_section_kv(PHASE05_SMOKE_SERVICE.read_text(encoding="utf-8"))
        unit_sec = sections.get("Unit", {})
        svc_sec = sections.get("Service", {})
        self.assertEqual(unit_sec.get("ConditionKernelCommandLine"), "cyberdeck.phase05_smoke=1")
        for dep in (
            "local-fs.target",
            "dbus.service",
            "systemd-udevd.service",
            "systemd-logind.service",
            "cyberdeck-daemon.service",
        ):
            self.assertIn(dep, unit_sec.get("After", ""))
        self.assertNotEqual(svc_sec.get("NoNewPrivileges"), "yes")

        script = PHASE05_SMOKE_SH.read_text(encoding="utf-8")
        for required in (
            "XDG_RUNTIME_DIR",
            "/sys/class/drm/*/modes",
            "/sys/class/graphics/fb0/virtual_size",
            "1280x800",
            'ldd "${SHELL_BIN}"',
            "WLR_RENDERER=pixman",
            "SLINT_BACKEND=winit-software",
            "cage -s",
            "systemd-run",
            "PAMName=login",
            "LIBSEAT_BACKEND=logind",
            "pipewire",
            "wireplumber",
            "pw-cli",
            "pw-play --target cyberdeck_test",
            "stream-test.wav",
            "foot -- /bin/sleep 2",
            "systemctl restart cyberdeck-daemon.service",
            "for _ in $(seq 1 90); do",
            "/proc/meminfo",
            "free -b",
            "VmRSS",
            "ps -eo pid,user,rss,pcpu,comm",
            "/proc/uptime",
            "systemd-analyze",
            'printf \'CYBERDECK_PHASE05_OK:%s \\n\'',
            'printf \'CYBERDECK_PHASE05_FAIL:%s \\n\'',
        ):
            self.assertIn(required, script)
        # Screendump timing: OK marker must be emitted BEFORE sleep 5 and stop_cage_session.
        ok_pos = script.index('printf \'CYBERDECK_PHASE05_OK:%s \\n\'')
        hold_pos = script.index("sleep 5\nstop_cage_session", ok_pos)
        self.assertGreater(hold_pos, ok_pos)

    def test_desktop_session_safety_and_console_isolation(self) -> None:
        prof = SESSION_PROFILE_SH.read_text(encoding="utf-8")
        for required in (
            "# shellcheck shell=sh",
            "[ ! -t 0 ] || [ ! -t 1 ]",
            "id -u",
            "/dev/tty1",
            "WAYLAND_DISPLAY",
            ".cyberdeck-no-gui",
            "PROFILE=desktop",
            "console=1",
            "/usr/local/bin/cyberdeck-session",
        ):
            self.assertIn(required, prof)
        self.assertNotIn("exec /usr/local/bin/cyberdeck-session", prof)

        launcher = SESSION_LAUNCHER.read_text(encoding="utf-8")
        for required in (
            "XDG_RUNTIME_DIR",
            "WLR_RENDERER",
            "pixman",
            "SLINT_BACKEND",
            "winit-software",
            "cage -s -- /usr/bin/cyberdeck-shell",
            "session.log",
            "MAX_RESTARTS=2",
            "RETRY_DELAY_SECS=2",
            "pipewire.service",
            "wireplumber.service",
            "~/.cyberdeck-no-gui",
            "cyberdeck.console=1",
            "tty2",
        ):
            self.assertIn(required, launcher)

        # Ensure console profile in build-virtual.sh never installs desktop session/shell/phase05-smoke.
        build_text = BUILD_SH.read_text(encoding="utf-8")
        desktop_block = build_text[build_text.index("# Desktop profile ONLY:"):]
        for only_desktop in (
            "cyberdeck-shell",
            "cyberdeck-session",
            "cyberdeck-session.sh",
            "cyberdeck-phase05-smoke.service",
        ):
            self.assertIn(only_desktop, desktop_block)
            pre_desktop = build_text[: build_text.index("# Desktop profile ONLY:")]
            self.assertNotIn(f"cp -- \"${{REPO_ROOT}}/distro/init/{only_desktop}", pre_desktop)
            self.assertNotIn(f"cp -- \"${{REPO_ROOT}}/distro/overlay/usr/local/bin/{only_desktop}", pre_desktop)
            self.assertNotIn(f"cp -- \"${{REPO_ROOT}}/distro/overlay/etc/profile.d/{only_desktop}", pre_desktop)

    def test_no_sc2155_local_command_sub_in_new_scripts(self) -> None:
        import re

        pat = re.compile(r"^\s*local\s+[A-Za-z_][A-Za-z0-9_]*=.*\$\(")
        for script in (
            DEV_LOGIN_SH,
            PHASE04_SMOKE_SH,
            PHASE05_SMOKE_SH,
            SESSION_LAUNCHER,
        ):
            for lineno, line in enumerate(script.read_text(encoding="utf-8").splitlines(), start=1):
                self.assertIsNone(pat.match(line), f"SC2155 risk in {script.name}:{lineno}: {line}")


@unittest.skipIf(NON_WSL_BASH is None, "Non-WSL bash not available on this host")
class TestShellCliViaBash(unittest.TestCase):
    def setUp(self) -> None:
        self._env = os.environ.copy()
        self._env["CYBERDECK_PYTHON"] = sys.executable

    def _run_bash(self, *args: str) -> subprocess.CompletedProcess[str]:
        return subprocess.run(
            [NON_WSL_BASH, *args],
            capture_output=True,
            text=True,
            env=self._env,
            timeout=30,
            check=False,
        )

    def test_bash_n_syntax_all_scripts(self) -> None:
        for script in (
            BUILD_SH,
            VERIFY_SH,
            SMOKE_SH,
            DEV_LOGIN_SH,
            PHASE04_SMOKE_SH,
            PHASE05_SMOKE_SH,
            SESSION_PROFILE_SH,
            SESSION_LAUNCHER,
        ):
            with self.subTest(script=script.name):
                res = self._run_bash("-n", str(script))
                self.assertEqual(res.returncode, 0, f"bash -n failed: {res.stderr}")

    def test_dev_login_behavioral_validation(self) -> None:
        valid_sha512 = "cyber:$6$saltsalt12345678$" + "a" * 86
        valid_yescrypt = "cyber:$y$j9T$saltsalt12345678$" + "b" * 43

        def run_case(payload: bytes) -> tuple[subprocess.CompletedProcess[str], str]:
            with tempfile.TemporaryDirectory() as tmp:
                tmp_path = Path(tmp)
                dev = tmp_path / "dev-auth.raw"
                dev.write_bytes(payload)
                bin_dir = tmp_path / "bin"
                bin_dir.mkdir()
                captured = tmp_path / "chpasswd_in.txt"
                state_dir = tmp_path / "state"
                # Mock id (returns 1000 for cyber) and chpasswd (records stdin when -e is passed).
                (bin_dir / "id").write_text("#!/bin/sh\necho 1000\n", encoding="utf-8")
                (bin_dir / "chpasswd").write_text(
                    f"#!/bin/sh\n[ \"$1\" = \"-e\" ] || exit 2\ncat > '{captured.as_posix()}'\n",
                    encoding="utf-8",
                )
                env = self._env.copy()
                env["CYBERDECK_DEV_AUTH_DEVICE"] = dev.as_posix()
                env["CYBERDECK_STATE_DIR"] = state_dir.as_posix()
                res = subprocess.run(
                    [
                        NON_WSL_BASH,
                        "-c",
                        'export PATH="$(cygpath -u "$1"):$PATH"; exec bash "$2"',
                        "_",
                        str(bin_dir),
                        str(DEV_LOGIN_SH),
                    ],
                    capture_output=True,
                    text=True,
                    env=env,
                    timeout=15,
                    check=False,
                )
                got = captured.read_text(encoding="utf-8") if captured.exists() else ""
                return res, got

        padded_ok = (f"CYBERDECK_DEV_AUTH_V1\n{valid_sha512}\n").encode("ascii").ljust(4096, b"\x00")
        res, got = run_case(padded_ok)
        self.assertEqual(res.returncode, 0, f"stderr={res.stderr}")
        self.assertIn("CYBERDECK_DEV_LOGIN_CONFIGURED", res.stdout)
        self.assertEqual(got, f"{valid_sha512}\n")
        self.assertNotIn(valid_sha512, res.stdout + res.stderr)

        padded_y = (f"CYBERDECK_DEV_AUTH_V1\n{valid_yescrypt}\n").encode("ascii").ljust(4096, b"\x00")
        res, got = run_case(padded_y)
        self.assertEqual(res.returncode, 0, f"stderr={res.stderr}")
        self.assertEqual(got, f"{valid_yescrypt}\n")

        padded_crlf = (f"CYBERDECK_DEV_AUTH_V1\r\n{valid_sha512}\r\n").encode("ascii").ljust(4096, b"\x00")
        res, got = run_case(padded_crlf)
        self.assertEqual(res.returncode, 0, f"stderr={res.stderr}")
        self.assertEqual(got, f"{valid_sha512}\n")

        bad_cases = {
            "root_rejected": f"CYBERDECK_DEV_AUTH_V1\n{valid_sha512.replace('cyber:', 'root:')}\n".encode("ascii"),
            "bad_magic": f"WRONG_MAGIC\n{valid_sha512}\n".encode("ascii"),
            "extra_line": f"CYBERDECK_DEV_AUTH_V1\n{valid_sha512}\nextra\n".encode("ascii"),
            "trailing_blank_no_nul": f"CYBERDECK_DEV_AUTH_V1\n{valid_sha512}\n\n".encode("ascii"),
            "trailing_blank_padded": f"CYBERDECK_DEV_AUTH_V1\n{valid_sha512}\n\n".encode("ascii").ljust(4096, b"\x00"),
            "embedded_nul": b"CYBERDECK_DEV_AUTH_V1\ncyber:\x00$6$saltsalt12345678$abcdefghijABCDEFGHIJ0123456789\n",
            "extra_colon": f"CYBERDECK_DEV_AUTH_V1\n{valid_sha512}:extra\n".encode("ascii"),
            "shell_meta": f"CYBERDECK_DEV_AUTH_V1\n{valid_sha512};id\n".encode("ascii"),
            "all_nul": b"\x00" * 4096,
        }
        for label, payload in bad_cases.items():
            with self.subTest(case=label):
                res, got = run_case(payload)
                self.assertNotEqual(res.returncode, 0, f"{label} unexpectedly passed")
                self.assertEqual(got, "", f"{label} invoked chpasswd!")
                self.assertNotIn("$6$", res.stdout + res.stderr)

    def test_verify_artifacts_sh_valid_and_negative(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            d = Path(tmp)
            _create_synthetic_bundle(d, include_vm_serial=True)
            ok = self._run_bash(str(VERIFY_SH), "--skip-fs-checks", str(d))
            self.assertEqual(ok.returncode, 0, f"stdout={ok.stdout} stderr={ok.stderr}")
            self.assertIn('"status": "OK"', ok.stdout)
            self.assertIn("SKIP: file/e2fsck checks skipped", ok.stdout)

            # Tamper payload and expect exit 1.
            (d / "kernel").write_bytes(b"TAMPERED")
            bad = self._run_bash(str(VERIFY_SH), "--skip-fs-checks", str(d))
            self.assertEqual(bad.returncode, 1, f"stdout={bad.stdout} stderr={bad.stderr}")

        missing_arg = self._run_bash(str(VERIFY_SH))
        self.assertEqual(missing_arg.returncode, 2)

        unknown_opt = self._run_bash(str(VERIFY_SH), "--bogus", ".")
        self.assertEqual(unknown_opt.returncode, 2)

        missing_dir = self._run_bash(str(VERIFY_SH), str(REPO_ROOT / "work" / "does-not-exist-xyz"))
        self.assertEqual(missing_dir.returncode, 1)


def _extract_heredoc_python(script_path: Path, anchor: str) -> str:
    text = script_path.read_text(encoding="utf-8")
    start_idx = text.index(anchor)
    py_start = text.index("<<'PY'\n", start_idx) + len("<<'PY'\n")
    py_end = text.index("\nPY\n", py_start)
    return text[py_start:py_end] + "\n"


def _strip_comments(text: str) -> str:
    return "\n".join(
        line for line in text.splitlines() if not line.lstrip().startswith("#")
    )


def _parse_ini_section_kv(unit_text: str) -> dict[str, dict[str, str]]:
    sections: dict[str, dict[str, str]] = {}
    current = ""
    for raw in unit_text.splitlines():
        line = raw.strip()
        if not line or line.startswith("#") or line.startswith(";"):
            continue
        if line.startswith("[") and line.endswith("]"):
            current = line[1:-1]
            sections.setdefault(current, {})
        elif "=" in line and current:
            key, val = line.split("=", 1)
            sections[current][key.strip()] = val.strip()
    return sections


class TestCrossRepoPipelineContracts(unittest.TestCase):
    """Offline contract tests across Phases 01-04 Linux/VM pipeline files."""

    PIPELINE_FILES = (
        SOURCES_LOCK,
        COMMON_SH,
        BUILD_SH,
        VERIFY_SH,
        QEMU_SMOKE_PY,
        SMOKE_SERVICE,
        SMOKE_SH,
        FSTAB,
        DAEMON_SERVICE,
    )
    REQUIRED_CONSOLE_PKGS = (
        "systemd-sysv",
        "udev",
        "dbus",
        "linux-image-amd64",
        "initramfs-tools",
        "ca-certificates",
    )

    def _import_qemu_smoke(self) -> types.ModuleType:
        sys.path.insert(0, str(QEMU_SMOKE_PY.parent))
        try:
            import qemu_smoke  # type: ignore

            return qemu_smoke
        finally:
            sys.path.remove(str(QEMU_SMOKE_PY.parent))

    def test_pipeline_files_exist_and_use_lf(self) -> None:
        for path in self.PIPELINE_FILES:
            with self.subTest(file=path.relative_to(REPO_ROOT).as_posix()):
                self.assertTrue(path.is_file(), f"Missing pipeline file: {path}")
                self.assertNotIn(b"\r", path.read_bytes(), f"CR byte found in {path}")

    def test_smoke_flag_and_marker_agreement(self) -> None:
        qemu_smoke = self._import_qemu_smoke()
        smoke_arg = qemu_smoke.DEFAULT_SMOKE_ARG
        self.assertEqual(smoke_arg, "cyberdeck.smoke=1")

        service_text = SMOKE_SERVICE.read_text(encoding="utf-8")
        self.assertIn(f"ConditionKernelCommandLine={smoke_arg}", service_text)

        build_text = BUILD_SH.read_text(encoding="utf-8")
        self.assertIn(smoke_arg, build_text)
        self.assertIn("CYBERDECK_BOOT_OK:", build_text)

        smoke_sh_text = SMOKE_SH.read_text(encoding="utf-8")
        self.assertIn("CYBERDECK_BOOT_OK:", smoke_sh_text)
        self.assertIn("CYBERDECK_BOOT_FAIL:", smoke_sh_text)

        # Confirm qemu_smoke regex extracts build ID emitted by cyberdeck-smoke-test.sh.
        sample_id = "virtual-x86_64-20261221T000000Z-abcdef123456"
        match = qemu_smoke._BOOT_OK_RE.search(f"CYBERDECK_BOOT_OK:{sample_id}\n")
        self.assertIsNotNone(match)
        assert match is not None
        self.assertEqual(match.group(1), sample_id)

    def test_rootfs_mount_agreement(self) -> None:
        fstab_code = _strip_comments(FSTAB.read_text(encoding="utf-8"))
        self.assertIn("/dev/vda / ext4", fstab_code)
        self.assertIn("nosuid,nodev", fstab_code)

        smoke_sh_text = SMOKE_SH.read_text(encoding="utf-8")
        self.assertIn('"/dev/vda"', smoke_sh_text)
        self.assertIn('"ext4"', smoke_sh_text)

        qemu_smoke_text = QEMU_SMOKE_PY.read_text(encoding="utf-8")
        self.assertIn("root=/dev/vda rw rootwait console=ttyS0", qemu_smoke_text)

        build_text = BUILD_SH.read_text(encoding="utf-8")
        self.assertIn("root=/dev/vda rw rootwait console=ttyS0", build_text)

    def test_artifact_contract_constants_agree_with_qemu_smoke(self) -> None:
        qemu_smoke = self._import_qemu_smoke()
        self.assertEqual(
            frozenset(qemu_smoke.REQUIRED_PAYLOAD_FILES + qemu_smoke.REQUIRED_METADATA_FILES),
            frozenset(VERIFIER.REQUIRED_FILES),
        )
        self.assertEqual(
            frozenset(qemu_smoke.ALLOWED_OPTIONAL_FILES),
            frozenset(VERIFIER.OPTIONAL_FILES),
        )
        self.assertEqual(
            frozenset(qemu_smoke.ALLOWED_MANIFEST_FILE_ENTRIES),
            VERIFIER.ALLOWED_MANIFEST_PAYLOADS,
        )
        self.assertEqual(
            frozenset(qemu_smoke.ALLOWED_SHA256SUMS_ENTRIES),
            VERIFIER.ALLOWED_SUMS_FILES,
        )
        self.assertEqual(qemu_smoke.EXPECTED_SCHEMA_VERSION, 1)
        self.assertEqual(qemu_smoke.EXPECTED_TARGET, "virtual-x86_64")
        self.assertEqual(qemu_smoke.EXPECTED_ARCHITECTURE, "x86_64")
        self.assertEqual(qemu_smoke.EXPECTED_DEBIAN_ARCH, "amd64")
        self.assertEqual(qemu_smoke.EXPECTED_DISTRIBUTION, "debian")
        self.assertEqual(qemu_smoke.EXPECTED_DEBIAN_RELEASE, "13")
        self.assertEqual(qemu_smoke.EXPECTED_SUITE, "trixie")
        self.assertEqual(qemu_smoke.EXPECTED_BOOT_METHOD, "qemu-direct-linux")

    def test_required_packages_agree_across_lock_common_and_build(self) -> None:
        lock = json.loads(SOURCES_LOCK.read_text(encoding="utf-8"))
        self.assertEqual(lock.get("schema_version"), 1)
        self.assertEqual(lock.get("debian", {}).get("suite"), "trixie")
        amd64 = lock["debian"]["architectures"]["amd64"]
        self.assertEqual(amd64.get("target_id"), "virtual-x86_64")
        arm64 = lock["debian"]["architectures"]["arm64"]
        self.assertEqual(arm64.get("target_id"), "tablet-tbx304l")
        self.assertTrue(arm64.get("separate_lock_required"))

        common_text = COMMON_SH.read_text(encoding="utf-8")
        build_text = BUILD_SH.read_text(encoding="utf-8")
        for pkg in self.REQUIRED_CONSOLE_PKGS:
            with self.subTest(package=pkg):
                self.assertIn(pkg, amd64["packages"])
                self.assertIn(pkg, common_text)
                self.assertIn(pkg, build_text)

    def test_both_lock_validators_accept_verified_lock_and_fail_closed_on_unverified(self) -> None:
        common_py = _extract_heredoc_python(COMMON_SH, "cb_require_verified_source_lock()")
        build_py = _extract_heredoc_python(BUILD_SH, 'LOCK_INFO_JSON="$(python3 - "${LOCK_FILE}"')

        lock_obj = json.loads(SOURCES_LOCK.read_text(encoding="utf-8"))
        expect_verified = (
            lock_obj.get("lock_ready_for_build") is True
            and lock_obj.get("verification_status") == "VERIFIED"
        )

        # Check live repo lock matches declared state in both validators.
        for label, py_src in (("common.sh", common_py), ("build-virtual.sh", build_py)):
            with self.subTest(validator=label, case="repo_lock"):
                res = subprocess.run(
                    [sys.executable, "-", str(SOURCES_LOCK)],
                    input=py_src,
                    capture_output=True,
                    text=True,
                    timeout=15,
                    check=False,
                )
                if expect_verified:
                    self.assertEqual(res.returncode, 0, f"{label} rejected verified lock: {res.stderr}")
                    if label == "common.sh":
                        self.assertIn("LOCK_OK", res.stdout)
                    else:
                        info = json.loads(res.stdout)
                        self.assertTrue(info["all_snapshot_urls"])
                        self.assertIn("ca-certificates", info["packages"])
                        self.assertEqual(info["keyring_sha256"], lock_obj["debian"]["keyring_sha256"])
                else:
                    self.assertNotEqual(res.returncode, 0, f"{label} unexpectedly accepted unverified lock")
                    self.assertIn("LOCK_NOT_VERIFIED", res.stderr + res.stdout)

        # Always verify both validators fail closed on an UNVERIFIED synthetic copy.
        with tempfile.TemporaryDirectory() as tmp:
            bad_lock = Path(tmp) / "unverified.lock.json"
            tampered = json.loads(SOURCES_LOCK.read_text(encoding="utf-8"))
            tampered["verification_status"] = "UNVERIFIED"
            tampered["lock_ready_for_build"] = False
            bad_lock.write_text(json.dumps(tampered), encoding="utf-8")
            for label, py_src in (("common.sh", common_py), ("build-virtual.sh", build_py)):
                with self.subTest(validator=label, case="synthetic_unverified"):
                    res = subprocess.run(
                        [sys.executable, "-", str(bad_lock)],
                        input=py_src,
                        capture_output=True,
                        text=True,
                        timeout=15,
                        check=False,
                    )
                    self.assertNotEqual(res.returncode, 0, f"{label} accepted UNVERIFIED lock")
                    self.assertIn("LOCK_NOT_VERIFIED", res.stderr + res.stdout)

        # Ensure common.sh helper prefix (cb_) does not collide with build-virtual.sh (cd_).
        common_text = COMMON_SH.read_text(encoding="utf-8")
        self.assertIn("rm -rf --one-file-system --", common_text)
        self.assertIn("unmount_failed=1", common_text)
        self.assertNotIn("\ncd_cleanup()", common_text)
        self.assertNotIn("\ncd_die()", common_text)

    def test_daemon_unit_non_root_and_hardening(self) -> None:
        sections = _parse_ini_section_kv(DAEMON_SERVICE.read_text(encoding="utf-8"))
        svc = sections.get("Service", {})
        self.assertIn("User", svc)
        self.assertNotEqual(svc["User"], "root")
        self.assertIn("Group", svc)
        self.assertNotEqual(svc["Group"], "root")
        self.assertEqual(svc.get("RuntimeDirectory"), "cyberdeck")
        self.assertEqual(svc.get("RuntimeDirectoryMode"), "0750")
        self.assertEqual(svc.get("UMask"), "0117")
        self.assertIn("/run/cyberdeck/control.sock", svc.get("ExecStart", ""))
        self.assertEqual(svc.get("NoNewPrivileges"), "yes")
        self.assertEqual(svc.get("PrivateTmp"), "yes")
        self.assertEqual(svc.get("PrivateDevices"), "yes")
        self.assertEqual(svc.get("ProtectSystem"), "strict")
        self.assertEqual(svc.get("ProtectHome"), "yes")
        self.assertEqual(svc.get("RestrictAddressFamilies"), "AF_UNIX")
        self.assertEqual(svc.get("CapabilityBoundingSet"), "")
        self.assertEqual(svc.get("AmbientCapabilities"), "")

        smoke_svc = _parse_ini_section_kv(SMOKE_SERVICE.read_text(encoding="utf-8")).get("Service", {})
        self.assertEqual(smoke_svc.get("NoNewPrivileges"), "yes")
        self.assertEqual(smoke_svc.get("PrivateNetwork"), "yes")

    def test_pipeline_no_forbidden_flash_or_standalone_iso_claims(self) -> None:
        forbidden_code_patterns = (
            "fastboot flash",
            "fastboot -w",
            "fastboot erase",
            "dd of=/dev/",
            "mkfs.ext4 /dev/mmcblk",
            "--no-check-gpg",
            "--allow-unauthenticated",
            "chpasswd",
        )
        for path in (COMMON_SH, BUILD_SH, VERIFY_SH, SMOKE_SH, FSTAB, DAEMON_SERVICE):
            code_only = _strip_comments(path.read_text(encoding="utf-8"))
            for pat in forbidden_code_patterns:
                with self.subTest(file=path.name, pattern=pat):
                    if path == BUILD_SH and pat == "chpasswd":
                        for line in code_only.splitlines():
                            if "chpasswd" in line:
                                self.assertIn("for acct_cmd in", line)
                    else:
                        self.assertNotIn(pat, code_only)

        fstab_text = FSTAB.read_text(encoding="utf-8").lower()
        self.assertIn("tablet-tbx304l", fstab_text)
        self.assertIn("never", fstab_text)

        build_text = BUILD_SH.read_text(encoding="utf-8").lower()
        self.assertIn("not a standalone bootable iso", build_text)
        self.assertIn("never flash", build_text)


if __name__ == "__main__":
    unittest.main()
