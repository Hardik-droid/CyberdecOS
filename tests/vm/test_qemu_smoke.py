"""Unit tests for scripts/ci/qemu_smoke.py.

IMPORTANT: Subprocess launcher tests in this file use mocked Popen/CompletedProcess
fakes. They are UNIT-TEST SIMULATIONS ONLY and are NOT evidence of a real QEMU
boot or Linux kernel execution.
"""

from __future__ import annotations

import hashlib
import io
import json
import os
from pathlib import Path
import socket
import subprocess
import sys
import tempfile
import threading
import unittest

REPO_ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(REPO_ROOT / "scripts" / "ci"))

import qemu_smoke  # noqa: E402


def _sha256_bytes(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def _create_valid_bundle(
    base_dir: Path,
    *,
    build_id: str = "build-20261221-test01",
    manifest_overrides: dict | None = None,
    include_metadata_in_manifest: bool = False,
) -> Path:
    """Create a synthetic virtual-x86_64 direct-boot bundle for unit tests only."""
    bundle_dir = base_dir / build_id
    bundle_dir.mkdir(parents=True, exist_ok=True)

    payloads = {
        "kernel": b"FAKE-TEST-KERNEL-DATA-NOT-BOOTABLE\n",
        "initramfs": b"FAKE-TEST-INITRAMFS-DATA-NOT-BOOTABLE\n",
        "rootfs.ext4": b"FAKE-TEST-ROOTFS-EXT4-DATA-NOT-BOOTABLE\n",
    }
    metadata = {
        "boot-instructions.md": b"# Synthetic test fixture (not real artifact)\n",
        "build.log": b"synthetic build log\n",
        "package-manifest.txt": b"systemd-sysv 0-test\n",
    }

    for name, content in {**payloads, **metadata}.items():
        (bundle_dir / name).write_bytes(content)

    manifest_files = []
    entries = {**payloads, **(metadata if include_metadata_in_manifest else {})}
    for name, content in entries.items():
        manifest_files.append(
            {
                "name": name,
                "size_bytes": len(content),
                "sha256": _sha256_bytes(content),
            }
        )

    manifest = {
        "schema_version": 1,
        "target": "virtual-x86_64",
        "architecture": "x86_64",
        "boot_method": "qemu-direct-linux",
        "build_id": build_id,
        "source_commit": hashlib.sha1(b"synthetic-commit-fixture").hexdigest(),
        "distribution": "debian",
        "debian_release": "13",
        "suite": "trixie",
        "debian_arch": "amd64",
        "source_lock_sha256": _sha256_bytes(b"synthetic-sources-lock-fixture"),
        "kernel_version": "6.12.0-0-synthetic-test",
        "standalone_iso": False,
        "files": manifest_files,
        "verification": {
            "build": "NOT_STARTED",
            "vm_boot": "NOT_STARTED",
            "hardware_boot": "NOT_APPLICABLE",
        },
    }
    if manifest_overrides:
        manifest.update(manifest_overrides)

    manifest_bytes = (json.dumps(manifest, indent=2) + "\n").encode("utf-8")
    (bundle_dir / "manifest.json").write_bytes(manifest_bytes)

    sums_lines = []
    for name in ("kernel", "initramfs", "rootfs.ext4"):
        sums_lines.append(f"{_sha256_bytes(payloads[name])}  {name}")
    sums_lines.append(f"{_sha256_bytes(manifest_bytes)}  manifest.json")
    (bundle_dir / "SHA256SUMS").write_text("\n".join(sums_lines) + "\n", encoding="utf-8")
    return bundle_dir


class _FakePipeStream(io.RawIOBase):
    """Simulated stdout pipe returning scripted byte chunks with optional delays."""

    def __init__(self, chunks: list[bytes], block_forever: bool = False) -> None:
        self._chunks = list(chunks)
        self._block_forever = block_forever
        self._closed = False
        self._stop_event = None
        if block_forever:
            import threading

            self._stop_event = threading.Event()

    def readable(self) -> bool:
        return True

    def read(self, size: int = -1) -> bytes:  # noqa: ARG002
        if self._closed:
            return b""
        if self._chunks:
            return self._chunks.pop(0)
        if self._block_forever and self._stop_event is not None:
            self._stop_event.wait(timeout=5.0)
            return b""
        return b""

    def close(self) -> None:
        self._closed = True
        if self._stop_event is not None:
            self._stop_event.set()
        super().close()


class _FakeQemuProcess:
    """Simulated subprocess.Popen object (NOT real QEMU execution)."""

    def __init__(
        self,
        chunks: list[bytes],
        *,
        returncode_on_eof: int = 0,
        block_forever: bool = False,
        on_start=None,
    ) -> None:
        self.stdout = _FakePipeStream(chunks, block_forever=block_forever)
        self._returncode_on_eof = returncode_on_eof
        self._block_forever = block_forever
        self._returncode: int | None = None
        self.terminated = False
        self.killed = False
        if on_start is not None:
            on_start()

    def poll(self) -> int | None:
        if self._returncode is not None:
            return self._returncode
        if not self._block_forever and not self.stdout._chunks:
            self._returncode = self._returncode_on_eof
            return self._returncode
        return None

    def terminate(self) -> None:
        self.terminated = True
        self._returncode = -15
        self.stdout.close()

    def kill(self) -> None:
        self.killed = True
        self._returncode = -9
        self.stdout.close()

    def wait(self, timeout: float | None = None) -> int:  # noqa: ARG002
        if self._returncode is None:
            self._returncode = self._returncode_on_eof
        return self._returncode


class TestArtifactVerification(unittest.TestCase):
    def test_valid_artifact_passes_preflight(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            bundle = _create_valid_bundle(Path(tmp))
            verified = qemu_smoke.verify_artifact_bundle(bundle)
            self.assertEqual(verified.build_id, "build-20261221-test01")
            self.assertEqual(verified.manifest["target"], "virtual-x86_64")
            self.assertIn("kernel", verified.file_hashes)
            self.assertIn("initramfs", verified.file_hashes)
            self.assertIn("rootfs.ext4", verified.file_hashes)

    def test_valid_bundle_with_metadata_in_manifest_passes(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            bundle = _create_valid_bundle(
                Path(tmp),
                build_id="build-20261221-fullmanifest",
                include_metadata_in_manifest=True,
            )
            verified = qemu_smoke.verify_artifact_bundle(bundle)
            self.assertEqual(verified.build_id, "build-20261221-fullmanifest")

    def test_tampered_digest_rejected_before_qemu_launch(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            bundle = _create_valid_bundle(Path(tmp))
            (bundle / "rootfs.ext4").write_bytes(b"TAMPERED-TEST-ROOTFS-EXT4-DATA-X-BOOTAB")

            called = []

            def fail_if_called(*args, **kwargs):
                called.append((args, kwargs))
                raise AssertionError("QEMU must NOT be launched for tampered artifact")

            code, result = qemu_smoke.run_smoke_test(
                artifact_dir=bundle,
                qemu_bin=sys.executable,
                popen_factory=fail_if_called,
                simulated=True,
            )
            self.assertEqual(code, qemu_smoke.EXIT_BAD_ARTIFACT)
            self.assertEqual(result["status"], qemu_smoke.STATUS_BAD_ARTIFACT)
            self.assertFalse(result["qemu_launched"])
            self.assertEqual(called, [])

    def test_missing_file_rejected_before_qemu_launch(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            bundle = _create_valid_bundle(Path(tmp))
            (bundle / "initramfs").unlink()

            called = []

            def fail_if_called(*args, **kwargs):
                called.append(args)
                raise AssertionError("QEMU must NOT be launched when file is missing")

            code, result = qemu_smoke.run_smoke_test(
                artifact_dir=bundle,
                qemu_bin=sys.executable,
                popen_factory=fail_if_called,
                simulated=True,
            )
            self.assertEqual(code, qemu_smoke.EXIT_BAD_ARTIFACT)
            self.assertEqual(result["status"], qemu_smoke.STATUS_BAD_ARTIFACT)
            self.assertFalse(result["qemu_launched"])
            self.assertEqual(called, [])

    def test_extra_boot_payload_rejected(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            bundle = _create_valid_bundle(Path(tmp))
            (bundle / "extra-kernel").write_bytes(b"unexpected")
            with self.assertRaises(qemu_smoke.ArtifactValidationError):
                qemu_smoke.verify_artifact_bundle(bundle)

    def test_path_traversal_rejected_in_manifest_and_sums(self) -> None:
        for bad_name in ("../kernel", "/etc/passwd", "sub/kernel", "C:\\Windows\\cmd.exe", "./kernel"):
            with self.subTest(bad_name=bad_name):
                with tempfile.TemporaryDirectory() as tmp:
                    bundle = _create_valid_bundle(
                        Path(tmp),
                        manifest_overrides={
                            "files": [
                                {"name": bad_name, "size_bytes": 10, "sha256": "b" * 64},
                                {"name": "initramfs", "size_bytes": 10, "sha256": "b" * 64},
                                {"name": "rootfs.ext4", "size_bytes": 10, "sha256": "b" * 64},
                            ]
                        },
                    )
                    with self.assertRaises(qemu_smoke.ArtifactValidationError):
                        qemu_smoke.verify_artifact_bundle(bundle)

        with tempfile.TemporaryDirectory() as tmp:
            bundle = _create_valid_bundle(Path(tmp))
            sums_path = bundle / "SHA256SUMS"
            sums_path.write_text(
                sums_path.read_text(encoding="utf-8") + f"{'c' * 64}  ../escape\n",
                encoding="utf-8",
            )
            with self.assertRaises(qemu_smoke.ArtifactValidationError):
                qemu_smoke.verify_artifact_bundle(bundle)

    def test_wrong_target_and_arch_rejected(self) -> None:
        cases = (
            {"target": "tablet-tbx304l"},
            {"architecture": "aarch64"},
            {"debian_arch": "arm64"},
            {"boot_method": "android-bootimg"},
            {"build_id": "bad id:with colon"},
            {"source_lock_sha256": "<computed>"},
        )
        for override in cases:
            with self.subTest(override=override):
                with tempfile.TemporaryDirectory() as tmp:
                    bundle = _create_valid_bundle(Path(tmp))
                    manifest = json.loads((bundle / "manifest.json").read_text(encoding="utf-8"))
                    manifest.update(override)
                    manifest_bytes = (json.dumps(manifest, indent=2) + "\n").encode("utf-8")
                    (bundle / "manifest.json").write_bytes(manifest_bytes)
                    # Update SHA256SUMS for manifest.json so failure is strictly schema/target check.
                    sums = []
                    for name in ("kernel", "initramfs", "rootfs.ext4", "manifest.json"):
                        sums.append(
                            f"{_sha256_bytes((bundle / name).read_bytes())}  {name}"
                        )
                    (bundle / "SHA256SUMS").write_text("\n".join(sums) + "\n", encoding="utf-8")

                    with self.assertRaises(qemu_smoke.ArtifactValidationError):
                        qemu_smoke.verify_artifact_bundle(bundle)

    def test_profile_field_allows_console_desktop_and_rejects_invalid(self) -> None:
        for profile in ("console", "desktop"):
            with self.subTest(profile=profile):
                with tempfile.TemporaryDirectory() as tmp:
                    bundle = _create_valid_bundle(
                        Path(tmp),
                        manifest_overrides={"profile": profile},
                    )
                    verified = qemu_smoke.verify_artifact_bundle(bundle)
                    self.assertEqual(verified.manifest["profile"], profile)

        for bad_profile in ("tablet", "gnome", 123, ""):
            with self.subTest(bad_profile=bad_profile):
                with tempfile.TemporaryDirectory() as tmp:
                    bundle = _create_valid_bundle(
                        Path(tmp),
                        manifest_overrides={"profile": bad_profile},
                    )
                    with self.assertRaises(qemu_smoke.ArtifactValidationError):
                        qemu_smoke.verify_artifact_bundle(bundle)

    def test_duplicate_names_and_json_keys_rejected(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            bundle = _create_valid_bundle(Path(tmp))
            manifest = json.loads((bundle / "manifest.json").read_text(encoding="utf-8"))
            dup = dict(manifest["files"][0])
            dup["name"] = "Kernel"
            manifest["files"].append(dup)
            (bundle / "manifest.json").write_text(json.dumps(manifest), encoding="utf-8")
            with self.assertRaises(qemu_smoke.ArtifactValidationError):
                qemu_smoke.verify_artifact_bundle(bundle)

        with tempfile.TemporaryDirectory() as tmp:
            bundle = _create_valid_bundle(Path(tmp))
            (bundle / "manifest.json").write_text(
                '{"schema_version": 1, "schema_version": 1, "target": "virtual-x86_64"}',
                encoding="utf-8",
            )
            with self.assertRaises(qemu_smoke.ArtifactValidationError):
                qemu_smoke.verify_artifact_bundle(bundle)

    def test_size_mismatch_rejected(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            bundle = _create_valid_bundle(Path(tmp))
            manifest = json.loads((bundle / "manifest.json").read_text(encoding="utf-8"))
            manifest["files"][0]["size_bytes"] += 1
            manifest_bytes = (json.dumps(manifest, indent=2) + "\n").encode("utf-8")
            (bundle / "manifest.json").write_bytes(manifest_bytes)
            sums = [
                f"{_sha256_bytes((bundle / name).read_bytes())}  {name}"
                for name in ("kernel", "initramfs", "rootfs.ext4", "manifest.json")
            ]
            (bundle / "SHA256SUMS").write_text("\n".join(sums) + "\n", encoding="utf-8")
            with self.assertRaises(qemu_smoke.ArtifactValidationError):
                qemu_smoke.verify_artifact_bundle(bundle)


class TestSerialClassifier(unittest.TestCase):
    def test_valid_marker_passes(self) -> None:
        res = qemu_smoke.classify_serial_output(
            "booting...\nCYBERDECK_BOOT_OK:build-123\n",
            "build-123",
        )
        self.assertEqual(res.status, qemu_smoke.STATUS_PASS)
        self.assertEqual(res.observed_build_id, "build-123")

    def test_mismatched_build_id_rejected(self) -> None:
        res = qemu_smoke.classify_serial_output(
            "CYBERDECK_BOOT_OK:other-build\n",
            "build-123",
        )
        self.assertEqual(res.status, qemu_smoke.STATUS_BAD_ARTIFACT)
        self.assertEqual(res.observed_build_id, "other-build")

    def test_trailing_suffix_treated_as_mismatch(self) -> None:
        res = qemu_smoke.classify_serial_output(
            "CYBERDECK_BOOT_OK:build-123!extra\n",
            "build-123",
        )
        self.assertEqual(res.status, qemu_smoke.STATUS_BAD_ARTIFACT)

    def test_kernel_panic_detected(self) -> None:
        res = qemu_smoke.classify_serial_output(
            "[    1.234] Kernel panic - not syncing: Attempted to kill init!\nCYBERDECK_BOOT_OK:build-123\n",
            "build-123",
        )
        self.assertEqual(res.status, qemu_smoke.STATUS_KERNEL_PANIC)

    def test_emergency_shell_detected(self) -> None:
        res = qemu_smoke.classify_serial_output(
            "You are in emergency mode. After logging in, type \"journalctl -xb\".\n",
            "build-123",
        )
        self.assertEqual(res.status, qemu_smoke.STATUS_EMERGENCY_SHELL)

    def test_root_mount_fail_detected(self) -> None:
        for sample in (
            'VFS: Cannot open root device "vda" or unknown-block(0,0): error -6\n',
            "ALERT!  /dev/vda does not exist. Dropping to a shell!\n",
            "Unable to mount root fs on unknown-block(254,0)\n",
        ):
            with self.subTest(sample=sample):
                res = qemu_smoke.classify_serial_output(sample, "build-123")
                self.assertEqual(res.status, qemu_smoke.STATUS_ROOT_MOUNT_FAIL)

    def test_timeout_detected(self) -> None:
        res = qemu_smoke.classify_serial_output(
            "[    0.500] Linux version 6.x\n",
            "build-123",
            timed_out=True,
        )
        self.assertEqual(res.status, qemu_smoke.STATUS_TIMEOUT)

    def test_early_exit_detected(self) -> None:
        res = qemu_smoke.classify_serial_output(
            "[    0.100] SeaBIOS started\n",
            "build-123",
            timed_out=False,
            exit_code=1,
        )
        self.assertEqual(res.status, qemu_smoke.STATUS_EARLY_EXIT)

    def test_guest_boot_fail_marker_detected(self) -> None:
        res = qemu_smoke.classify_serial_output(
            "CYBERDECK_BOOT_FAIL:dbus_not_active\n",
            "build-123",
        )
        self.assertEqual(res.status, qemu_smoke.STATUS_EARLY_EXIT)
        self.assertIn("dbus_not_active", res.reason)

    def test_marker_prefix_phase04_and_phase05_and_allowlist(self) -> None:
        expected = "virtual-x86_64-20261221T100000Z-abcdef012345"
        for ok_prefix, fail_prefix in (
            ("CYBERDECK_PHASE04_OK", "CYBERDECK_PHASE04_FAIL"),
            ("CYBERDECK_PHASE05_OK", "CYBERDECK_PHASE05_FAIL"),
        ):
            with self.subTest(prefix=ok_prefix):
                ok_res = qemu_smoke.classify_serial_output(
                    f"{ok_prefix}:{expected}[   12.345678] drm\r\n",
                    expected,
                    marker_prefix=ok_prefix,
                )
                self.assertEqual(ok_res.status, qemu_smoke.STATUS_PASS)
                self.assertEqual(ok_res.observed_build_id, expected)
                self.assertIn(ok_prefix, ok_res.reason)

                fail_res = qemu_smoke.classify_serial_output(
                    f"{fail_prefix}:daemon_down \n",
                    expected,
                    marker_prefix=ok_prefix,
                )
                self.assertEqual(fail_res.status, qemu_smoke.STATUS_EARLY_EXIT)
                self.assertIn(fail_prefix, fail_res.reason)
                self.assertIn("daemon_down", fail_res.reason)

                wrong_id = qemu_smoke.classify_serial_output(
                    f"{ok_prefix}:wrong-build \n",
                    expected,
                    marker_prefix=ok_prefix,
                )
                self.assertEqual(wrong_id.status, qemu_smoke.STATUS_BAD_ARTIFACT)

                # Cross-prefix isolation: BOOT_OK must not satisfy PHASE04/05.
                wrong_prefix = qemu_smoke.classify_serial_output(
                    f"CYBERDECK_BOOT_OK:{expected} \n",
                    expected,
                    marker_prefix=ok_prefix,
                )
                self.assertEqual(wrong_prefix.status, qemu_smoke.STATUS_EARLY_EXIT)

        with self.assertRaises(ValueError):
            qemu_smoke.classify_serial_output(
                "CYBERDECK_CUSTOM_OK:build-1\n",
                "build-1",
                marker_prefix="CYBERDECK_CUSTOM_OK",
            )

        with tempfile.TemporaryDirectory() as tmp:
            bundle = _create_valid_bundle(Path(tmp))
            with self.assertRaises(SystemExit) as ctx:
                qemu_smoke.main(
                    [
                        "--verify-only",
                        "--artifact-dir",
                        str(bundle),
                        "--marker-prefix",
                        "CYBERDECK_INVALID_OK",
                    ]
                )
            self.assertEqual(ctx.exception.code, 2)


class TestCommandBuilder(unittest.TestCase):
    def test_build_command_escapes_commas_and_disables_net(self) -> None:
        cmd = qemu_smoke.build_qemu_command(
            qemu_bin="qemu-system-x86_64",
            kernel_path=Path("/tmp/dir with spaces/kernel"),
            initrd_path=Path("/tmp/dir with spaces/initramfs"),
            drive_path=Path("/tmp/a,b/rootfs.ext4"),
            drive_format="raw",
        )
        self.assertIn("-nic", cmd)
        self.assertEqual(cmd[cmd.index("-nic") + 1], "none")
        self.assertIn("-no-reboot", cmd)
        self.assertNotIn("-qmp", cmd)
        self.assertNotIn("-device", cmd)
        drive_val = cmd[cmd.index("-drive") + 1]
        self.assertIn("a,,b", drive_val)
        self.assertIn("format=raw,if=virtio", drive_val)

    def test_build_command_graphics_devices_and_qmp(self) -> None:
        virtio_cmd = qemu_smoke.build_qemu_command(
            qemu_bin="qemu-system-x86_64",
            kernel_path=Path("kernel"),
            initrd_path=Path("initramfs"),
            drive_path=Path("rootfs.ext4"),
            graphics_device="virtio-vga",
            qmp_arg="unix:/tmp/cdqmp-test/qmp.sock,server=on,wait=off",
        )
        self.assertEqual(
            virtio_cmd[virtio_cmd.index("-device") + 1],
            "virtio-vga,edid=on,xres=1280,yres=800",
        )
        self.assertEqual(
            virtio_cmd[virtio_cmd.index("-qmp") + 1],
            "unix:/tmp/cdqmp-test/qmp.sock,server=on,wait=off",
        )

        std_cmd = qemu_smoke.build_qemu_command(
            qemu_bin="qemu-system-x86_64",
            kernel_path=Path("kernel"),
            initrd_path=Path("initramfs"),
            drive_path=Path("rootfs.ext4"),
            graphics_device="std",
        )
        self.assertEqual(std_cmd[std_cmd.index("-vga") + 1], "std")
        self.assertNotIn("-device", std_cmd)

        with self.assertRaises(ValueError):
            qemu_smoke.build_qemu_command(
                qemu_bin="qemu-system-x86_64",
                kernel_path=Path("kernel"),
                initrd_path=Path("initramfs"),
                drive_path=Path("rootfs.ext4"),
                graphics_device="qxl",
            )

        with self.assertRaises(ValueError):
            qemu_smoke.build_qemu_command(
                qemu_bin="qemu-system-x86_64",
                kernel_path=Path("kernel"),
                initrd_path=Path("initramfs"),
                drive_path=Path("rootfs.ext4"),
                qmp_arg="tcp:0.0.0.0:4444\n",
            )

    def test_build_command_rejects_unsafe_smoke_arg(self) -> None:
        with self.assertRaises(ValueError):
            qemu_smoke.build_qemu_command(
                qemu_bin="qemu-system-x86_64",
                kernel_path=Path("kernel"),
                initrd_path=Path("initramfs"),
                drive_path=Path("rootfs.ext4"),
                smoke_arg="cyberdeck.smoke=1; rm -rf /",
            )


class TestMockedSubprocessLauncher(unittest.TestCase):
    """Unit-test simulations using fake Popen (NOT real QEMU boot evidence)."""

    def test_simulated_pass_terminates_cleanly_and_preserves_hashes(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp) / "dir with spaces"
            bundle = _create_valid_bundle(root, build_id="sim-pass-01")
            serial_log = Path(tmp) / "out" / "vm-serial.log"
            json_out = Path(tmp) / "out" / "smoke-result.json"
            captured_cmds: list[list[str]] = []
            captured_kwargs: list[dict] = []
            procs: list[_FakeQemuProcess] = []

            def fake_popen(cmd, **kwargs):
                captured_cmds.append(list(cmd))
                captured_kwargs.append(dict(kwargs))
                proc = _FakeQemuProcess(
                    [b"[    0.1] booting\n", b"CYBERDECK_BOOT_OK:sim-pass-01\n"],
                    block_forever=True,
                )
                procs.append(proc)
                return proc

            code, result = qemu_smoke.run_smoke_test(
                artifact_dir=bundle,
                qemu_bin=sys.executable,
                disk_mode="copy",
                serial_log_path=serial_log,
                json_out_path=json_out,
                popen_factory=fake_popen,
                simulated=True,
            )
            self.assertEqual(code, qemu_smoke.EXIT_PASS)
            self.assertEqual(result["status"], qemu_smoke.STATUS_PASS)
            self.assertTrue(result["simulated"])
            self.assertTrue(result["qemu_launched"])
            self.assertTrue(result["source_integrity_preserved"])
            self.assertTrue(procs[0].terminated)
            self.assertFalse(captured_kwargs[0]["shell"])

            # Verify disposable copy path was passed, NOT the original artifact_dir rootfs.
            cmd = captured_cmds[0]
            drive_arg = cmd[cmd.index("-drive") + 1]
            self.assertNotIn(str(bundle), drive_arg)
            self.assertIn("format=raw,if=virtio", drive_arg)
            self.assertTrue(serial_log.exists())
            self.assertTrue(json_out.exists())
            saved = json.loads(json_out.read_text(encoding="utf-8"))
            self.assertEqual(saved["status"], "PASS")
            self.assertTrue(saved["simulated"])

    def test_simulated_split_chunk_marker_passes(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            bundle = _create_valid_bundle(Path(tmp), build_id="sim-split-chunk-01")
            procs: list[_FakeQemuProcess] = []

            def fake_popen(cmd, **kwargs):  # noqa: ARG001
                proc = _FakeQemuProcess(
                    [b"CYBERDECK_BOOT_OK:sim-split", b"-chunk-01\n"],
                    block_forever=True,
                )
                procs.append(proc)
                return proc

            code, result = qemu_smoke.run_smoke_test(
                artifact_dir=bundle,
                qemu_bin=sys.executable,
                disk_mode="copy",
                popen_factory=fake_popen,
                simulated=True,
            )
            self.assertEqual(code, qemu_smoke.EXIT_PASS)
            self.assertEqual(result["status"], qemu_smoke.STATUS_PASS)
            self.assertTrue(procs[0].terminated)

    def test_printk_timestamp_interleaving_preserves_exact_build_id(self) -> None:
        expected = "virtual-x86_64-20261221T025947Z-015e2858cca5"
        # Exact interleaved line observed in run 50717902840 vm-serial.log.
        interleaved = (
            f"[   14.758602] smoke-test.sh[354]: CYBERDECK_BOOT_OK:{expected}"
            "[   14.786562] [drm] Initialized bochs-drm 1.0.0 for 0000:00:01.0 on minor 0\r\n"
        )
        ok_eof = qemu_smoke.classify_serial_output(interleaved, expected, stream_eof=True)
        self.assertEqual(ok_eof.status, qemu_smoke.STATUS_PASS)
        self.assertEqual(ok_eof.observed_build_id, expected)
        ok_live = qemu_smoke.classify_serial_output(interleaved, expected, stream_eof=False)
        self.assertEqual(ok_live.status, qemu_smoke.STATUS_PASS)
        self.assertEqual(ok_live.observed_build_id, expected)

        # Negative cases MUST still fail closed (zero weakening of build_id matching).
        for bad_line, bad_id in (
            (f"CYBERDECK_BOOT_OK:{expected}[\r\n", f"{expected}["),
            (f"CYBERDECK_BOOT_OK:{expected}[garbage]\r\n", f"{expected}[garbage]"),
            (f"CYBERDECK_BOOT_OK:{expected}-spoof[   14.786562] drm\r\n", f"{expected}-spoof"),
            (f"CYBERDECK_BOOT_OK:{expected}.extra[   14.786562] drm\r\n", f"{expected}.extra"),
        ):
            res = qemu_smoke.classify_serial_output(bad_line, expected, stream_eof=True)
            self.assertEqual(res.status, qemu_smoke.STATUS_BAD_ARTIFACT, msg=bad_line)
            self.assertEqual(res.observed_build_id, bad_id, msg=bad_line)

        # Split-chunk mid-timestamp must not fire early in live streaming.
        with tempfile.TemporaryDirectory() as tmp:
            bundle = _create_valid_bundle(Path(tmp), build_id=expected)
            procs: list[_FakeQemuProcess] = []

            def fake_popen(cmd, **kwargs):  # noqa: ARG001
                proc = _FakeQemuProcess(
                    [
                        f"CYBERDECK_BOOT_OK:{expected}[   14.7".encode("utf-8"),
                        b"86562] [drm] Initialized bochs-drm\r\n",
                    ],
                    block_forever=True,
                )
                procs.append(proc)
                return proc

            code, result = qemu_smoke.run_smoke_test(
                artifact_dir=bundle,
                qemu_bin=sys.executable,
                disk_mode="copy",
                popen_factory=fake_popen,
                simulated=True,
            )
            self.assertEqual(code, qemu_smoke.EXIT_PASS)
            self.assertEqual(result["status"], qemu_smoke.STATUS_PASS)
            self.assertEqual(result["observed_build_id"], expected)
            self.assertTrue(procs[0].terminated)

        # Guest fail marker interleaved with printk timestamp is also parsed cleanly.
        fail_res = qemu_smoke.classify_serial_output(
            "CYBERDECK_BOOT_FAIL:udevd_not_active[   14.786562] kernel msg\r\n",
            expected,
            stream_eof=False,
        )
        self.assertEqual(fail_res.status, qemu_smoke.STATUS_EARLY_EXIT)
        self.assertIn("udevd_not_active", fail_res.reason)

    def test_simulated_guest_fail_marker_stops_early(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            bundle = _create_valid_bundle(Path(tmp), build_id="sim-fail-01")
            procs: list[_FakeQemuProcess] = []

            def fake_popen(cmd, **kwargs):  # noqa: ARG001
                proc = _FakeQemuProcess(
                    [b"CYBERDECK_BOOT_FAIL:udevd_not_active\n"],
                    block_forever=True,
                )
                procs.append(proc)
                return proc

            code, result = qemu_smoke.run_smoke_test(
                artifact_dir=bundle,
                qemu_bin=sys.executable,
                disk_mode="copy",
                popen_factory=fake_popen,
                simulated=True,
            )
            self.assertEqual(code, qemu_smoke.EXIT_BOOT_FAILURE)
            self.assertEqual(result["status"], qemu_smoke.STATUS_EARLY_EXIT)
            self.assertIn("udevd_not_active", result["reason"])
            self.assertTrue(procs[0].terminated)

    def test_simulated_overlay_mode_invokes_qemu_img_safely(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            bundle = _create_valid_bundle(Path(tmp), build_id="sim-overlay-01")
            img_calls: list[list[str]] = []
            qemu_cmds: list[list[str]] = []

            def fake_run(cmd, **kwargs):  # noqa: ARG001
                img_calls.append(list(cmd))
                Path(cmd[-1]).write_bytes(b"FAKE-QCOW2-OVERLAY")
                return subprocess.CompletedProcess(cmd, 0, stdout="", stderr="")

            def fake_popen(cmd, **kwargs):  # noqa: ARG001
                qemu_cmds.append(list(cmd))
                return _FakeQemuProcess([b"CYBERDECK_BOOT_OK:sim-overlay-01\n"])

            code, result = qemu_smoke.run_smoke_test(
                artifact_dir=bundle,
                qemu_bin=sys.executable,
                qemu_img_bin=sys.executable,
                disk_mode="overlay",
                popen_factory=fake_popen,
                run_cmd=fake_run,
                simulated=True,
            )
            self.assertEqual(code, qemu_smoke.EXIT_PASS)
            self.assertEqual(result["disk_mode"], "overlay")
            self.assertEqual(result["drive_format"], "qcow2")
            self.assertEqual(len(img_calls), 1)
            self.assertEqual(img_calls[0][1:6], ["create", "-f", "qcow2", "-F", "raw"])
            self.assertIn("format=qcow2,if=virtio", qemu_cmds[0][qemu_cmds[0].index("-drive") + 1])

    def test_simulated_timeout_terminates_process(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            bundle = _create_valid_bundle(Path(tmp), build_id="sim-timeout-01")
            procs: list[_FakeQemuProcess] = []

            def fake_popen(cmd, **kwargs):  # noqa: ARG001
                proc = _FakeQemuProcess([b"booting...\n"], block_forever=True)
                procs.append(proc)
                return proc

            code, result = qemu_smoke.run_smoke_test(
                artifact_dir=bundle,
                qemu_bin=sys.executable,
                disk_mode="copy",
                timeout_seconds=0.3,
                popen_factory=fake_popen,
                simulated=True,
            )
            self.assertEqual(code, qemu_smoke.EXIT_BOOT_FAILURE)
            self.assertEqual(result["status"], qemu_smoke.STATUS_TIMEOUT)
            self.assertTrue(procs[0].terminated)
            self.assertTrue(result["source_integrity_preserved"])

    def test_simulated_mismatched_marker_fails_closed(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            bundle = _create_valid_bundle(Path(tmp), build_id="sim-expected-01")

            def fake_popen(cmd, **kwargs):  # noqa: ARG001
                return _FakeQemuProcess([b"CYBERDECK_BOOT_OK:sim-wrong-99\n"], block_forever=True)

            code, result = qemu_smoke.run_smoke_test(
                artifact_dir=bundle,
                qemu_bin=sys.executable,
                disk_mode="copy",
                popen_factory=fake_popen,
                simulated=True,
            )
            self.assertEqual(code, qemu_smoke.EXIT_BAD_ARTIFACT)
            self.assertEqual(result["status"], qemu_smoke.STATUS_BAD_ARTIFACT)
            self.assertEqual(result["observed_build_id"], "sim-wrong-99")

    def test_simulated_source_mutation_detected(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            bundle = _create_valid_bundle(Path(tmp), build_id="sim-mutate-01")

            def mutate_source() -> None:
                (bundle / "rootfs.ext4").write_bytes(b"MUTATED-DURING-RUN")

            def fake_popen(cmd, **kwargs):  # noqa: ARG001
                return _FakeQemuProcess(
                    [b"CYBERDECK_BOOT_OK:sim-mutate-01\n"],
                    on_start=mutate_source,
                )

            code, result = qemu_smoke.run_smoke_test(
                artifact_dir=bundle,
                qemu_bin=sys.executable,
                disk_mode="copy",
                popen_factory=fake_popen,
                simulated=True,
            )
            self.assertEqual(code, qemu_smoke.EXIT_BAD_ARTIFACT)
            self.assertEqual(result["status"], qemu_smoke.STATUS_BAD_ARTIFACT)
            self.assertFalse(result["source_integrity_preserved"])
            self.assertTrue(result["integrity_errors"])

    def test_bounded_log_capture_still_detects_marker_in_tail(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            bundle = _create_valid_bundle(Path(tmp), build_id="sim-trunc-01")
            serial_log = Path(tmp) / "vm-serial.log"
            noisy = b"X" * 2048

            def fake_popen(cmd, **kwargs):  # noqa: ARG001
                return _FakeQemuProcess([noisy, noisy, b"\nCYBERDECK_BOOT_OK:sim-trunc-01\n"])

            code, result = qemu_smoke.run_smoke_test(
                artifact_dir=bundle,
                qemu_bin=sys.executable,
                disk_mode="copy",
                max_log_bytes=1024,
                serial_log_path=serial_log,
                popen_factory=fake_popen,
                simulated=True,
            )
            self.assertEqual(code, qemu_smoke.EXIT_PASS)
            self.assertTrue(result["log_truncated"])
            self.assertEqual(result["log_bytes_captured"], 1024)
            self.assertGreater(result["log_bytes_total"], 1024)
            self.assertIn("log truncated", serial_log.read_text(encoding="utf-8"))

    def test_cli_missing_dir_fails_closed(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            missing = Path(tmp) / "does-not-exist"
            code = qemu_smoke.main(["--verify-only", "--artifact-dir", str(missing), "--json"])
            self.assertEqual(code, qemu_smoke.EXIT_BAD_ARTIFACT)

    def test_simulated_phase05_screendump_success_and_error(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            bundle = _create_valid_bundle(
                Path(tmp),
                build_id="sim-p05-01",
                manifest_overrides={"profile": "desktop"},
            )
            dump_path = Path(tmp) / "screens" / "desktop-1280x800.ppm"
            captured_cmds: list[list[str]] = []

            class _FakeQmpOk:
                qmp_arg = "tcp:127.0.0.1:12345,server=off"

                def __enter__(self):
                    return self

                def __exit__(self, exc_type, exc, tb):
                    return None

                def capture_screendump(self, output_path: Path, timeout_seconds: float = 5.0) -> str:
                    output_path.parent.mkdir(parents=True, exist_ok=True)
                    output_path.write_bytes(b"P6\n1 1\n255\n\x00\x00\x00")
                    return str(output_path.resolve())

            def fake_popen(cmd, **kwargs):  # noqa: ARG001
                captured_cmds.append(list(cmd))
                return _FakeQemuProcess(
                    [b"CYBERDECK_PHASE05_OK:sim-p05-01 \n"],
                    block_forever=True,
                )

            code, result = qemu_smoke.run_smoke_test(
                artifact_dir=bundle,
                qemu_bin=sys.executable,
                disk_mode="copy",
                marker_prefix="CYBERDECK_PHASE05_OK",
                graphics_device="virtio-vga",
                capture_screendump_path=dump_path,
                screendump_delay_seconds=0.0,
                qmp_session_factory=_FakeQmpOk,
                popen_factory=fake_popen,
                simulated=True,
            )
            self.assertEqual(code, qemu_smoke.EXIT_PASS)
            self.assertEqual(result["marker_prefix"], "CYBERDECK_PHASE05_OK")
            self.assertEqual(result["graphics_device"], "virtio-vga")
            self.assertEqual(result["screendump_path"], str(dump_path.resolve()))
            self.assertIsNone(result["screendump_error"])
            self.assertEqual(
                captured_cmds[0][captured_cmds[0].index("-device") + 1],
                "virtio-vga,edid=on,xres=1280,yres=800",
            )
            self.assertIn("-qmp", captured_cmds[0])

            class _FakeQmpFail:
                qmp_arg = "tcp:127.0.0.1:12346,server=off"

                def __enter__(self):
                    return self

                def __exit__(self, exc_type, exc, tb):
                    return None

                def capture_screendump(self, output_path: Path, timeout_seconds: float = 5.0) -> str:
                    raise TimeoutError("mock qmp timeout")

            code_err, result_err = qemu_smoke.run_smoke_test(
                artifact_dir=bundle,
                qemu_bin=sys.executable,
                disk_mode="copy",
                marker_prefix="CYBERDECK_PHASE05_OK",
                graphics_device="virtio-vga",
                capture_screendump_path=Path(tmp) / "missing.ppm",
                screendump_delay_seconds=0.0,
                qmp_session_factory=_FakeQmpFail,
                popen_factory=fake_popen,
                simulated=True,
            )
            self.assertEqual(code_err, qemu_smoke.EXIT_PASS)
            self.assertIsNone(result_err["screendump_path"])
            self.assertIn("mock qmp timeout", result_err["screendump_error"])

    def test_dry_run_with_screendump_emits_local_only_qmp(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            bundle = _create_valid_bundle(Path(tmp), manifest_overrides={"profile": "desktop"})
            code, result = qemu_smoke.run_smoke_test(
                artifact_dir=bundle,
                qemu_bin=sys.executable,
                dry_run=True,
                graphics_device="virtio-vga",
                marker_prefix="CYBERDECK_PHASE05_OK",
                capture_screendump_path=Path(tmp) / "desktop.ppm",
                simulated=True,
            )
            self.assertEqual(code, qemu_smoke.EXIT_PASS)
            cmd = result["qemu_command"]
            self.assertIn("-qmp", cmd)
            qmp_val = cmd[cmd.index("-qmp") + 1]
            self.assertTrue(
                qmp_val.startswith("unix:") or qmp_val.startswith("tcp:127.0.0.1:"),
                msg=qmp_val,
            )

    def test_local_qmp_session_loopback_wire_protocol(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            out_ppm = Path(tmp) / "frame.ppm"
            received_cmds: list[dict] = []
            with qemu_smoke._LocalQmpSession() as session:
                self.assertTrue(
                    session.qmp_arg.startswith("tcp:127.0.0.1:")
                    or session.qmp_arg.startswith("unix:")
                )
                if session.qmp_arg.startswith("tcp:127.0.0.1:"):
                    port = int(session.qmp_arg.split(":")[2].split(",")[0])

                    def mock_qemu_qmp_client() -> None:
                        with socket.create_connection(("127.0.0.1", port), timeout=3.0) as sock:
                            sock.sendall(
                                b'{"QMP":{"version":{"qemu":{"major":11,"minor":2,"micro":0}},"capabilities":[]}}\r\n'
                            )
                            buf = sock.makefile("rb")
                            cap = json.loads(buf.readline().decode("utf-8"))
                            received_cmds.append(cap)
                            sock.sendall(b'{"event":"RESET","data":{"guest":false}}\r\n')
                            sock.sendall(b'{"return":{}}\r\n')
                            dump = json.loads(buf.readline().decode("utf-8"))
                            received_cmds.append(dump)
                            Path(dump["arguments"]["filename"]).write_bytes(
                                b"P6\n1 1\n255\n\x01\x02\x03"
                            )
                            sock.sendall(b'{"return":{}}\r\n')

                    t = threading.Thread(target=mock_qemu_qmp_client, daemon=True)
                    t.start()
                    saved = session.capture_screendump(out_ppm, timeout_seconds=3.0)
                    t.join(timeout=3.0)
                    self.assertEqual(saved, str(out_ppm.resolve()))
                    self.assertTrue(out_ppm.is_file())
                    self.assertEqual(received_cmds[0]["execute"], "qmp_capabilities")
                    self.assertEqual(received_cmds[1]["execute"], "screendump")


@unittest.skipUnless(os.name == "nt", "Windows PowerShell 5.1 launcher tests")
class TestStartVirtualPs1(unittest.TestCase):
    SCRIPT = REPO_ROOT / "scripts" / "windows" / "Start-Virtual.ps1"

    def _run_ps(self, command: str) -> subprocess.CompletedProcess[str]:
        return subprocess.run(
            ["powershell.exe", "-NoProfile", "-ExecutionPolicy", "Bypass", "-Command", command],
            capture_output=True,
            text=True,
            timeout=30,
            check=False,
        )

    def test_ast_parse_ascii_crlf_and_security_guards(self) -> None:
        raw = self.SCRIPT.read_bytes()
        self.assertTrue(all(b < 128 for b in raw), "Start-Virtual.ps1 must be pure ASCII")
        self.assertNotIn(b"\n", raw.replace(b"\r\n", b""), "Start-Virtual.ps1 must use CRLF")
        text = raw.decode("ascii")
        for token in (
            "ZeroFreeBSTR",
            "passwd -6 -stdin",
            "icacls.exe",
            ":(R,W,D)",
            "Remove-DevAuthDiskImage",
            "format=raw,if=none,id=cddevauth0,readonly=on",
            "virtio-blk-pci,drive=cddevauth0,serial=cddevauth",
            "cyberdeck.dev_login=1",
            "cyberdeck.console=1",
            "loglevel=3 quiet systemd.show_status=auto",
            "virtio-vga,edid=on,xres=",
        ):
            self.assertIn(token, text)

        escaped = str(self.SCRIPT).replace("'", "''")
        ast_proc = self._run_ps(
            f"$t=$null; $e=$null; [void][System.Management.Automation.Language.Parser]::ParseFile('{escaped}', [ref]$t, [ref]$e); "
            "if ($e.Count -ne 0) { $e | ForEach-Object { Write-Output $_.ToString() }; exit 1 }; "
            "Write-Output ('AST_OK:' + $t.Count)"
        )
        self.assertEqual(ast_proc.returncode, 0, msg=ast_proc.stdout + ast_proc.stderr)
        self.assertIn("AST_OK:", ast_proc.stdout)

    def test_dry_run_flags_and_no_prompt_for_dev_login(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            bundle = _create_valid_bundle(
                Path(tmp) / "dir, with spaces",
                build_id="ps-dryrun-01",
                manifest_overrides={"profile": "desktop"},
            )
            serial_log = Path(tmp) / "logs, space" / "serial.log"
            script_esc = str(self.SCRIPT).replace("'", "''")
            bundle_esc = str(bundle).replace("'", "''")
            log_esc = str(serial_log).replace("'", "''")

            gui_proc = self._run_ps(
                f"& '{script_esc}' -DryRun -Mode gui -GraphicsDevice virtio-vga "
                f"-ConfigureDevLogin -ConsoleRecovery -ArtifactDir '{bundle_esc}' -SerialLog '{log_esc}'"
            )
            self.assertEqual(gui_proc.returncode, 0, msg=gui_proc.stdout + gui_proc.stderr)
            out = gui_proc.stdout
            self.assertIn("GraphicsDevice=virtio-vga", out)
            self.assertIn("ConfigureDevLogin=True", out)
            self.assertIn("ConsoleRecovery=True", out)
            self.assertIn("no prompt in -DryRun", out)
            self.assertIn("virtio-vga,edid=on,xres=1280,yres=800", out)
            self.assertIn("console=ttyS0 console=tty0 loglevel=3 quiet systemd.show_status=auto", out)
            self.assertIn("cyberdeck.console=1", out)
            self.assertIn("cyberdeck.dev_login=1", out)
            self.assertIn("format=raw,if=none,id=cddevauth0,readonly=on", out)
            self.assertIn("virtio-blk-pci,drive=cddevauth0,serial=cddevauth", out)
            self.assertLess(out.index("virtio-blk-pci,drive=cdroot"), out.index("virtio-blk-pci,drive=cddevauth0"))
            self.assertIn("dev-auth.raw", out)
            self.assertIn("OpenSSL Found: True", out)
            self.assertIn("logs,, space", out)
            self.assertIn("-nic none", out)
            self.assertIn("-no-reboot", out)

            verbose_proc = self._run_ps(
                f"& '{script_esc}' -DryRun -Mode gui -VerboseConsole -GraphicsDevice std "
                f"-ArtifactDir '{bundle_esc}'"
            )
            self.assertEqual(verbose_proc.returncode, 0, msg=verbose_proc.stdout + verbose_proc.stderr)
            self.assertIn("VerboseConsole=True", verbose_proc.stdout)
            self.assertIn("-vga std", verbose_proc.stdout)
            self.assertNotIn("loglevel=3 quiet", verbose_proc.stdout)

            smoke_proc = self._run_ps(
                f"& '{script_esc}' -DryRun -Mode gui -EnableSmokeArg "
                f"-ArtifactDir '{bundle_esc}'"
            )
            self.assertEqual(smoke_proc.returncode, 0, msg=smoke_proc.stdout + smoke_proc.stderr)
            self.assertIn("cyberdeck.smoke=1", smoke_proc.stdout)
            self.assertNotIn(" quiet ", smoke_proc.stdout)
            self.assertNotIn("loglevel=", smoke_proc.stdout)

            console_proc = self._run_ps(
                f"& '{script_esc}' -DryRun -Mode console -ArtifactDir '{bundle_esc}'"
            )
            self.assertEqual(console_proc.returncode, 0, msg=console_proc.stdout + console_proc.stderr)
            self.assertIn("Display=none", console_proc.stdout)
            self.assertIn("GraphicsDevice=none", console_proc.stdout)
            self.assertNotIn("virtio-vga", console_proc.stdout)
            self.assertNotIn("loglevel=3 quiet", console_proc.stdout)


if __name__ == "__main__":
    unittest.main()
