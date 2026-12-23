#!/usr/bin/env python3
"""Unit tests and reusable bundle auditor for Phase 14A ARM64 tablet rootfs."""

from __future__ import annotations

import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import tempfile
import unittest

try:
    import yaml  # type: ignore
except ImportError:  # pragma: no cover - optional on minimal Windows Python
    yaml = None

REPO_ROOT = Path(__file__).resolve().parents[2]
LOCK_FILE = REPO_ROOT / "config" / "arm64-sources.lock.json"
BUILD_SCRIPT = REPO_ROOT / "scripts" / "linux" / "build-tablet-rootfs.sh"
WORKFLOW_FILE = REPO_ROOT / ".github" / "workflows" / "build-phase14a-arm64.yml"

SHA256_RE = re.compile(r"^[0-9a-f]{64}$")
SHA1_RE = re.compile(r"^[0-9a-f]{40}$")
FORBIDDEN_PKG_RE = re.compile(
    r"^(linux-image(-|$)|grub(-|$)|initramfs-tools(-|$)|gnome(-|$)|kde(-|$)|plasma(-|$)|electron(-|$)|xserver-xorg(-|$))"
)
REQUIRED_BINS = (
    "/usr/bin/cyberdeckd",
    "/usr/bin/cyberdeckctl",
    "/usr/bin/cyberdeck-shell",
)
REQUIRED_ARCHIVE_FILES = (
    "rootfs-tablet-arm64.tar.xz",
    "rootfs-tablet-arm64.squashfs",
    "package-manifest.txt",
)

GIT_BASH_CANDIDATES = (
    Path(r"C:\Program Files\Git\bin\bash.exe"),
    Path(r"C:\Program Files\Git\usr\bin\bash.exe"),
)


class P14AAuditError(ValueError):
    """Raised when a Phase 14A tablet rootfs bundle fails safety or integrity audit."""


def _find_non_wsl_bash() -> str | None:
    if os.name == "nt":
        for candidate in GIT_BASH_CANDIDATES:
            if candidate.is_file():
                return str(candidate)
        return None
    return shutil.which("bash")


def _sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(1024 * 1024), b""):
            h.update(chunk)
    return h.hexdigest()


def _validate_flat_filename(name: str) -> None:
    if (
        not name
        or "/" in name
        or "\\" in name
        or name in (".", "..")
        or name.startswith(".")
        or name.strip() != name
    ):
        raise P14AAuditError(f"Unsafe or non-flat filename: {name!r}")


