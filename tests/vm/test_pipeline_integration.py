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
import lzma
import os
from pathlib import Path
import re
import secrets
import shutil
import subprocess
import sys
import tempfile
import unittest

try:
    import yaml  # type: ignore[import-untyped]
except ImportError:
    yaml = None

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
BUILD_TELEMETRY_DEB_SH = REPO_ROOT / "scripts" / "linux" / "build-telemetry-deb.sh"
DEV_LOGIN_SERVICE = REPO_ROOT / "distro" / "init" / "cyberdeck-dev-login.service"
DEV_LOGIN_SH = REPO_ROOT / "distro" / "init" / "cyberdeck-dev-login.sh"
PHASE04_SMOKE_SERVICE = REPO_ROOT / "distro" / "init" / "cyberdeck-phase04-smoke.service"
PHASE04_SMOKE_SH = REPO_ROOT / "distro" / "init" / "cyberdeck-phase04-smoke.sh"
PHASE05_SMOKE_SERVICE = REPO_ROOT / "distro" / "init" / "cyberdeck-phase05-smoke.service"
PHASE05_SMOKE_SH = REPO_ROOT / "distro" / "init" / "cyberdeck-phase05-smoke.sh"
SESSION_PROFILE_SH = REPO_ROOT / "distro" / "overlay" / "etc" / "profile.d" / "cyberdeck-session.sh"
SESSION_LAUNCHER = REPO_ROOT / "distro" / "overlay" / "usr" / "local" / "bin" / "cyberdeck-session"
DAEMON_SERVICE = REPO_ROOT / "distro" / "packages" / "cyberdeck-daemon.service"
DEBIAN_DIR = REPO_ROOT / "distro" / "packages" / "debian"
PKG_PROBE_DIR = REPO_ROOT / "work" / "phase05-pkg-probe"
CORE_MODEL_RS = REPO_ROOT / "crates" / "core" / "src" / "model.rs"

EXPECTED_DESKTOP_PACKAGES = frozenset(
    (
        "cage",
        "dbus-user-session",
        "fontconfig",
        "fonts-dejavu-core",
        "foot",
        "grim",
        "kbd",
        "libegl1",
        "libgl1-mesa-dri",
        "libgles2",
        "libpam-systemd",
        "libspa-0.2-modules",
        "libwayland-client0",
        "libwayland-cursor0",
        "libwayland-egl1",
        "libxkbcommon0",
        "mesa-libgallium",
        "pipewire",
        "pipewire-bin",
        "procps",
        "wireplumber",
        "wlr-randr",
    )
)
FORBIDDEN_DESKTOP_SUBSTRINGS = (
    "gnome",
    "kde",
    "plasma",
    "electron",
    "chromium",
    "firefox",
    "libreoffice",
    "gdm",
    "sddm",
    "lightdm",
    "qt5",
    "qt6",
    "gtk3",
    "gtk4",
)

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


def _find_openssl() -> str | None:
    if os.name == "nt":
        git_openssl = Path(r"C:\Program Files\Git\usr\bin\openssl.exe")
        if git_openssl.is_file():
            return str(git_openssl)
    return shutil.which("openssl")


def _parse_deb_packages_xz(path: Path) -> dict[str, dict[str, str]]:
    text = lzma.decompress(path.read_bytes()).decode("utf-8", errors="replace")
    out: dict[str, dict[str, str]] = {}
    for stanza in text.split("\n\n"):
        if not stanza.strip():
            continue
        fields: dict[str, str] = {}
        cur: str | None = None
        for line in stanza.splitlines():
            if line.startswith((" ", "\t")):
                if cur is not None:
                    fields[cur] += "\n" + line
            elif ":" in line:
                key, val = line.split(":", 1)
                cur = key.strip()
                fields[cur] = val.strip()
        pkg = fields.get("Package")
        if pkg:
            out[pkg] = fields
    return out


def _create_synthetic_bundle(
    root: Path,
    build_id: str = "virtual-x86_64-20261221T023000Z-abcdef123456",
    profile: str = "console",
) -> Path:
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
        "profile": profile,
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


