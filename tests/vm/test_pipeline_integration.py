#!/usr/bin/env python3
"""Offline Phase 01 -> 02 -> 03 pipeline integration & regression tests.

Stdlib-only (Python 3.11+). Encodes regression assertions for real runtime
defects discovered during the Phase 01-03 audit and verifies cross-stage
contracts across Linux CI workflows, builder scripts, guest smoke init,
PowerShell launchers, and QEMU 11.2.0 argument escaping.

All temporary fixtures are synthetic (explicitly labeled
SYNTHETIC_INTEGRATION_TEST) and removed after each test.
No guest OS boot, flashing, or network access is performed.
"""

from __future__ import annotations

import copy
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
import unittest

REPO_ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(REPO_ROOT / "scripts" / "ci"))
import qemu_smoke  # noqa: E402

LOCK_PATH = REPO_ROOT / "config" / "sources.lock.json"
VALIDATE_YML = REPO_ROOT / ".github" / "workflows" / "validate.yml"
BUILD_VIRTUAL_YML = REPO_ROOT / ".github" / "workflows" / "build-virtual.yml"
COMMON_SH = REPO_ROOT / "scripts" / "linux" / "common.sh"
DOCTOR_SH = REPO_ROOT / "scripts" / "linux" / "doctor.sh"
BUILD_VIRTUAL_SH = REPO_ROOT / "scripts" / "linux" / "build-virtual.sh"
VERIFY_ARTIFACTS_SH = REPO_ROOT / "scripts" / "linux" / "verify-artifacts.sh"
INVOKE_BACKEND_PS1 = REPO_ROOT / "scripts" / "windows" / "Invoke-BuildBackend.ps1"
START_VIRTUAL_PS1 = REPO_ROOT / "scripts" / "windows" / "Start-Virtual.ps1"
SMOKE_SERVICE = REPO_ROOT / "distro" / "init" / "cyberdeck-smoke-test.service"
SMOKE_SH = REPO_ROOT / "distro" / "init" / "cyberdeck-smoke-test.sh"
FSTAB = REPO_ROOT / "distro" / "overlay" / "etc" / "fstab"

REQUIRED_AMD64_PACKAGES = (
    "systemd-sysv",
    "udev",
    "dbus",
    "linux-image-amd64",
    "initramfs-tools",
    "ca-certificates",
)

HEX40_RE = re.compile(r"^[0-9a-f]{40}$")
HEX64_RE = re.compile(r"^[0-9a-f]{64}$")


def _read_text(path: Path) -> str:
    return path.read_text(encoding="utf-8")


def _extract_embedded_python(script_text: str, marker_regex: str) -> str:
    match = re.search(marker_regex, script_text, re.DOTALL)
    if not match:
        raise AssertionError(f"Could not extract embedded Python via {marker_regex!r}")
    return match.group(1)


def _find_bash() -> str | None:
    if os.name == "nt":
        git_bash = Path(r"C:\Program Files\Git\bin\bash.exe")
        if git_bash.is_file():
            return str(git_bash)
        return None
    return shutil.which("bash")


def _find_qemu_tool(name: str) -> str | None:
    found = shutil.which(name)
    if found:
        return found
    if os.name == "nt":
        for base in (r"C:\Program Files\qemu", r"C:\Program Files (x86)\qemu", r"D:\qemu"):
            candidate = Path(base) / (name if name.endswith(".exe") else f"{name}.exe")
            if candidate.is_file():
                return str(candidate)
    return None


def _reject_dup_keys(pairs: list[tuple[str, object]]) -> dict[str, object]:
    out: dict[str, object] = {}
    for key, val in pairs:
        if key in out:
            raise AssertionError(f"Duplicate JSON key: {key!r}")
        out[key] = val
    return out