def audit_p14a_bundle(bundle_dir: Path) -> dict:
    """Validate a Phase 14A output bundle (manifest, SHA256SUMS, binaries, forbidden pkgs)."""
    if not bundle_dir.is_dir():
        raise P14AAuditError(f"Bundle directory does not exist: {bundle_dir}")

    for req in (*REQUIRED_ARCHIVE_FILES, "manifest.json", "SHA256SUMS"):
        p = bundle_dir / req
        if not p.is_file() or p.is_symlink():
            raise P14AAuditError(f"Missing required bundle file: {req}")
        if p.stat().st_size <= 0:
            raise P14AAuditError(f"Bundle file is empty: {req}")

    def reject_dups(pairs: list[tuple[str, object]]) -> dict:
        out: dict = {}
        for k, v in pairs:
            if k in out:
                raise P14AAuditError(f"Duplicate JSON key in manifest.json: {k!r}")
            out[k] = v
        return out

    try:
        manifest = json.loads(
            (bundle_dir / "manifest.json").read_text(encoding="utf-8"),
            object_pairs_hook=reject_dups,
        )
    except Exception as exc:
        raise P14AAuditError(f"Malformed manifest.json: {exc}") from exc

    if manifest.get("schema_version") != 1:
        raise P14AAuditError(f"Unexpected schema_version: {manifest.get('schema_version')!r}")
    if manifest.get("phase") != "14A":
        raise P14AAuditError(f"Unexpected phase: {manifest.get('phase')!r}")
    if manifest.get("target") != "tablet-tbx304l":
        raise P14AAuditError(f"Unexpected target: {manifest.get('target')!r}")
    if manifest.get("architecture") != "aarch64" or manifest.get("debian_arch") != "arm64":
        raise P14AAuditError("Manifest architecture must be aarch64 / arm64")
    if manifest.get("allow_flash") is not False:
        raise P14AAuditError("manifest.allow_flash must be false")
    if manifest.get("hardware_boot") != "NOT_STARTED":
        raise P14AAuditError(f"manifest.hardware_boot must be 'NOT_STARTED', got {manifest.get('hardware_boot')!r}")
    if manifest.get("ci_only") is not True:
        raise P14AAuditError("manifest.ci_only must be true")

    bins = manifest.get("cyberdeck_binaries")
    if not isinstance(bins, list):
        raise P14AAuditError("manifest.cyberdeck_binaries must be a list")
    for req_bin in REQUIRED_BINS:
        if req_bin not in bins:
            raise P14AAuditError(f"Required binary missing from manifest.cyberdeck_binaries: {req_bin}")

    accounts = manifest.get("accounts")
    if not isinstance(accounts, dict) or accounts.get("passwords_locked") is not True:
        raise P14AAuditError("manifest.accounts.passwords_locked must be true")
    if accounts.get("default_shared_password") is not False:
        raise P14AAuditError("manifest.accounts.default_shared_password must be false")

    # Audit package-manifest.txt for forbidden packages and package count consistency.
    pkg_lines = [
        line.strip()
        for line in (bundle_dir / "package-manifest.txt").read_text(encoding="utf-8").splitlines()
        if line.strip()
    ]
    if not pkg_lines:
        raise P14AAuditError("package-manifest.txt is empty")
    if manifest.get("package_count") != len(pkg_lines):
        raise P14AAuditError(
            f"package_count mismatch: manifest={manifest.get('package_count')} actual={len(pkg_lines)}"
        )
    for line in pkg_lines:
        pkg_name = line.split("\t", 1)[0].strip()
        if FORBIDDEN_PKG_RE.match(pkg_name):
            raise P14AAuditError(f"Forbidden package present in tablet rootfs: {pkg_name}")

    # Verify manifest.files entries and actual digests.
    files_meta = manifest.get("files")
    if not isinstance(files_meta, list) or not files_meta:
        raise P14AAuditError("manifest.files must be a non-empty list")
    manifest_hashes: dict[str, str] = {}
    for item in files_meta:
        if not isinstance(item, dict):
            raise P14AAuditError("manifest.files entry must be an object")
        name = item.get("name")
        if not isinstance(name, str):
            raise P14AAuditError("manifest.files entry missing string name")
        _validate_flat_filename(name)
        if name in manifest_hashes:
            raise P14AAuditError(f"Duplicate manifest.files entry: {name}")
        expected_sha = item.get("sha256")
        if not isinstance(expected_sha, str) or not SHA256_RE.fullmatch(expected_sha):
            raise P14AAuditError(f"Invalid SHA-256 in manifest for {name}")
        p = bundle_dir / name
        if not p.is_file() or p.is_symlink():
            raise P14AAuditError(f"File listed in manifest missing: {name}")
        actual_size = p.stat().st_size
        if item.get("size_bytes") != actual_size:
            raise P14AAuditError(f"Size mismatch for {name}: manifest={item.get('size_bytes')} actual={actual_size}")
        actual_sha = _sha256_file(p)
        if actual_sha != expected_sha:
            raise P14AAuditError(f"SHA-256 mismatch for {name}: manifest={expected_sha} actual={actual_sha}")
        manifest_hashes[name] = actual_sha

    for req_arch in REQUIRED_ARCHIVE_FILES:
        if req_arch not in manifest_hashes:
            raise P14AAuditError(f"Required file missing from manifest.files: {req_arch}")

    # Verify SHA256SUMS covers every payload + manifest.json with no extras/duplicates/CRLF.
    sums_raw = (bundle_dir / "SHA256SUMS").read_bytes()
    if b"\r" in sums_raw:
        raise P14AAuditError("SHA256SUMS must use LF line endings")
    sums_map: dict[str, str] = {}
    for line in sums_raw.decode("utf-8").splitlines():
        if not line:
            continue
        parts = line.split("  ", 1)
        if len(parts) != 2:
            raise P14AAuditError(f"Malformed SHA256SUMS line: {line!r}")
        digest, name = parts
        _validate_flat_filename(name)
        if not SHA256_RE.fullmatch(digest):
            raise P14AAuditError(f"Invalid SHA-256 digest in SHA256SUMS for {name}")
        if name in sums_map:
            raise P14AAuditError(f"Duplicate entry in SHA256SUMS: {name}")
        sums_map[name] = digest

    expected_sums_names = set(REQUIRED_ARCHIVE_FILES) | {"manifest.json"}
    missing_sums = expected_sums_names - set(sums_map)
    if missing_sums:
        raise P14AAuditError(f"Missing entries in SHA256SUMS: {sorted(missing_sums)}")
    if "SHA256SUMS" in sums_map:
        raise P14AAuditError("SHA256SUMS must not contain itself")

    for name, digest in sums_map.items():
        p = bundle_dir / name
        if not p.is_file() or p.is_symlink():
            raise P14AAuditError(f"File listed in SHA256SUMS missing: {name}")
        actual_sha = _sha256_file(p)
        if actual_sha != digest:
            raise P14AAuditError(f"SHA256SUMS mismatch for {name}: expected={digest} actual={actual_sha}")

    return {
        "build_id": manifest.get("build_id"),
        "package_count": len(pkg_lines),
        "sizes": manifest.get("sizes"),
        "verified_files": sorted(sums_map),
    }