class TestWave3SourceLockDesktopPackages(unittest.TestCase):
    """Wave 3 regressions for config/sources.lock.json desktop_packages."""

    def test_desktop_packages_schema_dbus_alignment_and_no_bloat(self) -> None:
        lock = json.loads(_read_text(LOCK_PATH), object_pairs_hook=_reject_dup_keys)
        amd64 = lock["debian"]["architectures"]["amd64"]
        arm64 = lock["debian"]["architectures"]["arm64"]
        self.assertEqual(arm64["verification_status"], "UNRESOLVED")
        self.assertIsNone(arm64["repositories"])
        self.assertIsNone(arm64["packages"])

        repos = {r["name"]: r for r in amd64["repositories"]}
        console_pkgs = amd64["packages"]
        desktop_pkgs = amd64["desktop_packages"]
        self.assertTrue(EXPECTED_DESKTOP_PACKAGES.issubset(set(desktop_pkgs)))
        self.assertEqual(
            desktop_pkgs["dbus-user-session"]["version"],
            console_pkgs["dbus"]["version"],
            "dbus-user-session must match console dbus version to prevent dbus-daemon APT conflict",
        )
        for name, meta in desktop_pkgs.items():
            low = name.lower()
            for banned in FORBIDDEN_DESKTOP_SUBSTRINGS:
                self.assertNotIn(banned, low, f"Forbidden desktop package {name!r}")
            self.assertIn("repo", meta, f"desktop_packages.{name} must use unified 'repo' key")
            self.assertIn(meta["repo"], repos)
            self.assertEqual(meta["verification_status"], "VERIFIED")
            self.assertRegex(meta["sha256"], HEX64_RE)
            self.assertGreater(meta["size_bytes"], 0)
            self.assertTrue(meta["url"].startswith("https://snapshot.debian.org/"))

    def test_desktop_packages_match_cached_packages_xz_digests(self) -> None:
        trixie_xz = PKG_PROBE_DIR / "trixie-Packages.xz"
        sec_xz = PKG_PROBE_DIR / "sec-Packages.xz"
        if not trixie_xz.is_file() or not sec_xz.is_file():
            self.skipTest("Cached work/phase05-pkg-probe Packages.xz files not present")

        lock = json.loads(_read_text(LOCK_PATH), object_pairs_hook=_reject_dup_keys)
        amd64 = lock["debian"]["architectures"]["amd64"]
        repos = {r["name"]: r for r in amd64["repositories"]}

        indexes: dict[str, dict[str, dict[str, str]]] = {}
        for path, repo_name in ((trixie_xz, "trixie-base"), (sec_xz, "trixie-security")):
            raw_xz = path.read_bytes()
            self.assertEqual(len(raw_xz), repos[repo_name]["packages_xz_size_bytes"])
            self.assertEqual(_sha256_bytes(raw_xz), repos[repo_name]["packages_xz_sha256"])
            indexes[repo_name] = _parse_deb_packages_xz(path)

        for name, meta in amd64["desktop_packages"].items():
            repo_name = meta["repo"]
            entry = indexes[repo_name].get(name)
            self.assertIsNotNone(entry, f"{name} missing from {repo_name} Packages.xz")
            assert entry is not None
            self.assertEqual(meta["version"], entry["Version"], name)
            self.assertEqual(meta["architecture"], entry["Architecture"], name)
            self.assertEqual(meta["filename"], entry["Filename"], name)
            self.assertEqual(meta["size_bytes"], int(entry["Size"]), name)
            self.assertEqual(meta["sha256"], entry["SHA256"], name)
            expected_url = repos[repo_name]["url"].rstrip("/") + "/" + entry["Filename"]
            self.assertEqual(meta["url"], expected_url, name)