def _make_synthetic_verified_lock(*, include_ca: bool = True, repos: list[dict[str, object]] | None = None) -> dict[str, object]:
    digest_a = "ab" * 32
    digest_b = "cd" * 32
    pkg_names = REQUIRED_AMD64_PACKAGES if include_ca else tuple(
        p for p in REQUIRED_AMD64_PACKAGES if p != "ca-certificates"
    )
    if repos is None:
        repos = [
            {
                "name": "trixie-base",
                "suite": "trixie",
                "components": ["main", "non-free-firmware"],
                "url": "https://snapshot.debian.org/archive/debian/20261220T204557Z/",
                "snapshot_timestamp": "20261220T204557Z",
                "inrelease_sha256": digest_a,
                "signature_verified": True,
                "verification_status": "VERIFIED",
            },
            {
                "name": "trixie-security",
                "suite": "trixie-security",
                "components": ["main", "non-free-firmware"],
                "url": "https://snapshot.debian.org/archive/debian-security/20261220T231429Z/",
                "snapshot_timestamp": "20261220T231429Z",
                "inrelease_sha256": digest_b,
                "signature_verified": True,
                "verification_status": "VERIFIED",
            },
        ]
    return {
        "schema_version": 1,
        "verification_status": "VERIFIED",
        "lock_ready_for_build": True,
        "debian": {
            "suite": "trixie",
            "verification_status": "VERIFIED",
            "keyring_path": "/usr/share/keyrings/debian-archive-keyring.gpg",
            "keyring_sha256": "12" * 32,
            "architectures": {
                "amd64": {
                    "verification_status": "VERIFIED",
                    "repositories": repos,
                    "packages": {
                        pkg: {
                            "version": "1.0-synthetic",
                            "sha256": f"{(idx + 1) * 11:02x}" * 32,
                            "verification_status": "VERIFIED",
                        }
                        for idx, pkg in enumerate(pkg_names)
                    },
                },
                "arm64": {
                    "target_id": "tablet-tbx304l",
                    "separate_lock_required": True,
                    "verification_status": "UNRESOLVED",
                    "repositories": None,
                    "packages": None,
                },
            },
        },
    }