def _create_synthetic_p14a_bundle(target_dir: Path) -> dict:
    payloads = {
        "rootfs-tablet-arm64.tar.xz": b"SYNTHETIC-TAR-XZ-FIXTURE\n",
        "rootfs-tablet-arm64.squashfs": b"SYNTHETIC-SQUASHFS-FIXTURE\n",
        "package-manifest.txt": (
            "bash\t5.2.37-2+b10\tarm64\t7359\tii \n"
            "cage\t0.2.0-2\tarm64\t80\tii \n"
            "systemd-sysv\t257.13-1~deb13u1\tarm64\t97\tii \n"
        ).encode("utf-8"),
    }
    files_meta = []
    sums_lines = []
    for name, data in payloads.items():
        p = target_dir / name
        p.write_bytes(data)
        digest = hashlib.sha256(data).hexdigest()
        files_meta.append({"name": name, "size_bytes": len(data), "sha256": digest})
        sums_lines.append(f"{digest}  {name}")

    manifest = {
        "schema_version": 1,
        "phase": "14A",
        "target": "tablet-tbx304l",
        "architecture": "aarch64",
        "debian_arch": "arm64",
        "distribution": "debian",
        "debian_release": "13",
        "suite": "trixie",
        "build_id": "tablet-tbx304l-p14a-unit-test",
        "source_commit": "abcdef123456",
        "built_at_utc": "2026-12-23T00:00:00Z",
        "source_lock_sha256": "a" * 64,
        "debian_snapshots": {"base": "20261220T204557Z", "security": "20261220T231429Z"},
        "package_count": 3,
        "app_descriptors_installed": 5,
        "cyberdeck_binaries": list(REQUIRED_BINS),
        "accounts": {
            "system_daemon": "cyberdeck",
            "user": "cyber",
            "user_groups": ["cyberdeck", "video", "render", "input"],
            "passwords_locked": True,
            "default_shared_password": False,
        },
        "sizes": {
            "uncompressed_bytes": 1000,
            "tar_xz_bytes": len(payloads["rootfs-tablet-arm64.tar.xz"]),
            "squashfs_bytes": len(payloads["rootfs-tablet-arm64.squashfs"]),
            "squashfs_compression": "xz",
        },
        "allow_flash": False,
        "hardware_boot": "NOT_STARTED",
        "ci_only": True,
        "files": files_meta,
    }
    manifest_bytes = (json.dumps(manifest, indent=2) + "\n").encode("utf-8")
    (target_dir / "manifest.json").write_bytes(manifest_bytes)
    sums_lines.append(f"{hashlib.sha256(manifest_bytes).hexdigest()}  manifest.json")
    (target_dir / "SHA256SUMS").write_bytes(
        ("\n".join(sorted(sums_lines, key=lambda s: s.split("  ", 1)[1])) + "\n").encode("utf-8")
    )
    return manifest


def _rewrite_bundle_sums(target_dir: Path, manifest: dict) -> None:
    manifest_bytes = (json.dumps(manifest, indent=2) + "\n").encode("utf-8")
    (target_dir / "manifest.json").write_bytes(manifest_bytes)
    sums_lines = []
    for name in sorted((*REQUIRED_ARCHIVE_FILES, "manifest.json")):
        sums_lines.append(f"{_sha256_file(target_dir / name)}  {name}")
    (target_dir / "SHA256SUMS").write_bytes(("\n".join(sums_lines) + "\n").encode("utf-8"))