class TestWave3TelemetryDebAndWorkflows(unittest.TestCase):
    """Wave 3 regressions for build-telemetry-deb.sh, workflows, and shell hygiene."""

    def test_build_telemetry_deb_sh_guards_and_syntax(self) -> None:
        text = _read_text(BUILD_TELEMETRY_DEB_SH)
        self.assertNotIn(b"\r", BUILD_TELEMETRY_DEB_SH.read_bytes())
        self.assertIn("set -euo pipefail", text)
        self.assertIn('[[ "${PKG_ARCH}" == "amd64" ]]', text)
        self.assertIn("readelf -h", text)
        self.assertIn("Advanced Micro Devices X86-64", text)
        self.assertIn("dpkg-shlibdeps", text)
        self.assertIn("dpkg-deb --root-owner-group --build", text)
        self.assertIn("systemd-analyze", text)
        self.assertIn("install -m 0755", text)
        self.assertIn("install -m 0644", text)
        self.assertNotRegex(
            text,
            r"printf\s+[^\n]*\|\s*grep\s+-[A-Za-z]*q",
            "Use <<< here-strings instead of printf | grep -q under pipefail",
        )
        bash = _find_bash()
        if bash:
            proc = subprocess.run(
                [bash, "-n", str(BUILD_TELEMETRY_DEB_SH)],
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertEqual(proc.returncode, 0, proc.stderr)

    def test_all_linux_scripts_lf_shebang_no_sc2155_and_no_posix_re_dup_max(self) -> None:
        scripts = [
            *sorted((REPO_ROOT / "scripts" / "linux").glob("*.sh")),
            *sorted((REPO_ROOT / "distro" / "init").glob("*.sh")),
            *sorted((REPO_ROOT / "distro" / "overlay" / "etc" / "profile.d").glob("*.sh")),
            SESSION_LAUNCHER,
            DEBIAN_DIR / "postinst",
            DEBIAN_DIR / "prerm",
            DEBIAN_DIR / "postrm",
        ]
        bash = _find_bash()
        for path in scripts:
            raw = path.read_bytes()
            self.assertNotIn(b"\r", raw, f"CR byte found in {path}")
            lines = raw.decode("utf-8").splitlines()
            self.assertTrue(lines, f"Empty script {path}")
            first = lines[0]
            self.assertTrue(
                first.startswith("#!") or "shellcheck shell=" in first,
                f"SC2148 risk (missing shebang or '# shellcheck shell=' directive) in {path.relative_to(REPO_ROOT)}:1",
            )
            for idx, line in enumerate(lines, start=1):
                stripped = line.lstrip()
                if stripped.startswith("#"):
                    continue
                self.assertNotRegex(
                    line,
                    r"\blocal\s+[A-Za-z_][A-Za-z0-9_]*=\"?\$\((?!\()",
                    f"SC2155 in {path.relative_to(REPO_ROOT)}:{idx}: {stripped}",
                )
                for _lo, hi in re.findall(r"\{(\d+),(\d+)\}", line):
                    self.assertLessEqual(
                        int(hi),
                        255,
                        f"POSIX ERE RE_DUP_MAX (>255) trap in {path.relative_to(REPO_ROOT)}:{idx}: {stripped}",
                    )
            if bash:
                proc = subprocess.run(
                    [bash, "-n", str(path)],
                    capture_output=True,
                    text=True,
                    check=False,
                )
                self.assertEqual(proc.returncode, 0, f"bash -n failed on {path}: {proc.stderr}")

    def test_wave3_workflows_two_job_gating_safety_and_cli_parity(self) -> None:
        bv_text = _read_text(BUILD_VIRTUAL_YML)
        val_text = _read_text(VALIDATE_YML)
        for path, text in ((BUILD_VIRTUAL_YML, bv_text), (VALIDATE_YML, val_text)):
            self.assertNotIn(b"\r", path.read_bytes())
            self.assertIn("distro/overlay/etc/profile.d/*.sh", text)
            self.assertIn("distro/overlay/usr/local/bin/cyberdeck-session", text)
            self.assertIn("distro/packages/debian/postinst", text)
            self.assertIn("distro/packages/debian/prerm", text)
            self.assertIn("distro/packages/debian/postrm", text)
            self.assertRegex(text, r"shellcheck\s+-S\s+warning\s+-x")

        self.assertNotIn("actions/download-artifact", bv_text, "Avoid node20 download-artifact@v6")
        self.assertIn(
            'cb_require_id "desktop_build_id" "${INPUT_BUILD_ID}-desktop"',
            bv_text,
            "phase05-desktop must validate BUILD_ID + '-desktop' <= 128 chars",
        )
        self.assertIn(
            "json.JSONDecodeError",
            bv_text,
            "CYBERDECK_METRICS extraction must guard against malformed JSON lines",
        )
        for flag in (
            "--telemetry-deb",
            "--shell-bin",
            "--marker-prefix CYBERDECK_BOOT_OK",
            "--marker-prefix CYBERDECK_PHASE04_OK",
            "--marker-prefix CYBERDECK_PHASE05_OK",
            "--graphics-device virtio-vga",
            "--capture-screendump",
            "cyberdeck.phase04_smoke=1",
            "cyberdeck.phase05_smoke=1",
        ):
            self.assertIn(flag, bv_text, f"build-virtual.yml missing {flag!r}")
        self.assertNotIn("--cyberdeck-deb", bv_text)

        if yaml is not None:
            for wf_path in (BUILD_VIRTUAL_YML, VALIDATE_YML):
                doc = yaml.safe_load(_read_text(wf_path))
                self.assertEqual(doc.get("permissions"), {"contents": "read"})
                for jname, job in doc["jobs"].items():
                    for step in job.get("steps", []):
                        uses = step.get("uses")
                        if uses:
                            _, pin = uses.rsplit("@", 1)
                            self.assertRegex(pin, HEX40_RE, f"{wf_path.name}:{jname}: {uses}")
                        run_block = step.get("run")
                        if run_block:
                            self.assertNotIn(
                                "${{",
                                run_block,
                                f"Disallowed expression interpolation in run: ({wf_path.name}:{jname}:{step.get('name')})",
                            )
            bv_doc = yaml.safe_load(bv_text)
            self.assertEqual(bv_doc["jobs"]["phase05-desktop"]["needs"], "phase04-console")


class TestWave3DevLoginAndStartVirtualSecurity(unittest.TestCase):
    """Wave 3 security & runtime regressions for dev-login and Start-Virtual.ps1."""

    def test_dev_login_unit_and_script_security_invariants(self) -> None:
        svc = _read_text(DEV_LOGIN_SERVICE)
        sh = _read_text(DEV_LOGIN_SH)
        self.assertIn("ConditionKernelCommandLine=cyberdeck.dev_login=1", svc)
        self.assertNotIn("ConditionPathExists=", svc)
        self.assertIn("/dev/disk/by-id/virtio-cddevauth", sh)
        self.assertIn("attempt<100", sh)
        self.assertIn("Before=getty@tty1.service serial-getty@ttyS0.service", svc)
        self.assertIn("CYBERDECK_DEV_AUTH_V1", sh)
        self.assertIn("chpasswd -e >/dev/null 2>&1", sh)
        self.assertIn("bs=4096 count=1", sh)
        self.assertNotIn("root:", sh)
        for line in sh.splitlines():
            if "line2" in line and ("echo " in line or "printf " in line):
                self.assertIn(
                    "| chpasswd -e >/dev/null 2>&1",
                    line,
                    f"Potential hash leak in cyberdeck-dev-login.sh: {line!r}",
                )

    def test_dev_login_behavioral_validation_with_real_openssl_hash(self) -> None:
        bash = _find_bash()
        openssl_bin = _find_openssl()
        if not bash or not openssl_bin:
            self.skipTest("Git Bash or OpenSSL not installed on this host")

        synthetic_secret = f"SYNTHETIC_INTEGRATION_TEST_{secrets.token_hex(8)}"
        pw_proc = subprocess.run(
            [openssl_bin, "passwd", "-6", "-stdin"],
            input=synthetic_secret + "\n",
            capture_output=True,
            text=True,
            check=True,
        )
        pw_hash = pw_proc.stdout.strip()
        self.assertRegex(pw_hash, r"^\$6\$[A-Za-z0-9./$+=_-]{20,256}$")

        with tempfile.TemporaryDirectory(prefix="cyberdeck-dev-login-") as td:
            root = Path(td)
            bin_dir = root / "bin"
            bin_dir.mkdir()
            captured = root / "chpasswd_stdin.txt"
            stub_chpasswd = bin_dir / "chpasswd"
            stub_chpasswd.write_text(
                f"#!/usr/bin/env bash\n"
                f'[[ "${{1:-}}" == "-e" ]] || exit 9\n'
                f'cat > "{captured.as_posix()}"\n',
                encoding="utf-8",
                newline="\n",
            )
            stub_chpasswd.chmod(0o755)
            stub_id = bin_dir / "id"
            stub_id.write_text(
                "#!/usr/bin/env bash\n"
                'if [[ "${1:-}" == "-u" && "${2:-}" == "cyber" ]]; then echo 1000; exit 0; fi\n'
                "exit 1\n",
                encoding="utf-8",
                newline="\n",
            )
            stub_id.chmod(0o755)

            state_dir = root / "state"
            dev_file = root / "dev-auth.raw"

            def _to_posix_for_bash(p: Path) -> str:
                s = p.as_posix()
                if len(s) >= 2 and s[1] == ":" and s[0].isalpha():
                    return f"/{s[0].lower()}{s[2:]}"
                return s

            def run_case(payload: bytes) -> subprocess.CompletedProcess[str]:
                if captured.exists():
                    captured.unlink()
                padded = payload + b"\x00" * max(0, 4096 - len(payload))
                dev_file.write_bytes(padded)
                env = os.environ.copy()
                env["CYBERDECK_DEV_AUTH_DEVICE"] = _to_posix_for_bash(dev_file)
                env["CYBERDECK_STATE_DIR"] = _to_posix_for_bash(state_dir)
                stub_bin_posix = _to_posix_for_bash(bin_dir)
                return subprocess.run(
                    [
                        bash,
                        "-c",
                        'export PATH="$1:$PATH"; exec bash "$2"',
                        "_",
                        stub_bin_posix,
                        _to_posix_for_bash(DEV_LOGIN_SH),
                    ],
                    env=env,
                    capture_output=True,
                    text=True,
                    check=False,
                )

            ok = run_case(f"CYBERDECK_DEV_AUTH_V1\ncyber:{pw_hash}\n".encode("ascii"))
            self.assertEqual(ok.returncode, 0, ok.stderr)
            self.assertIn("CYBERDECK_DEV_LOGIN_CONFIGURED", ok.stdout)
            self.assertNotIn(pw_hash, ok.stdout)
            self.assertNotIn(pw_hash, ok.stderr)
            self.assertEqual(captured.read_text(encoding="utf-8"), f"cyber:{pw_hash}\n")
            self.assertTrue((state_dir / "password-initialized").is_file())

            # Negative cases must all fail closed and never invoke chpasswd.
            negatives = [
                f"CYBERDECK_DEV_AUTH_V1\ncyber:{pw_hash[:-1]}\n".encode("ascii"),
                f"CYBERDECK_DEV_AUTH_V1\nroot:{pw_hash}\n".encode("ascii"),
                f"WRONG_MAGIC\ncyber:{pw_hash}\n".encode("ascii"),
                f"CYBERDECK_DEV_AUTH_V1\ncyber:{pw_hash}\nextra:line\n".encode("ascii"),
                f"CYBERDECK_DEV_AUTH_V1\n\ncyber:{pw_hash}\n".encode("ascii"),
                f"CYBERDECK_DEV_AUTH_V1\ncyber:{pw_hash}\x00extra\n".encode("ascii"),
                f"CYBERDECK_DEV_AUTH_V1\ncyber:{pw_hash};id\n".encode("ascii"),
                b"CYBERDECK_DEV_AUTH_V1\ncyber:$6$short$hash\n",
                b"CYBERDECK_DEV_AUTH_V1\ncyber:$6$" + b"A" * 260 + b"\n",
                b"",
            ]
            for idx, bad_payload in enumerate(negatives):
                res = run_case(bad_payload)
                self.assertNotEqual(res.returncode, 0, f"Negative case {idx} unexpectedly succeeded")
                self.assertFalse(captured.exists(), f"Negative case {idx} invoked chpasswd")
                self.assertNotIn(pw_hash, res.stdout)
                self.assertNotIn(pw_hash, res.stderr)

    def test_start_virtual_dev_login_icacls_delete_and_qemu_11_2_devices(self) -> None:
        sv = _read_text(START_VIRTUAL_PS1)
        self.assertIn("Read-Host", sv)
        self.assertIn("-AsSecureString", sv)
        self.assertIn("ZeroFreeBSTR", sv)
        self.assertIn("passwd -6 -stdin", sv)
        self.assertIn(":(R,W,D)", sv, "icacls must include DELETE (D) so finally can remove dev-auth.raw")
        self.assertNotIn(":(R,W)'", sv)
        self.assertIn("if=none,id=cddevauth0,readonly=on", sv)
        self.assertIn("virtio-blk-pci,drive=cddevauth0,serial=cddevauth", sv)
        self.assertNotRegex(
            sv,
            r"format=raw,if=virtio,serial=cddevauth",
            "QEMU 11.2.0 rejects serial= on -drive; attach via -device virtio-blk-pci",
        )
        self.assertIn("loglevel=3 quiet systemd.show_status=auto", sv)
        self.assertIn("$VerboseConsole", sv)
        self.assertIn("$ConsoleRecovery", sv)
        self.assertIn("cyberdeck.console=1", sv)
        self.assertIn("virtio-vga,edid=on,xres=", sv)
        # Ensure dev-auth wipe+delete runs unconditionally BEFORE the -KeepOverlay guard.
        fin_pos = sv.find("Remove-DevAuthDiskImage -Path $devAuthPath")
        keep_pos = sv.find("if (-not $KeepOverlay")
        self.assertGreater(fin_pos, 0)
        self.assertGreater(keep_pos, fin_pos)

        qemu = _find_qemu_tool("qemu-system-x86_64")
        if not qemu:
            self.skipTest("QEMU binary not installed on this host")

        with tempfile.TemporaryDirectory(prefix="cyberdeck, devauth ") as td:
            base_dir = Path(td)
            dev_img = base_dir / "dev, auth.raw"
            dev_img.write_bytes(b"\x00" * 65536)
            esc_dev = str(dev_img).replace(",", ",,")
            missing_kernel = base_dir / "nonexistent-kernel"

            # Rejected: serial= on -drive
            r_bad = subprocess.run(
                [
                    qemu, "-machine", "q35", "-accel", "tcg", "-display", "none",
                    "-drive", f"file={esc_dev},format=raw,if=virtio,serial=cddevauth,readonly=on",
                    "-kernel", str(missing_kernel), "-no-reboot",
                ],
                capture_output=True, text=True, check=False,
            )
            self.assertIn("does not support the option 'serial'", r_bad.stderr)

            # Accepted: if=none + -device virtio-blk-pci,drive=...,serial=cddevauth + virtio-vga 1280x800
            r_ok = subprocess.run(
                [
                    qemu, "-machine", "q35", "-accel", "tcg", "-display", "none",
                    "-drive", f"file={esc_dev},format=raw,if=none,id=cddevauth0,readonly=on",
                    "-device", "virtio-blk-pci,drive=cddevauth0,serial=cddevauth",
                    "-device", "virtio-vga,edid=on,xres=1280,yres=800",
                    "-kernel", str(missing_kernel), "-no-reboot",
                ],
                capture_output=True, text=True, check=False,
            )
            self.assertNotIn("does not support the option 'serial'", r_ok.stderr)
            self.assertNotIn("Invalid parameter", r_ok.stderr)
            self.assertIn("could not open kernel file", r_ok.stderr)


class TestWave3Phase04Phase05AndSessionParity(unittest.TestCase):
    """Cross-stage parity for Phase 04/05 smoke units, session launch, build-virtual.sh, and qemu_smoke.py."""

    def test_phase04_daemon_and_smoke_match_rust_snapshot_schema(self) -> None:
        model_rs = _read_text(CORE_MODEL_RS)
        for field in ("memory_total_bytes", "memory_available_bytes", "cpu_percent", "uptime_seconds", "battery_percent"):
            self.assertIn(f"pub {field}:", model_rs)
        p04_sh = _read_text(PHASE04_SMOKE_SH)
        p04_svc = _read_text(PHASE04_SMOKE_SERVICE)
        daemon_svc = _read_text(DAEMON_SERVICE)

        self.assertIn("ConditionKernelCommandLine=cyberdeck.phase04_smoke=1", p04_svc)
        self.assertIn("User=cyberdeck", daemon_svc)
        self.assertIn("RuntimeDirectory=cyberdeck", daemon_svc)
        self.assertIn("RuntimeDirectoryMode=0750", daemon_svc)
        self.assertIn("UMask=0117", daemon_svc)
        self.assertIn("RestrictAddressFamilies=AF_UNIX", daemon_svc)
        self.assertIn("750:cyberdeck:cyberdeck", p04_sh)
        self.assertIn("660:cyberdeck:cyberdeck", p04_sh)
        self.assertIn("nobody", p04_sh)
        self.assertIn("PHASE04_GUEST_METRICS sample=%s cpu_percent=%s memory_used_bytes=%s", p04_sh)
        self.assertIn("memory_available_bytes", p04_sh)
        self.assertIn("proc_mem_bytes - available", p04_sh)
        self.assertIn("cpu >= 0 && cpu <= 100", p04_sh)
        for stage in ("initial", "restart"):
            self.assertIn(f'verify_status_json "{stage}"', p04_sh)
        self.assertIn("memory_total_bytes", p04_sh)
        self.assertIn("uptime_seconds", p04_sh)
        self.assertIn("battery_percent", p04_sh)
        self.assertIn("systemctl restart cyberdeck-daemon.service", p04_sh)
        self.assertIn("systemd-analyze verify", p04_sh)
        self.assertIn("printf 'CYBERDECK_PHASE04_OK:%s \\n' \"${BUILD_ID}\"", p04_sh)

    def test_session_autolaunch_and_phase05_smoke_contracts(self) -> None:
        prof = _read_text(SESSION_PROFILE_SH)
        launcher = _read_text(SESSION_LAUNCHER)
        p05_svc = _read_text(PHASE05_SMOKE_SERVICE)
        p05_sh = _read_text(PHASE05_SMOKE_SH)

        self.assertTrue(prof.startswith("# shellcheck shell=sh"), "SC2148 guard required on cyberdeck-session.sh")
        for needle in (
            "[ ! -t 0 ] || [ ! -t 1 ]",
            '"$(id -u)" -eq 0',
            '"/dev/tty1"',
            ".cyberdeck-no-gui",
            "console=1",
            "PROFILE=desktop",
        ):
            self.assertIn(needle, prof, f"cyberdeck-session.sh missing {needle!r}")
        self.assertIn("MAX_RESTARTS=2", launcher)
        self.assertIn("WLR_RENDERER", launcher)
        self.assertIn("pixman", launcher)
        self.assertIn("SLINT_BACKEND", launcher)
        self.assertIn("winit-software", launcher)

        self.assertIn("ConditionKernelCommandLine=cyberdeck.phase05_smoke=1", p05_svc)
        self.assertIn("ldd", p05_sh)
        self.assertIn("foot", p05_sh)
        self.assertIn("pipewire", p05_sh)
        ordered = [
            "await_ui_ipc LIVE 0",
            "systemctl stop cyberdeck-daemon.service",
            "await_ui_ipc RETRY",
            "systemctl restart cyberdeck-daemon.service",
            'await_ui_ipc LIVE "${before_restart}"',
            "PHASE05_DAEMON_RESTART_SURVIVED:OK",
        ]
        positions = [p05_sh.index(step) for step in ordered]
        self.assertEqual(positions, sorted(positions))
        self.assertIn("CYBERDECK_SMOKE_IPC=1", p05_sh)
        self.assertIn("WLR_RENDERER=pixman", p05_sh)
        self.assertIn("SLINT_BACKEND=winit-software", p05_sh)

        # Regression: launch_cage_attempt must wait > 25s (seq >= 60 * 0.5s) so slow TCG PipeWire does not kill Cage.
        wait_match = re.search(r"launch_cage_attempt\(\).*?for _ in \$\(seq 1 (\d+)\);", p05_sh, re.DOTALL)
        self.assertIsNotNone(wait_match)
        assert wait_match is not None
        self.assertGreaterEqual(
            int(wait_match.group(1)),
            60,
            "launch_cage_attempt wait loop must accommodate PipeWire startup under TCG",
        )

        # Emit CYBERDECK_PHASE05_OK while Cage+shell are still live and hold >= 3s for QMP screendump.
        marker_pos = p05_sh.find("printf 'CYBERDECK_PHASE05_OK:%s \\n' \"${BUILD_ID}\"")
        hold_pos = p05_sh.find("sleep 5", marker_pos)
        stop_pos = p05_sh.find("stop_cage_session", marker_pos)
        self.assertGreater(marker_pos, 0)
        self.assertGreater(hold_pos, marker_pos)
        self.assertGreater(stop_pos, hold_pos)

    def test_build_virtual_sh_single_desktop_install_and_flag_parity(self) -> None:
        bv = _read_text(BUILD_VIRTUAL_SH)
        self.assertEqual(
            len(re.findall(r"readarray -t DESKTOP_SPECS", bv)),
            1,
            "build-virtual.sh must install DESKTOP_SPECS exactly once (inside apt-get update/resolv.conf window)",
        )
        upd_pos = bv.find("install_temp_resolv_conf\n")
        dp_pos = bv.find("readarray -t DESKTOP_SPECS")
        rest_pos = bv.find("restore_guest_resolv_conf\n", upd_pos)
        self.assertGreater(dp_pos, upd_pos)
        self.assertGreater(rest_pos, dp_pos)
        self.assertIn("--telemetry-deb", bv)
        self.assertNotIn("--cyberdeck-deb", bv)
        self.assertIn("--shell-bin", bv)
        self.assertIn("passwd -l cyber", bv)
        self.assertIn("chpasswd", bv)

    def test_verify_artifacts_and_qemu_smoke_profile_and_marker_parity(self) -> None:
        va_code = _extract_embedded_python(
            _read_text(VERIFY_ARTIFACTS_SH),
            r"# --- BEGIN CYBERDECK VERIFY PYTHON ---\n(.*?)\n# --- END CYBERDECK VERIFY PYTHON ---",
        )
        with tempfile.TemporaryDirectory(prefix="cyberdeck-profile-parity-") as td:
            for profile in ("console", "desktop"):
                bundle = _create_synthetic_bundle(Path(td) / profile, profile=profile)
                r_va = subprocess.run([sys.executable, "-c", va_code, str(bundle)], capture_output=True, text=True, check=False)
                self.assertEqual(r_va.returncode, 0, r_va.stderr)
                verified = qemu_smoke.verify_artifact_bundle(bundle)
                self.assertEqual(verified.manifest["profile"], profile)

            bad = _create_synthetic_bundle(Path(td) / "bad", profile="gaming")
            r_va_bad = subprocess.run([sys.executable, "-c", va_code, str(bad)], capture_output=True, text=True, check=False)
            self.assertNotEqual(r_va_bad.returncode, 0)
            with self.assertRaises(qemu_smoke.ArtifactValidationError):
                qemu_smoke.verify_artifact_bundle(bad)

        # Verify qemu_smoke.py marker prefixes & zero default QMP port.
        self.assertEqual(
            set(qemu_smoke.MARKER_PREFIX_TO_FAIL),
            {
                "CYBERDECK_BOOT_OK",
                "CYBERDECK_PHASE04_OK",
                "CYBERDECK_PHASE05_OK",
                "CYBERDECK_PHASE06_OK",
            },
        )
        cmd = qemu_smoke.build_qemu_command(
            qemu_bin="qemu-system-x86_64",
            kernel_path=Path("k"),
            initrd_path=Path("i"),
            drive_path=Path("d"),
            graphics_device="virtio-vga",
        )
        self.assertNotIn("-qmp", cmd)
        self.assertIn("virtio-vga,edid=on,xres=1280,yres=800", cmd)
        self.assertIn("-nic", cmd)
        self.assertEqual(cmd[cmd.index("-nic") + 1], "none")


if __name__ == "__main__":
    unittest.main()