def _sha256_bytes(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def _create_synthetic_bundle(root: Path, build_id: str = "virtual-x86_64-20261221T023000Z-abcdef123456") -> Path:
    """Create a minimal SYNTHETIC_INTEGRATION_TEST bundle (not a real OS image)."""
    root.mkdir(parents=True, exist_ok=True)
    payloads = {
        "kernel": b"SYNTHETIC_INTEGRATION_TEST_KERNEL\n",
        "initramfs": b"SYNTHETIC_INTEGRATION_TEST_INITRAMFS\n",
        "rootfs.ext4": b"SYNTHETIC_INTEGRATION_TEST_ROOTFS\n",
        "package-manifest.txt": b"libc6\t0.0-synthetic\tamd64\t1\tii \n",
        "build.log": b"SYNTHETIC_INTEGRATION_TEST build log\n",
        "boot-instructions.md": (
            b"# Synthetic Bundle\n\n"
            b"This is not a standalone bootable ISO. Never flash to tablet-tbx304l.\n"
        ),
    }
    files_meta = []
    sums_lines = []
    for name, content in payloads.items():
        (root / name).write_bytes(content)
        digest = _sha256_bytes(content)
        files_meta.append({"name": name, "size_bytes": len(content), "sha256": digest})
        sums_lines.append(f"{digest}  {name}")

    manifest = {
        "schema_version": 1,
        "target": "virtual-x86_64",
        "architecture": "x86_64",
        "boot_method": "qemu-direct-linux",
        "standalone_iso": False,
        "build_id": build_id,
        "profile": "console",
        "source_commit": "abcdef123456",
        "built_at_utc": "2026-12-21T02:30:00Z",
        "distribution": "debian",
        "debian_release": "13",
        "suite": "trixie",
        "debian_arch": "amd64",
        "source_lock_sha256": "34" * 32,
        "kernel_version": "6.12.0-synthetic-amd64",
        "files": files_meta,
        "verification": {
            "build": "PASS",
            "vm_boot": "NOT_STARTED",
            "hardware_boot": "NOT_APPLICABLE",
        },
    }
    manifest_bytes = (json.dumps(manifest, indent=2) + "\n").encode("utf-8")
    (root / "manifest.json").write_bytes(manifest_bytes)
    sums_lines.append(f"{_sha256_bytes(manifest_bytes)}  manifest.json")
    sums_lines.sort(key=lambda s: s.split("  ", 1)[1])
    (root / "SHA256SUMS").write_text("\n".join(sums_lines) + "\n", encoding="utf-8", newline="\n")
    return root


class TestBuildIdCrossStageParity(unittest.TestCase):
    """Ensure build-virtual.sh generated IDs pass every downstream validator."""

    def test_generated_build_id_accepted_by_all_validators(self) -> None:
        bv = _read_text(BUILD_VIRTUAL_SH)
        cs = _read_text(COMMON_SH)
        va = _read_text(VERIFY_ARTIFACTS_SH)
        ib = _read_text(INVOKE_BACKEND_PS1)

        # Match the default format produced by build-virtual.sh.
        gen_match = re.search(r'BUILD_ID="virtual-x86_64-\$\(date -u \'\+([^"\']+)\'\)-', bv)
        self.assertIsNotNone(gen_match, "Could not locate default BUILD_ID template in build-virtual.sh")
        date_fmt = gen_match.group(1)
        sample_ts = (
            date_fmt.replace("%Y", "2026")
            .replace("%m", "12")
            .replace("%d", "21")
            .replace("%H", "02")
            .replace("%M", "30")
            .replace("%S", "00")
        )
        sample_id = f"virtual-x86_64-{sample_ts}-abcdef123456"

        # common.sh cb_require_id regex
        cs_re_match = re.search(r'\[\[ ! "\$\{val\}" =~ (\^[^ ]+\$) \]\]', cs)
        self.assertIsNotNone(cs_re_match, "Could not locate cb_require_id regex in common.sh")
        self.assertRegex(
            sample_id,
            cs_re_match.group(1),
            f"common.sh cb_require_id rejects build-virtual.sh default BUILD_ID {sample_id!r}",
        )

        # Invoke-BuildBackend.ps1 Test-SafeId regex (-cmatch is case-sensitive)
        ib_re_match = re.search(r"function Test-SafeId\s*\{[^}]*-cmatch '([^']+)'", ib, re.DOTALL)
        self.assertIsNotNone(ib_re_match, "Could not locate Test-SafeId regex in Invoke-BuildBackend.ps1")
        self.assertRegex(
            sample_id,
            ib_re_match.group(1),
            f"Invoke-BuildBackend.ps1 Test-SafeId rejects build-virtual.sh default BUILD_ID {sample_id!r}",
        )

        # verify-artifacts.sh BUILD_ID_RE
        va_re_match = re.search(r'BUILD_ID_RE = re\.compile\(r"([^"]+)"\)', va)
        self.assertIsNotNone(va_re_match, "Could not locate BUILD_ID_RE in verify-artifacts.sh")
        self.assertRegex(sample_id, va_re_match.group(1))

        # qemu_smoke.py _BUILD_ID_RE
        self.assertRegex(sample_id, qemu_smoke._BUILD_ID_RE)

        # Live bash check for cb_require_id when bash is available
        bash = _find_bash()
        if bash:
            proc = subprocess.run(
                [bash, "-c", 'source "$1" && cb_require_id build_id "$2"', "_", str(COMMON_SH), sample_id],
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertEqual(
                proc.returncode,
                0,
                f"common.sh cb_require_id failed on {sample_id!r}: {proc.stderr.strip()}",
            )

    def test_verify_artifacts_build_id_rejects_leading_dot_dash_and_overlong(self) -> None:
        va = _read_text(VERIFY_ARTIFACTS_SH)
        va_re_match = re.search(r'BUILD_ID_RE = re\.compile\(r"([^"]+)"\)', va)
        self.assertIsNotNone(va_re_match)
        va_re = re.compile(va_re_match.group(1))
        for bad in ("-bad-id", ".hidden-id", "a" * 129):
            self.assertIsNone(qemu_smoke._BUILD_ID_RE.match(bad))
            self.assertIsNone(
                va_re.match(bad),
                f"verify-artifacts.sh BUILD_ID_RE should reject {bad!r} to match qemu_smoke.py",
            )


class TestSourceLockAndValidatorParity(unittest.TestCase):
    """Verify common.sh and build-virtual.sh lock validators enforce the same contract."""

    def setUp(self) -> None:
        self.cs_validator = _extract_embedded_python(
            _read_text(COMMON_SH),
            r'python3 - "\$\{lock_file\}" <<\'PY\'\n(.*?)\nPY\n',
        )
        self.bv_validator = _extract_embedded_python(
            _read_text(BUILD_VIRTUAL_SH),
            r'LOCK_INFO_JSON="\$\(python3 - "\$\{LOCK_FILE\}" <<\'PY\'\n(.*?)\nPY\n',
        )

    def _run_validator(self, code: str, payload: dict[str, object]) -> subprocess.CompletedProcess[str]:
        with tempfile.TemporaryDirectory(prefix="cyberdeck-lock-test-") as td:
            p = Path(td) / "sources.lock.json"
            p.write_text(json.dumps(payload), encoding="utf-8")
            return subprocess.run(
                [sys.executable, "-c", code, str(p)],
                capture_output=True,
                text=True,
                check=False,
            )

    def test_both_accept_complete_verified_lock_with_ca_certificates(self) -> None:
        good = _make_synthetic_verified_lock(include_ca=True)
        r_cs = self._run_validator(self.cs_validator, good)
        r_bv = self._run_validator(self.bv_validator, good)
        self.assertEqual(r_cs.returncode, 0, r_cs.stderr)
        self.assertIn("LOCK_OK", r_cs.stdout)
        self.assertEqual(r_bv.returncode, 0, r_bv.stderr)
        info = json.loads(r_bv.stdout)
        self.assertTrue(info["all_snapshot_urls"])
        self.assertEqual(info["base_components"], ["main", "non-free-firmware"])

    def test_both_reject_missing_ca_certificates(self) -> None:
        missing_ca = _make_synthetic_verified_lock(include_ca=False)
        r_bv = self._run_validator(self.bv_validator, missing_ca)
        r_cs = self._run_validator(self.cs_validator, missing_ca)
        self.assertNotEqual(r_bv.returncode, 0, "build-virtual.sh must reject missing ca-certificates")
        self.assertNotEqual(
            r_cs.returncode,
            0,
            "common.sh cb_require_verified_source_lock must also require ca-certificates",
        )

    def test_both_reject_http_unsigned_and_missing_inrelease_hash(self) -> None:
        base = _make_synthetic_verified_lock(include_ca=True)

        bad_http = copy.deepcopy(base)
        bad_http["debian"]["architectures"]["amd64"]["repositories"][0]["url"] = "http://insecure.example/debian"  # type: ignore[index]
        self.assertNotEqual(self._run_validator(self.cs_validator, bad_http).returncode, 0)
        self.assertNotEqual(self._run_validator(self.bv_validator, bad_http).returncode, 0)

        bad_sig = copy.deepcopy(base)
        bad_sig["debian"]["architectures"]["amd64"]["repositories"][0]["signature_verified"] = False  # type: ignore[index]
        self.assertNotEqual(self._run_validator(self.cs_validator, bad_sig).returncode, 0)
        self.assertNotEqual(self._run_validator(self.bv_validator, bad_sig).returncode, 0)

        bad_inrel = copy.deepcopy(base)
        bad_inrel["debian"]["architectures"]["amd64"]["repositories"][0]["inrelease_sha256"] = None  # type: ignore[index]
        self.assertNotEqual(self._run_validator(self.cs_validator, bad_inrel).returncode, 0)
        self.assertNotEqual(self._run_validator(self.bv_validator, bad_inrel).returncode, 0)

        bad_pkg_sha = copy.deepcopy(base)
        bad_pkg_sha["debian"]["architectures"]["amd64"]["packages"]["dbus"]["sha256"] = None  # type: ignore[index]
        self.assertNotEqual(self._run_validator(self.cs_validator, bad_pkg_sha).returncode, 0)
        self.assertNotEqual(self._run_validator(self.bv_validator, bad_pkg_sha).returncode, 0)

    def test_build_virtual_picks_trixie_suite_regardless_of_repo_order(self) -> None:
        repos = [
            {
                "name": "trixie-security",
                "suite": "trixie-security",
                "components": ["main", "non-free-firmware"],
                "url": "https://snapshot.debian.org/archive/debian-security/20261220T231429Z/",
                "snapshot_timestamp": "20261220T231429Z",
                "inrelease_sha256": "cd" * 32,
                "signature_verified": True,
                "verification_status": "VERIFIED",
            },
            {
                "name": "trixie-base",
                "suite": "trixie",
                "components": ["main", "non-free-firmware"],
                "url": "https://snapshot.debian.org/archive/debian/20261220T204557Z/",
                "snapshot_timestamp": "20261220T204557Z",
                "inrelease_sha256": "ab" * 32,
                "signature_verified": True,
                "verification_status": "VERIFIED",
            },
        ]
        lock = _make_synthetic_verified_lock(include_ca=True, repos=repos)
        r_bv = self._run_validator(self.bv_validator, lock)
        self.assertEqual(r_bv.returncode, 0, r_bv.stderr)
        info = json.loads(r_bv.stdout)
        self.assertEqual(
            info["mirror_url"],
            "https://snapshot.debian.org/archive/debian/20261220T204557Z/",
            "build-virtual.sh must bootstrap from suite=='trixie', not repositories[0]",
        )

    def test_live_sources_lock_arm64_unresolved_and_validator_agreement(self) -> None:
        data = json.loads(_read_text(LOCK_PATH), object_pairs_hook=_reject_dup_keys)
        arm64 = data["debian"]["architectures"]["arm64"]
        self.assertEqual(arm64["verification_status"], "UNRESOLVED")
        self.assertTrue(arm64["separate_lock_required"])
        self.assertIsNone(arm64["packages"])

        r_cs = subprocess.run([sys.executable, "-c", self.cs_validator, str(LOCK_PATH)], capture_output=True, text=True, check=False)
        r_bv = subprocess.run([sys.executable, "-c", self.bv_validator, str(LOCK_PATH)], capture_output=True, text=True, check=False)
        if data.get("lock_ready_for_build") is True:
            self.assertEqual(r_cs.returncode, 0, r_cs.stderr)
            self.assertEqual(r_bv.returncode, 0, r_bv.stderr)
        else:
            self.assertNotEqual(r_cs.returncode, 0)
            self.assertNotEqual(r_bv.returncode, 0)


class TestDoctorAndWorkflowReadiness(unittest.TestCase):
    """Verify doctor.sh and GitHub Actions workflows are ubuntu-24.04 & pure-Git ready."""

    def test_doctor_supports_keyring_flag_no_sigpipe_and_required_tools(self) -> None:
        dr = _read_text(DOCTOR_SH)
        self.assertIn("--keyring", dr, "doctor.sh must support --keyring <path> for ubuntu-24.04")
        self.assertNotIn(
            'printf \'%s\\n\' "${text}" | head -n 1',
            dr,
            "doctor.sh first_line() must avoid head -n 1 SIGPIPE under set -euo pipefail",
        )
        self.assertRegex(
            dr,
            r'check_tool\s+"mountpoint"\s+"mountpoint"\s+"true"',
            "doctor.sh must treat mountpoint as required to match build-virtual.sh",
        )
        for tool in ("mount", "umount", "chroot", "realpath", "truncate", "mktemp", "dpkg-query", "cut", "du", "find", "awk"):
            self.assertRegex(
                dr,
                rf'check_tool\s+"{re.escape(tool)}"\s+"{re.escape(tool)}"\s+"true"',
                f"doctor.sh must check required build-virtual.sh tool {tool!r}",
            )

    def test_workflows_pinned_shas_and_pure_git_triggers(self) -> None:
        for path in (VALIDATE_YML, BUILD_VIRTUAL_YML):
            text = _read_text(path)
            self.assertNotIn("BLOCKER(UNVERIFIED_ACTION_SHA)", text, f"Unresolved action SHA blocker in {path.name}")
            self.assertIn("push:", text, f"{path.name} needs pure-Git push trigger (no gh CLI required)")
            self.assertIn("workflow_dispatch:", text, f"{path.name} should keep workflow_dispatch")
            uses_refs = re.findall(r"uses:\s*([^\s#]+)", text)
            self.assertTrue(uses_refs, f"No uses: entries found in {path.name}")
            for ref in uses_refs:
                self.assertIn("@", ref, f"Missing ref pin in {ref}")
                _, pin = ref.rsplit("@", 1)
                self.assertRegex(pin, HEX40_RE, f"Action {ref} in {path.name} must be pinned to a 40-hex commit SHA")

        bv_yml = _read_text(BUILD_VIRTUAL_YML)
        val_yml = _read_text(VALIDATE_YML)
        self.assertRegex(
            bv_yml,
            r"shellcheck\s+-S\s+warning\s+-x",
            "build-virtual.yml should use `shellcheck -S warning -x` so info/SC2016 notices do not abort CI",
        )
        self.assertRegex(
            val_yml,
            r"shellcheck\s+-S\s+warning\s+-x",
            "validate.yml should use `shellcheck -S warning -x` so info/SC2016 notices do not abort CI",
        )
        self.assertIn("tags:", bv_yml, "build-virtual.yml needs push tag trigger (e.g., virtual-build-*)")
        for needle in (
            "apt-get",
            "mmdebstrap",
            "e2fsprogs",
            "qemu-system-x86",
            "debian-archive-keyring",
            "sudo",
            "--keyring",
            "chown",
            "github.event_name == 'push'",
        ):
            self.assertIn(needle, bv_yml, f"build-virtual.yml missing ubuntu-24.04 readiness requirement: {needle}")

    def test_build_virtual_yml_serial_log_matches_optional_contract(self) -> None:
        bv_yml = _read_text(BUILD_VIRTUAL_YML)
        m = re.search(r"--serial-log\s+\"?\$\{BUILD_ROOT\}/out/([^\s\"\\]+)\"?", bv_yml)
        self.assertIsNotNone(m, "build-virtual.yml should pass --serial-log inside out/")
        self.assertIn(m.group(1), qemu_smoke.ALLOWED_OPTIONAL_FILES)


class TestBuildVirtualRuntimeHardening(unittest.TestCase):
    """Regression tests for real Linux/chroot runtime bugs in build-virtual.sh."""

    def test_build_virtual_sh_ci_and_chroot_hardening(self) -> None:
        bv = _read_text(BUILD_VIRTUAL_SH)
        self.assertIn("--include=ca-certificates", bv)
        self.assertIn('"--components=${BASE_COMPONENTS_CSV}"', bv)
        self.assertNotIn("--components=main ", bv)
        self.assertIn("Acquire::Check-Valid-Until=false", bv)
        self.assertIn("https://snapshot.debian.org/", bv)
        self.assertIn('safe.directory=${REPO_ROOT}', bv)
        self.assertIn("resolv.conf", bv, "build-virtual.sh must install/restore dereferenced /etc/resolv.conf before chroot apt-get")
        self.assertRegex(
            bv,
            r'(?:chroot\s+"\$\{ROOTFS_STAGE\}"|cd_chroot)[^\n]*lsinitramfs',
            "build-virtual.sh must run lsinitramfs inside guest chroot (not skip on host)",
        )
        self.assertIn("PATH=/usr/sbin:/usr/bin:/sbin:/bin", bv, "build-virtual.sh should set explicit PATH for chroot calls")
        self.assertIn("10#${IMAGE_SIZE_MB}", bv, "build-virtual.sh must prevent octal parsing of IMAGE_SIZE_MB")
        self.assertRegex(bv, r"for tool in [^\n]*\bgit\b", "build-virtual.sh required host tool loop must include git")
        for smoke_tool in ("useradd", "passwd"):
            self.assertRegex(bv, rf"\b{smoke_tool}\b", f"build-virtual.sh must verify guest tool {smoke_tool}")
        self.assertIn('chmod 0755 "${OUT_DIR}"', bv)
        loop_match = re.search(
            r'for out_name in ([^;]+);\s*do\s*\[\[ -f "\$\{OUT_DIR\}/\$\{out_name\}" \]\] && chmod 0644 "\$\{OUT_DIR\}/\$\{out_name\}"',
            bv,
        )
        self.assertIsNotNone(loop_match, "build-virtual.sh must chmod 0644 all finalized output files")
        chmod_files = set(loop_match.group(1).split())
        for out_file in ("build.log", "package-manifest.txt", "boot-instructions.md", "manifest.json", "SHA256SUMS"):
            self.assertIn(
                out_file,
                chmod_files,
                f"build-virtual.sh chmod 0644 loop missing {out_file}",
            )


class TestQemuHarnessAndStartVirtualIntegration(unittest.TestCase):
    """Verify Start-Virtual.ps1 contract and QEMU 11.2.0 comma-escaping behavior."""

    def test_start_virtual_display_serial_and_log_retention(self) -> None:
        sv = _read_text(START_VIRTUAL_PS1)
        for param in ("$Display", "$SerialLog", "$SerialMode"):
            self.assertIn(param, sv, f"Start-Virtual.ps1 missing parameter {param}")
        self.assertIn("sdl", sv.lower())
        self.assertIn("-chardev", sv)
        self.assertIn("logfile=", sv)
        self.assertIn("-nic", sv)
        self.assertIn("--verify-only", sv)
        # Ensure we never pass comma-escaped path directly to `-serial file:` (broken on QEMU 11.2.0).
        self.assertNotRegex(
            sv,
            r"'file:'\s*\+\s*\$escaped",
            "Do not pass QemuOpts comma-escaped path to -serial file: (fails on QEMU 11.2.0)",
        )
        # Default serial log must not be deleted by `Remove-Item -LiteralPath $runDir -Recurse -Force`.
        if re.search(r"Remove-Item\s+-LiteralPath\s+\$runDir\s+-Recurse\s+-Force", sv):
            if re.search(r"Join-Path\s+\$runDir\s+'serial\.log'", sv):
                self.assertIn(
                    "$keepForSerialLog",
                    sv,
                    "Default serial.log inside $runDir must be preserved when -KeepOverlay is false",
                )
                self.assertIn(
                    "$item.FullName -ine $runDirSerial",
                    sv,
                    "Cleanup loop must skip deleting serial.log inside $runDir",
                )
        # $effectiveSerialLog must be initialized before `try {` for StrictMode safety in `finally`.
        try_pos = sv.find("try {")
        self.assertGreater(try_pos, 0)
        exec_try = re.search(r"\$hashesBefore\s*=.*?(.*?)try\s*\{", sv, re.DOTALL)
        self.assertIsNotNone(exec_try, "Could not locate main QEMU try block after $hashesBefore")
        self.assertIn(
            "$effectiveSerialLog = ''",
            exec_try.group(0),
            "$effectiveSerialLog must be initialized before try { to avoid StrictMode crash in finally",
        )

    def test_qemu_11_2_comma_escaping_and_qemu_img_probe(self) -> None:
        qemu = _find_qemu_tool("qemu-system-x86_64")
        qemu_img = _find_qemu_tool("qemu-img")
        if not qemu or not qemu_img:
            self.skipTest("QEMU binaries not installed on this host")

        with tempfile.TemporaryDirectory(prefix="cyberdeck, integ test ") as td:
            base_dir = Path(td)
            missing_kernel = base_dir / "nonexistent-kernel"

            # 1. -chardev stdio,logfile=<comma-escaped>,signal=off creates exact literal file.
            log1 = base_dir / "serial, stdio log.txt"
            esc1 = str(log1).replace(",", ",,")
            subprocess.run(
                [
                    qemu,
                    "-machine", "q35",
                    "-accel", "tcg",
                    "-display", "none",
                    "-chardev", f"stdio,id=cdserial0,logfile={esc1},signal=off",
                    "-serial", "chardev:cdserial0",
                    "-kernel", str(missing_kernel),
                    "-no-reboot",
                ],
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertTrue(log1.is_file(), "QEMU -chardev stdio logfile= with ,, escaping must create log file")

            # 2. Unescaped comma in -chardev stdio fails option parsing.
            log_bad = base_dir / "serial, bad log.txt"
            r_bad = subprocess.run(
                [
                    qemu,
                    "-chardev", f"stdio,id=cdserial0,logfile={log_bad},signal=off",
                    "-serial", "chardev:cdserial0",
                    "-machine", "invalid_probe_only",
                ],
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertIn("Invalid parameter", r_bad.stderr)
            self.assertFalse(log_bad.exists())

            # 3. -serial file:<escaped> fails on QEMU 11.2.0; -chardev file,path=<escaped> succeeds.
            log_file = base_dir / "serial, file log.txt"
            esc_file = str(log_file).replace(",", ",,")
            r_ser_esc = subprocess.run(
                [
                    qemu,
                    "-machine", "q35",
                    "-accel", "tcg",
                    "-display", "none",
                    "-serial", f"file:{esc_file}",
                    "-kernel", str(missing_kernel),
                    "-no-reboot",
                ],
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertNotEqual(r_ser_esc.returncode, 0)
            self.assertFalse(log_file.exists(), "QEMU -serial file: does NOT unescape ,,")

            subprocess.run(
                [
                    qemu,
                    "-machine", "q35",
                    "-accel", "tcg",
                    "-display", "none",
                    "-chardev", f"file,id=cdserial0,path={esc_file}",
                    "-serial", "chardev:cdserial0",
                    "-kernel", str(missing_kernel),
                    "-no-reboot",
                ],
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertTrue(log_file.is_file(), "QEMU -chardev file path= with ,, escaping must create log file")

            # 4. qemu-img handles spaces and commas directly (no ,, escaping on CLI args).
            base_img = base_dir / "base, rootfs.ext4"
            overlay_img = base_dir / "overlay, test.qcow2"
            base_img.write_bytes(b"\x00" * 65536)
            r_img = subprocess.run(
                [qemu_img, "create", "-f", "qcow2", "-F", "raw", "-b", str(base_img), str(overlay_img)],
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertEqual(r_img.returncode, 0, r_img.stderr)
            self.assertTrue(overlay_img.is_file())


class TestEndToEndArtifactAndSmokeContracts(unittest.TestCase):
    """Cross-stage integration checks for bundle verification, smoke markers, and LF endings."""

    def test_lf_endings_across_linux_ci_and_distro_files(self) -> None:
        for path in (
            LOCK_PATH,
            VALIDATE_YML,
            BUILD_VIRTUAL_YML,
            COMMON_SH,
            DOCTOR_SH,
            BUILD_VIRTUAL_SH,
            VERIFY_ARTIFACTS_SH,
            SMOKE_SERVICE,
            SMOKE_SH,
            FSTAB,
            REPO_ROOT / "scripts" / "ci" / "qemu_smoke.py",
        ):
            self.assertNotIn(b"\r", path.read_bytes(), f"CR byte found in {path}")

    def test_verify_artifacts_and_qemu_smoke_accept_same_synthetic_bundle_with_serial_log(self) -> None:
        va_code = _extract_embedded_python(
            _read_text(VERIFY_ARTIFACTS_SH),
            r"# --- BEGIN CYBERDECK VERIFY PYTHON ---\n(.*?)\n# --- END CYBERDECK VERIFY PYTHON ---",
        )
        with tempfile.TemporaryDirectory(prefix="cyberdeck-bundle-integ-") as td:
            bundle = _create_synthetic_bundle(Path(td) / "bundle")
            (bundle / "vm-serial.log").write_text(
                "SYNTHETIC_INTEGRATION_TEST\nCYBERDECK_BOOT_OK:virtual-x86_64-20261221T023000Z-abcdef123456\n",
                encoding="utf-8",
                newline="\n",
            )
            r_va = subprocess.run([sys.executable, "-c", va_code, str(bundle)], capture_output=True, text=True, check=False)
            self.assertEqual(r_va.returncode, 0, r_va.stderr)
            verified = qemu_smoke.verify_artifact_bundle(bundle)
            self.assertEqual(verified.build_id, "virtual-x86_64-20261221T023000Z-abcdef123456")

            # Tampering with a payload must fail BOTH verifiers.
            (bundle / "kernel").write_bytes(b"TAMPERED")
            r_va_bad = subprocess.run([sys.executable, "-c", va_code, str(bundle)], capture_output=True, text=True, check=False)
            self.assertNotEqual(r_va_bad.returncode, 0)
            with self.assertRaises(qemu_smoke.ArtifactValidationError):
                qemu_smoke.verify_artifact_bundle(bundle)

    def test_verify_artifacts_rejects_contradictory_iso_claim(self) -> None:
        va_code = _extract_embedded_python(
            _read_text(VERIFY_ARTIFACTS_SH),
            r"# --- BEGIN CYBERDECK VERIFY PYTHON ---\n(.*?)\n# --- END CYBERDECK VERIFY PYTHON ---",
        )
        with tempfile.TemporaryDirectory(prefix="cyberdeck-iso-integ-") as td:
            bundle = _create_synthetic_bundle(Path(td) / "bundle")
            bad_doc = (
                "Note: not a standalone kernel.\n"
                "Actually this IS a standalone bootable ISO image.\n"
            ).encode("utf-8")
            (bundle / "boot-instructions.md").write_bytes(bad_doc)
            # Recompute manifest + SHA256SUMS so only the ISO check is under test.
            manifest = json.loads((bundle / "manifest.json").read_text(encoding="utf-8"))
            for item in manifest["files"]:
                if item["name"] == "boot-instructions.md":
                    item["size_bytes"] = len(bad_doc)
                    item["sha256"] = _sha256_bytes(bad_doc)
            manifest_bytes = (json.dumps(manifest, indent=2) + "\n").encode("utf-8")
            (bundle / "manifest.json").write_bytes(manifest_bytes)
            sums = []
            for item in manifest["files"]:
                sums.append(f"{item['sha256']}  {item['name']}")
            sums.append(f"{_sha256_bytes(manifest_bytes)}  manifest.json")
            sums.sort(key=lambda s: s.split("  ", 1)[1])
            (bundle / "SHA256SUMS").write_text("\n".join(sums) + "\n", encoding="utf-8", newline="\n")

            r_va = subprocess.run([sys.executable, "-c", va_code, str(bundle)], capture_output=True, text=True, check=False)
            self.assertNotEqual(
                r_va.returncode,
                0,
                "verify-artifacts.sh must reject contradictory 'standalone bootable ISO' claim",
            )


if __name__ == "__main__":
    unittest.main()