NON_WSL_BASH = _find_non_wsl_bash()


class TestArm64SourcesLock(unittest.TestCase):
    def test_lock_integrity_and_allow_flash_false(self) -> None:
        data = json.loads(LOCK_FILE.read_text(encoding="utf-8"))
        self.assertEqual(data["schema_version"], 1)
        self.assertEqual(data["architecture"], "arm64")
        self.assertEqual(data["debian_suite"], "trixie")
        self.assertEqual(data["verification_status"], "VERIFIED")
        self.assertIs(data["tablet_tbx304l_upstream"]["allow_flash"], False)

        keyring = data["keyring"]
        self.assertTrue(keyring["deb_url"].startswith("https://snapshot.debian.org/"))
        self.assertRegex(keyring["deb_sha256"], SHA256_RE)
        self.assertRegex(keyring["keyring_gpg_sha256"], SHA256_RE)

        for section in ("base", "security"):
            snap = data["debian_snapshots"][section]
            self.assertTrue(snap["url"].startswith("https://snapshot.debian.org/"))
            self.assertRegex(snap["packages_xz_sha256"], SHA256_RE)
            self.assertGreater(snap["packages_xz_size_bytes"], 0)


class TestBuildTabletRootfsStatic(unittest.TestCase):
    def test_lf_only_all_phase14a_files(self) -> None:
        for path in (BUILD_SCRIPT, WORKFLOW_FILE, Path(__file__)):
            self.assertNotIn(b"\r", path.read_bytes(), f"CRLF detected in {path}")

    def test_script_strict_mode_and_safety_invariants(self) -> None:
        text = BUILD_SCRIPT.read_text(encoding="utf-8")
        code_only = "\n".join(
            line for line in text.splitlines() if not line.lstrip().startswith("#")
        )
        self.assertIn("set -euo pipefail", text)
        self.assertNotIn("--no-check-gpg", code_only)
        self.assertNotIn("--allow-unauthenticated", code_only)
        self.assertNotIn("--skip=check/qemu", code_only)
        self.assertNotIn("fastboot", code_only.lower())
        self.assertNotIn("mmcblk", code_only.lower())
        self.assertNotIn("chpasswd", code_only)
        self.assertIsNone(re.search(r"\bdd\s+", code_only))
        self.assertIsNone(re.search(r"\bmkfs(\.[a-z0-9]+)?\s+", code_only))

        # Required safety & build invariants
        for required in (
            "/proc/sys/fs/binfmt_misc/qemu-aarch64",
            'grep -qx "enabled"',
            'grep -q "^flags:.*F"',
            "arch-test arm64",
            "mmdebstrap",
            "--variant=minbase",
            "--architectures=arm64",
            "policy-rc.d",
            "install_temp_resolv_conf",
            "restore_guest_resolv_conf",
            "rm -rf --one-file-system --",
            "unmount_failed=1",
            "--shell /usr/sbin/nologin",
            "--no-create-home cyberdeck",
            "cyberdeck,video,render,input cyber",
            "passwd -l root",
            "passwd -l cyber",
            "cyberdeck-daemon.service",
            "config/apps/*.toml",
            "rootfs-tablet-arm64.tar.xz",
            "rootfs-tablet-arm64.squashfs",
            "mksquashfs",
            '"allow_flash": False',
            '"hardware_boot": "NOT_STARTED"',
            '"ci_only": True',
            "SHA256SUMS",
            "FORBIDDEN_PKG_REGEX",
        ):
            self.assertIn(required, text, f"Missing invariant in build-tablet-rootfs.sh: {required}")

        # Verify TABLET_PACKAGES array excludes forbidden packages/bloat
        pkg_block_match = re.search(r"TABLET_PACKAGES=\((.*?)\)", text, re.DOTALL)
        self.assertIsNotNone(pkg_block_match, "TABLET_PACKAGES array not found")
        pkgs = [
            line.strip()
            for line in pkg_block_match.group(1).splitlines()
            if line.strip() and not line.strip().startswith("#")
        ]
        self.assertIn("cage", pkgs)
        self.assertIn("systemd-sysv", pkgs)
        self.assertIn("foot", pkgs)
        self.assertIn("mesa-libgallium", pkgs)
        for pkg in pkgs:
            self.assertIsNone(FORBIDDEN_PKG_RE.match(pkg), f"Forbidden package in TABLET_PACKAGES: {pkg}")

        # No SC2155 local var=$(...)
        sc2155 = re.compile(r"^\s*local\s+[A-Za-z_][A-Za-z0-9_]*=.*\$\(")
        for lineno, line in enumerate(text.splitlines(), start=1):
            self.assertIsNone(sc2155.match(line), f"SC2155 risk at line {lineno}: {line}")

    @unittest.skipIf(NON_WSL_BASH is None, "Non-WSL bash not available")
    def test_bash_n_and_cleanup_busy_mount_behavior(self) -> None:
        res = subprocess.run(
            [NON_WSL_BASH, "-n", str(BUILD_SCRIPT)],
            capture_output=True,
            text=True,
            timeout=15,
            check=False,
        )
        self.assertEqual(res.returncode, 0, f"bash -n failed: {res.stderr}")

        text = BUILD_SCRIPT.read_text(encoding="utf-8")
        cleanup_fn = text[text.index("cd_cleanup() {"):text.index("trap cd_cleanup EXIT")]
        with tempfile.TemporaryDirectory() as tmp:
            sentinel = Path(tmp) / "staging"
            mp = sentinel / "dev"
            mp.mkdir(parents=True)
            marker = mp / "MUST_SURVIVE"
            marker.write_text("keep", encoding="utf-8")
            harness = (
                "set -euo pipefail\n"
                f"STAGING_ROOT={sentinel.as_posix()!r}\n"
                "TEMP_KEYRING_DIR=''\n"
                "RESOLV_CONF_BACKUP=''\n"
                f"TRACKED_MOUNTS=({mp.as_posix()!r})\n"
                "mountpoint() { return 0; }\n"
                "umount() { return 1; }\n"
                f"{cleanup_fn}\n"
                "cd_cleanup\n"
            )
            run = subprocess.run(
                [NON_WSL_BASH, "-c", harness],
                capture_output=True,
                text=True,
                timeout=15,
                check=False,
            )
            self.assertNotEqual(run.returncode, 0)
            self.assertTrue(marker.exists())
            self.assertIn("Refusing to remove staging root", run.stderr)


@unittest.skipIf(yaml is None, "PyYAML not installed")
class TestWorkflowIsolation(unittest.TestCase):
    def test_workflow_triggers_permissions_and_safety(self) -> None:
        raw = WORKFLOW_FILE.read_text(encoding="utf-8")
        doc = yaml.safe_load(raw)
        self.assertIsInstance(doc, dict)

        # PyYAML parses bare `on:` as boolean True
        triggers = doc.get("on", doc.get(True))
        self.assertIsInstance(triggers, dict)
        self.assertEqual(set(triggers.keys()), {"push", "workflow_dispatch"})
        self.assertEqual(triggers["push"], {"tags": ["p14a-*"]})

        self.assertEqual(doc.get("permissions"), {"contents": "read"})

        jobs = doc["jobs"]
        self.assertEqual(list(jobs.keys()), ["tablet-p14a-rootfs"])
        steps = jobs["tablet-p14a-rootfs"]["steps"]

        upload_names = {}
        for step in steps:
            if "uses" in step:
                ref = step["uses"].split("@", 1)[1]
                self.assertRegex(ref, SHA1_RE, f"Action not pinned to 40-hex SHA: {step['uses']}")
                if step["uses"].startswith("actions/upload-artifact@"):
                    upload_names[step["with"]["name"]] = step
            if "run" in step:
                run_code = "\n".join(
                    line for line in step["run"].splitlines() if not line.lstrip().startswith("#")
                ).lower()
                self.assertNotIn("fastboot", run_code, f"fastboot command in step {step.get('name')!r}")
                self.assertNotIn("mmcblk", run_code, f"mmcblk reference in step {step.get('name')!r}")
            if "run" in step and NON_WSL_BASH is not None:
                res = subprocess.run(
                    [NON_WSL_BASH, "-n"],
                    input=step["run"],
                    capture_output=True,
                    text=True,
                    timeout=15,
                    check=False,
                )
                self.assertEqual(
                    res.returncode,
                    0,
                    f"bash -n failed in step {step.get('name')!r}: {res.stderr}",
                )

        rootfs_key = "cyberdeck-tablet-p14a-rootfs-${{ github.run_id }}"
        reports_key = "cyberdeck-tablet-p14a-reports-${{ github.run_id }}"
        self.assertIn(rootfs_key, upload_names)
        self.assertEqual(upload_names[rootfs_key]["with"]["retention-days"], 30)
        self.assertIn(reports_key, upload_names)
        self.assertEqual(upload_names[reports_key]["with"]["retention-days"], 14)
        self.assertEqual(upload_names[reports_key].get("if"), "always()")


class TestBundleAuditHelper(unittest.TestCase):
    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory(prefix="p14a-audit-test-")
        self.bundle = Path(self._tmp.name)

    def tearDown(self) -> None:
        self._tmp.cleanup()

    def test_valid_bundle_passes(self) -> None:
        _create_synthetic_p14a_bundle(self.bundle)
        result = audit_p14a_bundle(self.bundle)
        self.assertEqual(result["package_count"], 3)
        self.assertIn("manifest.json", result["verified_files"])

    def test_missing_required_binary_rejected(self) -> None:
        for bin_path in REQUIRED_BINS:
            with self.subTest(missing_bin=bin_path):
                with tempfile.TemporaryDirectory() as tmp:
                    d = Path(tmp)
                    manifest = _create_synthetic_p14a_bundle(d)
                    manifest["cyberdeck_binaries"] = [b for b in REQUIRED_BINS if b != bin_path]
                    _rewrite_bundle_sums(d, manifest)
                    with self.assertRaises(P14AAuditError):
                        audit_p14a_bundle(d)

    def test_forbidden_packages_rejected(self) -> None:
        for bad_pkg in (
            "linux-image-arm64",
            "linux-image-6.12.122+deb13-arm64",
            "grub-efi-arm64",
            "initramfs-tools",
            "gnome-shell",
            "kde-plasma-desktop",
            "electron",
            "xserver-xorg-core",
        ):
            with self.subTest(bad_pkg=bad_pkg):
                with tempfile.TemporaryDirectory() as tmp:
                    d = Path(tmp)
                    manifest = _create_synthetic_p14a_bundle(d)
                    pm = d / "package-manifest.txt"
                    pm.write_text(
                        pm.read_text(encoding="utf-8") + f"{bad_pkg}\t1.0\tarm64\t10\tii \n",
                        encoding="utf-8",
                    )
                    pm_bytes = pm.read_bytes()
                    manifest["package_count"] = 4
                    for item in manifest["files"]:
                        if item["name"] == "package-manifest.txt":
                            item["size_bytes"] = len(pm_bytes)
                            item["sha256"] = hashlib.sha256(pm_bytes).hexdigest()
                    _rewrite_bundle_sums(d, manifest)
                    with self.assertRaises(P14AAuditError):
                        audit_p14a_bundle(d)

    def test_missing_or_corrupt_checksum_rejected(self) -> None:
        _create_synthetic_p14a_bundle(self.bundle)
        sums_path = self.bundle / "SHA256SUMS"
        orig = sums_path.read_text(encoding="utf-8")
        # Missing entry
        sums_path.write_text(
            "\n".join(line for line in orig.splitlines() if "squashfs" not in line) + "\n",
            encoding="utf-8",
        )
        with self.assertRaises(P14AAuditError):
            audit_p14a_bundle(self.bundle)
        # Corrupted digest
        sums_path.write_text(orig.replace("a", "b", 1), encoding="utf-8")
        with self.assertRaises(P14AAuditError):
            audit_p14a_bundle(self.bundle)

    def test_unsafe_manifest_flags_rejected(self) -> None:
        for field, bad_val in (
            ("allow_flash", True),
            ("hardware_boot", "PASS"),
            ("ci_only", False),
        ):
            with self.subTest(field=field):
                with tempfile.TemporaryDirectory() as tmp:
                    d = Path(tmp)
                    manifest = _create_synthetic_p14a_bundle(d)
                    manifest[field] = bad_val
                    _rewrite_bundle_sums(d, manifest)
                    with self.assertRaises(P14AAuditError):
                        audit_p14a_bundle(d)


if __name__ == "__main__":
    unittest.main()
