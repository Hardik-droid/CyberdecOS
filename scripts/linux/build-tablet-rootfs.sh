#!/usr/bin/env bash
# CyberDeck OS — Phase 14A Minimal Debian 13 (trixie) ARM64 Tablet Rootfs Builder
#
# Safety & architecture invariants:
#   - Builds a minimal Debian 13 (trixie) arm64 userspace ONLY (no VM kernel, no grub,
#     no initramfs-tools, no GNOME/KDE/Electron, no Xorg suite, no VM smoke service).
#   - Fails closed if config/arm64-sources.lock.json is missing/malformed/unverified,
#     if keyring/snapshot hashes fail, or if qemu-aarch64 binfmt lacks enabled + F flag.
#   - Locks root and cyber accounts (zero default shared passwords).
#   - Never runs fastboot, never touches block devices, never flashes hardware.
#   - Emits rootfs-tablet-arm64.tar.xz, rootfs-tablet-arm64.squashfs, size report,
#     package-manifest.txt, manifest.json (allow_flash: false, hardware_boot: NOT_STARTED,
#     ci_only: true), and SHA256SUMS.
set -euo pipefail
IFS=$'\n\t'

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"

OUT_DIR=""
LOCK_FILE="${REPO_ROOT}/config/arm64-sources.lock.json"
KEYRING_OVERRIDE=""
CYBERDECKD_BIN=""
CYBERDECKCTL_BIN=""
SHELL_BIN=""
WORKSPACE_BASE="${CYBERDECK_WORK_DIR:-${REPO_ROOT}/work}"
BUILD_ID=""
SQUASHFS_COMP="xz"
DRY_RUN=0

STAGING_ROOT=""
TEMP_KEYRING_DIR=""
LOG_FILE=""
TRACKED_MOUNTS=()
RESOLV_CONF_BACKUP=""
RESOLV_CONF_WAS_SYMLINK=0
RESOLV_CONF_LINK_TARGET=""
RESOLV_CONF_MODIFIED=0

# Minimal Debian 13 (trixie) arm64 tablet userspace package set.
# Every entry was verified against snapshot 20261220T204557Z / 20261220T231429Z Packages.xz.
# Note: Debian's cage (0.2.0-2) declares a hard Depends on xwayland; xserver-xorg* is excluded.
TABLET_PACKAGES=(
    systemd-sysv
    systemd
    udev
    dbus
    dbus-user-session
    libpam-runtime
    libpam-modules
    libpam-systemd
    cage
    seatd
    libwayland-client0
    libwayland-server0
    libwayland-egl1
    libwayland-cursor0
    libinput10
    libdrm2
    libpixman-1-0
    libegl-mesa0
    libegl1
    libgles2
    mesa-libgallium
    foot
    fonts-dejavu-core
    fontconfig
    libfontconfig1
    xkb-data
    libxkbcommon0
    e2fsprogs
    coreutils
    procps
    util-linux
    iproute2
    iputils-ping
    ca-certificates
    kmod
    passwd
    bash
)

# Strictly forbidden package patterns (fail closed if any appear in dpkg-query -W).
FORBIDDEN_PKG_REGEX='^(linux-image(-|$)|grub(-|$)|initramfs-tools(-|$)|gnome(-|$)|kde(-|$)|plasma(-|$)|electron(-|$)|xserver-xorg(-|$))'
FORBIDDEN_SYSTEMD_UNITS=(
    "cyberdeck-arm64-smoke.service"
    "cyberdeck-smoke-test.service"
    "cyberdeck-phase04-smoke.service"
    "cyberdeck-phase05-smoke.service"
    "cyberdeck-phase06-smoke.service"
    "cyberdeck-dev-login.service"
)

cd_log() {
    local msg
    msg="[$(date -u '+%Y-%m-%dT%H:%M:%SZ')] $*"
    printf '%s\n' "${msg}"
    if [[ -n "${LOG_FILE}" ]]; then
        printf '%s\n' "${msg}" >> "${LOG_FILE}"
    fi
}

cd_die() {
    cd_log "ERROR: $*" >&2
    exit 1
}

cd_cleanup() {
    local rc=$?
    local idx mp unmount_failed=0
    if [[ ${#TRACKED_MOUNTS[@]} -gt 0 ]]; then
        for (( idx=${#TRACKED_MOUNTS[@]}-1; idx>=0; idx-- )); do
            mp="${TRACKED_MOUNTS[${idx}]}"
            if [[ -z "${STAGING_ROOT}" || "${mp}" != "${STAGING_ROOT}"/* ]]; then
                printf 'WARN: Skipping untracked mount path outside staging root: %s\n' "${mp}" >&2
                unmount_failed=1
                continue
            fi
            if ! command -v mountpoint >/dev/null 2>&1; then
                printf 'WARN: mountpoint tool unavailable; refusing to delete staging root with tracked mount: %s\n' "${mp}" >&2
                unmount_failed=1
                continue
            fi
            if mountpoint -q "${mp}"; then
                if ! umount -- "${mp}"; then
                    printf 'WARN: Failed to unmount %s\n' "${mp}" >&2
                fi
                if mountpoint -q "${mp}"; then
                    printf 'WARN: Mount remains active after umount attempt: %s\n' "${mp}" >&2
                    unmount_failed=1
                fi
            fi
        done
    fi
    if [[ "${unmount_failed}" -ne 0 ]]; then
        printf 'ERROR: Refusing to remove staging root %s while mount(s) remain active or unverified. Unmount manually first.\n' "${STAGING_ROOT:-<empty>}" >&2
        if [[ "${rc}" -eq 0 ]]; then
            rc=1
        fi
        return "${rc}"
    fi
    if [[ -n "${STAGING_ROOT}" && "${STAGING_ROOT}" != "/" && -d "${STAGING_ROOT}" ]]; then
        rm -rf --one-file-system -- "${STAGING_ROOT}" || true
    fi
    if [[ -n "${TEMP_KEYRING_DIR}" && "${TEMP_KEYRING_DIR}" != "/" && -d "${TEMP_KEYRING_DIR}" ]]; then
        rm -rf --one-file-system -- "${TEMP_KEYRING_DIR}" || true
    fi
    if [[ -n "${RESOLV_CONF_BACKUP}" && -f "${RESOLV_CONF_BACKUP}" ]]; then
        rm -f -- "${RESOLV_CONF_BACKUP}" || true
    fi
    return "${rc}"
}
trap cd_cleanup EXIT

usage() {
    cat >&2 <<'EOF'
Usage: bash scripts/linux/build-tablet-rootfs.sh --out <dir> --cyberdeckd <bin> --cyberdeckctl <bin> --shell-bin <bin> [options]

Options:
  --out <dir>              Explicit empty/new output directory for tablet rootfs bundle
  --lock <file>            ARM64 source lock JSON (default: config/arm64-sources.lock.json)
  --keyring <file>         Pre-fetched debian-archive-keyring.gpg (must match lock SHA-256)
  --cyberdeckd <bin>       Cross-compiled AArch64 cyberdeckd binary (required)
  --cyberdeckctl <bin>     Cross-compiled AArch64 cyberdeckctl binary (required)
  --shell-bin <bin>        Cross-compiled AArch64 cyberdeck-shell binary (required)
  --workspace <dir>        Native Linux workspace directory for staging (default: work/)
  --build-id <id>          Explicit build ID ([A-Za-z0-9][A-Za-z0-9._-]{0,127})
  --squashfs-comp <codec>  SquashFS compression codec: xz (default) or zstd
  --dry-run                Validate arguments and lock file without building
  -h, --help               Show this help
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --out)
            [[ $# -ge 2 ]] || cd_die "Missing value for --out"
            OUT_DIR="$2"
            shift 2
            ;;
        --lock)
            [[ $# -ge 2 ]] || cd_die "Missing value for --lock"
            LOCK_FILE="$2"
            shift 2
            ;;
        --keyring)
            [[ $# -ge 2 ]] || cd_die "Missing value for --keyring"
            KEYRING_OVERRIDE="$2"
            shift 2
            ;;
        --cyberdeckd)
            [[ $# -ge 2 ]] || cd_die "Missing value for --cyberdeckd"
            CYBERDECKD_BIN="$2"
            shift 2
            ;;
        --cyberdeckctl)
            [[ $# -ge 2 ]] || cd_die "Missing value for --cyberdeckctl"
            CYBERDECKCTL_BIN="$2"
            shift 2
            ;;
        --shell-bin)
            [[ $# -ge 2 ]] || cd_die "Missing value for --shell-bin"
            SHELL_BIN="$2"
            shift 2
            ;;
        --workspace)
            [[ $# -ge 2 ]] || cd_die "Missing value for --workspace"
            WORKSPACE_BASE="$2"
            shift 2
            ;;
        --build-id)
            [[ $# -ge 2 ]] || cd_die "Missing value for --build-id"
            BUILD_ID="$2"
            shift 2
            ;;
        --squashfs-comp)
            [[ $# -ge 2 ]] || cd_die "Missing value for --squashfs-comp"
            SQUASHFS_COMP="$2"
            shift 2
            ;;
        --dry-run)
            DRY_RUN=1
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            cd_die "Unknown argument: $1"
            ;;
    esac
done

[[ -n "${OUT_DIR}" ]] || cd_die "Missing required --out <dir>."
[[ "${SQUASHFS_COMP}" == "xz" || "${SQUASHFS_COMP}" == "zstd" ]] \
    || cd_die "Invalid --squashfs-comp '${SQUASHFS_COMP}' (expected 'xz' or 'zstd')."
[[ -n "${CYBERDECKD_BIN}" && -f "${CYBERDECKD_BIN}" ]] || cd_die "Missing or invalid --cyberdeckd binary."
[[ -n "${CYBERDECKCTL_BIN}" && -f "${CYBERDECKCTL_BIN}" ]] || cd_die "Missing or invalid --cyberdeckctl binary."
[[ -n "${SHELL_BIN}" && -f "${SHELL_BIN}" ]] || cd_die "Missing or invalid --shell-bin binary."

if [[ -n "${BUILD_ID}" && ! "${BUILD_ID}" =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$ ]]; then
    cd_die "Invalid --build-id format: '${BUILD_ID}'"
fi

# Require Python 3.10+ for strict JSON validation and manifest generation.
command -v python3 >/dev/null 2>&1 || cd_die "python3 is required."
python3 -c 'import sys; raise SystemExit(0 if sys.version_info >= (3, 10) else 1)' \
    || cd_die "python3 >= 3.10 is required."

# Strictly validate config/arm64-sources.lock.json (fail closed on missing/tampered/unverified fields).
[[ -f "${LOCK_FILE}" ]] || cd_die "ARM64 source lock file not found: ${LOCK_FILE}"

LOCK_INFO_JSON="$(python3 - "${LOCK_FILE}" <<'PY'
import hashlib
import json
import re
import sys
from pathlib import Path

SHA256_RE = re.compile(r"^[0-9a-f]{64}$")

def reject_dups(pairs):
    out = {}
    for k, v in pairs:
        if k in out:
            raise SystemExit(f"Duplicate JSON key in arm64 lock: {k!r}")
        out[k] = v
    return out

def fail(msg):
    raise SystemExit(f"ARM64_LOCK_INVALID: {msg}")

def require_sha256(val, label):
    if not isinstance(val, str) or not SHA256_RE.fullmatch(val) or len(set(val)) == 1:
        fail(f"invalid {label}: {val!r}")
    return val

def require_snapshot_url(val, label):
    if not isinstance(val, str) or not val.startswith("https://snapshot.debian.org/"):
        fail(f"{label} must be an https://snapshot.debian.org/ URL (got {val!r})")
    return val.rstrip("/") + "/"

lock_path = Path(sys.argv[1])
raw = lock_path.read_bytes()
lock_sha256 = hashlib.sha256(raw).hexdigest()
data = json.loads(raw.decode("utf-8"), object_pairs_hook=reject_dups)

if data.get("schema_version") != 1:
    fail(f"schema_version must be 1 (got {data.get('schema_version')!r})")
if data.get("architecture") != "arm64":
    fail(f"architecture must be 'arm64' (got {data.get('architecture')!r})")
if data.get("debian_suite") != "trixie":
    fail(f"debian_suite must be 'trixie' (got {data.get('debian_suite')!r})")
if data.get("verification_status") != "VERIFIED":
    fail(f"verification_status must be 'VERIFIED' (got {data.get('verification_status')!r})")

upstream = data.get("tablet_tbx304l_upstream")
if not isinstance(upstream, dict) or upstream.get("allow_flash") is not False:
    fail("tablet_tbx304l_upstream.allow_flash must be false")

keyring = data.get("keyring")
if not isinstance(keyring, dict):
    fail("missing keyring section")
kr_url = keyring.get("deb_url")
if not isinstance(kr_url, str) or not kr_url.startswith("https://snapshot.debian.org/"):
    fail(f"keyring.deb_url must use https://snapshot.debian.org/ (got {kr_url!r})")
kr_deb_sha = require_sha256(keyring.get("deb_sha256"), "keyring.deb_sha256")
kr_gpg_sha = require_sha256(keyring.get("keyring_gpg_sha256"), "keyring.keyring_gpg_sha256")

snaps = data.get("debian_snapshots")
if not isinstance(snaps, dict):
    fail("missing debian_snapshots section")
base = snaps.get("base")
sec = snaps.get("security")
if not isinstance(base, dict) or not isinstance(sec, dict):
    fail("missing debian_snapshots.base or debian_snapshots.security")

base_url = require_snapshot_url(base.get("url"), "debian_snapshots.base.url")
sec_url = require_snapshot_url(sec.get("url"), "debian_snapshots.security.url")
base_pkg_sha = require_sha256(base.get("packages_xz_sha256"), "debian_snapshots.base.packages_xz_sha256")
sec_pkg_sha = require_sha256(sec.get("packages_xz_sha256"), "debian_snapshots.security.packages_xz_sha256")

print(json.dumps({
    "lock_sha256": lock_sha256,
    "keyring_deb_url": kr_url,
    "keyring_deb_sha256": kr_deb_sha,
    "keyring_gpg_sha256": kr_gpg_sha,
    "base_url": base_url,
    "base_timestamp": base.get("timestamp", ""),
    "base_packages_xz_sha256": base_pkg_sha,
    "security_url": sec_url,
    "security_timestamp": sec.get("timestamp", ""),
    "security_packages_xz_sha256": sec_pkg_sha,
}))
PY
)" || cd_die "ARM64 source lock verification failed."

lock_field() {
    python3 -c 'import json,sys; print(json.loads(sys.argv[1])[sys.argv[2]])' "${LOCK_INFO_JSON}" "$1"
}

LOCK_SHA256="$(lock_field lock_sha256)"
KEYRING_DEB_URL="$(lock_field keyring_deb_url)"
KEYRING_DEB_SHA256="$(lock_field keyring_deb_sha256)"
KEYRING_GPG_SHA256="$(lock_field keyring_gpg_sha256)"
BASE_URL="$(lock_field base_url)"
BASE_TIMESTAMP="$(lock_field base_timestamp)"
SECURITY_URL="$(lock_field security_url)"
SECURITY_TIMESTAMP="$(lock_field security_timestamp)"

# Verify Linux host when not running --dry-run.
if [[ "${DRY_RUN}" -eq 1 ]]; then
    cd_log "DRY_RUN: lock_sha256=${LOCK_SHA256} base=${BASE_URL} security=${SECURITY_URL} pkgs=${#TABLET_PACKAGES[@]} squashfs_comp=${SQUASHFS_COMP}"
    exit 0
fi

OS_NAME="$(uname -s 2>/dev/null || printf 'unknown')"
[[ "${OS_NAME}" == "Linux" ]] || cd_die "build-tablet-rootfs.sh must run on native Linux (detected: ${OS_NAME})."

validate_safe_dir() {
    local label="$1"
    local target="$2"
    local resolved
    resolved="$(realpath -m -- "${target}")" || cd_die "Failed to resolve ${label}: ${target}"
    case "${resolved}" in
        ""|"/"|"/bin"|"/boot"|"/dev"|"/etc"|"/home"|"/lib"|"/lib64"|"/opt"|"/proc"|"/root"|"/run"|"/sbin"|"/srv"|"/sys"|"/tmp"|"/usr"|"/var")
            cd_die "Refusing unsafe ${label} path: ${resolved}"
            ;;
    esac
    if [[ "${resolved}" == /dev/* || "${resolved}" == /proc/* || "${resolved}" == /sys/* || "${resolved}" == /boot/* || "${resolved}" == /etc/* || "${resolved}" == /usr/* ]]; then
        cd_die "Refusing system ${label} path: ${resolved}"
    fi
    printf '%s' "${resolved}"
}

OUT_DIR="$(validate_safe_dir "--out" "${OUT_DIR}")"
WORKSPACE_BASE="$(validate_safe_dir "--workspace" "${WORKSPACE_BASE}")"

if [[ -e "${OUT_DIR}" ]]; then
    [[ -d "${OUT_DIR}" ]] || cd_die "--out exists and is not a directory: ${OUT_DIR}"
    if [[ -n "$(ls -A -- "${OUT_DIR}")" ]]; then
        cd_die "--out directory is not empty (refusing to overwrite existing artifacts): ${OUT_DIR}"
    fi
fi

# Verify required Linux build tools.
for tool in mmdebstrap arch-test git curl sha256sum dpkg-deb dpkg-query file tar xz mksquashfs find du cp ln chmod chown chroot awk cut sort grep mktemp realpath mount umount mountpoint stat; do
    command -v "${tool}" >/dev/null 2>&1 || cd_die "Required build tool missing: ${tool}"
done

READELF_TOOL=""
if command -v aarch64-linux-gnu-readelf >/dev/null 2>&1; then
    READELF_TOOL="aarch64-linux-gnu-readelf"
elif command -v readelf >/dev/null 2>&1; then
    READELF_TOOL="readelf"
else
    cd_die "Required ELF inspection tool missing: aarch64-linux-gnu-readelf or readelf"
fi

# Fail closed if qemu-aarch64 binfmt is missing, disabled, or lacks fix-binary (F) flag.
verify_qemu_aarch64_binfmt() {
    local binfmt_entry="/proc/sys/fs/binfmt_misc/qemu-aarch64"
    [[ -e "${binfmt_entry}" ]] || cd_die "${binfmt_entry} is not registered."
    grep -qx "enabled" "${binfmt_entry}" || cd_die "qemu-aarch64 binfmt entry is not enabled."
    grep -q "^flags:.*F" "${binfmt_entry}" || cd_die "qemu-aarch64 binfmt entry is missing the fix-binary (F) flag required for chroot."
    arch-test arm64 || cd_die "arch-test arm64 failed."
}

verify_qemu_aarch64_binfmt

# Refuse staging on non-native Linux filesystems.
mkdir -p -- "${WORKSPACE_BASE}"
FS_TYPE="$(stat -f -c %T -- "${WORKSPACE_BASE}" 2>/dev/null || printf 'unknown')"
case "${FS_TYPE}" in
    ntfs|fuseblk|vfat|msdos|cifs|smb2|9p)
        cd_die "Workspace '${WORKSPACE_BASE}' is on '${FS_TYPE}'. Use a native Linux filesystem (ext4/tmpfs)."
        ;;
esac

# Resolve source commit and build ID.
if git -c "safe.directory=${REPO_ROOT}" -C "${REPO_ROOT}" rev-parse --verify HEAD >/dev/null 2>&1; then
    SOURCE_COMMIT="$(git -c "safe.directory=${REPO_ROOT}" -C "${REPO_ROOT}" rev-parse --short=12 HEAD)"
    if [[ -n "$(git -c "safe.directory=${REPO_ROOT}" -C "${REPO_ROOT}" status --porcelain)" ]]; then
        SOURCE_COMMIT="${SOURCE_COMMIT}-dirty"
    fi
else
    SOURCE_COMMIT="unknown"
fi

BUILT_AT_UTC="$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
if [[ -z "${BUILD_ID}" ]]; then
    BUILD_ID="tablet-tbx304l-p14a-$(date -u '+%Y%m%dT%H%M%SZ')-${SOURCE_COMMIT%%-*}"
fi

mkdir -p -- "${OUT_DIR}/reports"
LOG_FILE="${OUT_DIR}/build.log"
: > "${LOG_FILE}"

cd_log "Starting CyberDeck OS Phase 14A tablet ARM64 rootfs build: build_id=${BUILD_ID}"
cd_log "Source commit: ${SOURCE_COMMIT} | Lock SHA-256: ${LOCK_SHA256} | Workspace FS: ${FS_TYPE}"
cd_log "Snapshots: base=${BASE_TIMESTAMP} security=${SECURITY_TIMESTAMP} | SquashFS codec=${SQUASHFS_COMP}"

# Verify or fetch Debian 13 archive keyring with strict SHA-256 verification.
KEYRING_GPG=""
if [[ -n "${KEYRING_OVERRIDE}" ]]; then
    [[ -f "${KEYRING_OVERRIDE}" ]] || cd_die "--keyring file not found: ${KEYRING_OVERRIDE}"
    KEYRING_GPG="$(realpath -m -- "${KEYRING_OVERRIDE}")"
    ACTUAL_KR_SHA="$(sha256sum -- "${KEYRING_GPG}" | cut -d' ' -f1)"
    [[ "${ACTUAL_KR_SHA}" == "${KEYRING_GPG_SHA256}" ]] \
        || cd_die "Keyring GPG SHA-256 mismatch: expected=${KEYRING_GPG_SHA256} actual=${ACTUAL_KR_SHA}"
else
    TEMP_KEYRING_DIR="$(mktemp -d "${WORKSPACE_BASE}/p14a-keyring.XXXXXX")"
    chmod 0755 "${TEMP_KEYRING_DIR}"
    kr_deb="${TEMP_KEYRING_DIR}/debian-archive-keyring.deb"
    cd_log "Fetching pinned Debian archive keyring: ${KEYRING_DEB_URL}"
    curl -fsSL "${KEYRING_DEB_URL}" -o "${kr_deb}"
    ACTUAL_DEB_SHA="$(sha256sum -- "${kr_deb}" | cut -d' ' -f1)"
    [[ "${ACTUAL_DEB_SHA}" == "${KEYRING_DEB_SHA256}" ]] \
        || cd_die "Keyring .deb SHA-256 mismatch: expected=${KEYRING_DEB_SHA256} actual=${ACTUAL_DEB_SHA}"
    mkdir -p -- "${TEMP_KEYRING_DIR}/extracted"
    dpkg-deb -x "${kr_deb}" "${TEMP_KEYRING_DIR}/extracted"
    KEYRING_GPG="${TEMP_KEYRING_DIR}/extracted/usr/share/keyrings/debian-archive-keyring.gpg"
    [[ -f "${KEYRING_GPG}" ]] || cd_die "Extracted keyring GPG missing at ${KEYRING_GPG}"
    ACTUAL_KR_SHA="$(sha256sum -- "${KEYRING_GPG}" | cut -d' ' -f1)"
    [[ "${ACTUAL_KR_SHA}" == "${KEYRING_GPG_SHA256}" ]] \
        || cd_die "Keyring GPG SHA-256 mismatch: expected=${KEYRING_GPG_SHA256} actual=${ACTUAL_KR_SHA}"
fi
cd_log "Verified debian-archive-keyring.gpg SHA-256: ${KEYRING_GPG_SHA256}"

# Pre-validate all three cross-compiled Rust ELF binaries before bootstrapping.
audit_arm64_elf() {
    local label="$1"
    local bin_path="$2"
    local file_desc hdr interp
    file_desc="$(file -b -- "${bin_path}")"
    printf '=== %s (%s) ===\n%s\n' "${label}" "${bin_path}" "${file_desc}" >> "${OUT_DIR}/reports/arm64-elf-audit.txt"
    "${READELF_TOOL}" -h -l -d "${bin_path}" >> "${OUT_DIR}/reports/arm64-elf-audit.txt"
    hdr="$("${READELF_TOOL}" -h "${bin_path}")"
    interp="$("${READELF_TOOL}" -l "${bin_path}")"
    [[ "${hdr}" == *"AArch64"* ]] || cd_die "${label} is not AArch64 ELF: ${file_desc}"
    [[ "${interp}" == *"ld-linux-aarch64.so.1"* ]] || cd_die "${label} missing ld-linux-aarch64.so.1 interpreter"
    cd_log "Verified host ELF AArch64 + ld-linux-aarch64.so.1: ${label}"
}

: > "${OUT_DIR}/reports/arm64-elf-audit.txt"
audit_arm64_elf "cyberdeckd" "${CYBERDECKD_BIN}"
audit_arm64_elf "cyberdeckctl" "${CYBERDECKCTL_BIN}"
audit_arm64_elf "cyberdeck-shell" "${SHELL_BIN}"

# Create isolated staging directory.
STAGING_ROOT="$(mktemp -d "${WORKSPACE_BASE}/cyberdeck-p14a.XXXXXX")"
ROOTFS_STAGE="${STAGING_ROOT}/rootfs"
mkdir -p -- "${ROOTFS_STAGE}"
chmod 0755 "${ROOTFS_STAGE}"

# Stage 1: minimal Debian 13 (trixie) arm64 bootstrap via mmdebstrap.
# Scoped Acquire::Check-Valid-Until=false applies ONLY to verified frozen snapshot.debian.org URLs;
# GPG signature verification stays fully enabled.
cd_log "Stage 1: Running mmdebstrap (--variant=minbase --architectures=arm64)..."
mmdebstrap \
    --variant=minbase \
    --architectures=arm64 \
    --components=main \
    --include=ca-certificates \
    --keyring="${KEYRING_GPG}" \
    --aptopt='Acquire::Check-Valid-Until "false"' \
    --setup-hook='mkdir -p "$1/usr/sbin" && printf "#!/bin/sh\nexit 101\n" > "$1/usr/sbin/policy-rc.d" && chmod 0755 "$1/usr/sbin/policy-rc.d"' \
    trixie \
    "${ROOTFS_STAGE}" \
    "${BASE_URL}" \
    2>&1 | tee -a "${LOG_FILE}" > "${OUT_DIR}/reports/mmdebstrap.log"

# Stage 2: install keyring, pinned signed APT sources, dereferenced resolv.conf, and packages.
mkdir -p -- "${ROOTFS_STAGE}/usr/sbin" "${ROOTFS_STAGE}/usr/share/keyrings" "${ROOTFS_STAGE}/etc/apt"
printf '#!/bin/sh\nexit 101\n' > "${ROOTFS_STAGE}/usr/sbin/policy-rc.d"
chmod 0755 "${ROOTFS_STAGE}/usr/sbin/policy-rc.d"
install -m 0644 "${KEYRING_GPG}" "${ROOTFS_STAGE}/usr/share/keyrings/debian-archive-keyring.gpg"

cat > "${ROOTFS_STAGE}/etc/apt/sources.list" <<APT
deb [signed-by=/usr/share/keyrings/debian-archive-keyring.gpg] ${BASE_URL} trixie main
deb [signed-by=/usr/share/keyrings/debian-archive-keyring.gpg] ${BASE_URL} trixie-updates main
deb [signed-by=/usr/share/keyrings/debian-archive-keyring.gpg] ${SECURITY_URL} trixie-security main
APT
chmod 0644 "${ROOTFS_STAGE}/etc/apt/sources.list"

install_temp_resolv_conf() {
    local guest_resolv="${ROOTFS_STAGE}/etc/resolv.conf"
    [[ -r /etc/resolv.conf ]] || cd_die "Host /etc/resolv.conf is unreadable."
    if [[ -L "${guest_resolv}" ]]; then
        RESOLV_CONF_WAS_SYMLINK=1
        RESOLV_CONF_LINK_TARGET="$(readlink -- "${guest_resolv}")"
    elif [[ -f "${guest_resolv}" ]]; then
        RESOLV_CONF_BACKUP="$(mktemp "${STAGING_ROOT}/resolv.conf.bak.XXXXXX")"
        cp -p -- "${guest_resolv}" "${RESOLV_CONF_BACKUP}"
    fi
    rm -f -- "${guest_resolv}"
    cp -L -- /etc/resolv.conf "${guest_resolv}"
    chmod 0644 "${guest_resolv}"
    RESOLV_CONF_MODIFIED=1
}

restore_guest_resolv_conf() {
    if [[ "${RESOLV_CONF_MODIFIED}" -ne 1 ]]; then
        return 0
    fi
    local guest_resolv="${ROOTFS_STAGE}/etc/resolv.conf"
    rm -f -- "${guest_resolv}"
    if [[ "${RESOLV_CONF_WAS_SYMLINK}" -eq 1 ]]; then
        ln -s -- "${RESOLV_CONF_LINK_TARGET}" "${guest_resolv}"
    elif [[ -n "${RESOLV_CONF_BACKUP}" && -f "${RESOLV_CONF_BACKUP}" ]]; then
        cp -p -- "${RESOLV_CONF_BACKUP}" "${guest_resolv}"
        rm -f -- "${RESOLV_CONF_BACKUP}"
        RESOLV_CONF_BACKUP=""
    fi
    RESOLV_CONF_MODIFIED=0
}

for vfs in proc sys dev dev/pts; do
    mkdir -p -- "${ROOTFS_STAGE}/${vfs}"
done
mount -t proc proc "${ROOTFS_STAGE}/proc"
TRACKED_MOUNTS+=("${ROOTFS_STAGE}/proc")
mount -t sysfs sysfs "${ROOTFS_STAGE}/sys"
TRACKED_MOUNTS+=("${ROOTFS_STAGE}/sys")
mount --bind /dev "${ROOTFS_STAGE}/dev"
TRACKED_MOUNTS+=("${ROOTFS_STAGE}/dev")
mount --bind /dev/pts "${ROOTFS_STAGE}/dev/pts"
TRACKED_MOUNTS+=("${ROOTFS_STAGE}/dev/pts")

install_temp_resolv_conf

cd_chroot() {
    chroot "${ROOTFS_STAGE}" env PATH=/usr/sbin:/usr/bin:/sbin:/bin "$@"
}

GUEST_UNAME="$(cd_chroot /usr/bin/uname -m)"
cd_log "In-chroot uname -m: ${GUEST_UNAME}"
[[ "${GUEST_UNAME}" == "aarch64" ]] || cd_die "Expected aarch64 in chroot, got '${GUEST_UNAME}'."

GUEST_ARCH="$(cd_chroot dpkg --print-architecture)"
[[ "${GUEST_ARCH}" == "arm64" ]] || cd_die "Expected dpkg architecture 'arm64', got '${GUEST_ARCH}'."

cd_log "Stage 2: Installing ${#TABLET_PACKAGES[@]} minimal Debian 13 trixie arm64 packages (--no-install-recommends)..."
DEBIAN_FRONTEND=noninteractive cd_chroot \
    apt-get -o Acquire::Check-Valid-Until=false update >> "${LOG_FILE}" 2>&1
DEBIAN_FRONTEND=noninteractive cd_chroot \
    apt-get -o Acquire::Check-Valid-Until=false install -y --no-install-recommends "${TABLET_PACKAGES[@]}" \
    >> "${LOG_FILE}" 2>&1

restore_guest_resolv_conf

# Verify Debian 13 identity and systemd PID 1.
grep -q '^ID=debian$' "${ROOTFS_STAGE}/etc/os-release" || cd_die "/etc/os-release missing ID=debian"
grep -qE '^VERSION_ID="?13"?$' "${ROOTFS_STAGE}/etc/os-release" || cd_die "/etc/os-release missing VERSION_ID=13"
grep -q '^VERSION_CODENAME=trixie$' "${ROOTFS_STAGE}/etc/os-release" || cd_die "/etc/os-release missing VERSION_CODENAME=trixie"

INIT_TARGET="$(readlink -- "${ROOTFS_STAGE}/sbin/init" || true)"
case "${INIT_TARGET}" in
    /lib/systemd/systemd|/usr/lib/systemd/systemd|../lib/systemd/systemd|../usr/lib/systemd/systemd)
        cd_log "Verified /sbin/init -> ${INIT_TARGET}"
        ;;
    *)
        cd_die "/sbin/init does not point to systemd (got: '${INIT_TARGET}')"
        ;;
esac

# Install CyberDeck binaries, systemd daemon unit, app descriptors, and overlay configs.
cd_log "Installing cyberdeckd, cyberdeckctl, cyberdeck-shell, unit, and app descriptors..."
install -m 0755 "${CYBERDECKD_BIN}" "${ROOTFS_STAGE}/usr/bin/cyberdeckd"
install -m 0755 "${CYBERDECKCTL_BIN}" "${ROOTFS_STAGE}/usr/bin/cyberdeckctl"
install -m 0755 "${SHELL_BIN}" "${ROOTFS_STAGE}/usr/bin/cyberdeck-shell"

mkdir -p -- "${ROOTFS_STAGE}/etc/systemd/system/multi-user.target.wants"
install -m 0644 "${REPO_ROOT}/distro/packages/cyberdeck-daemon.service" \
    "${ROOTFS_STAGE}/etc/systemd/system/cyberdeck-daemon.service"
ln -sfn /etc/systemd/system/cyberdeck-daemon.service \
    "${ROOTFS_STAGE}/etc/systemd/system/multi-user.target.wants/cyberdeck-daemon.service"
ln -sfn /lib/systemd/system/multi-user.target "${ROOTFS_STAGE}/etc/systemd/system/default.target"

mkdir -p -- "${ROOTFS_STAGE}/usr/local/bin"
install -m 0755 "${REPO_ROOT}/distro/overlay/usr/local/bin/cyberdeck-session" \
    "${ROOTFS_STAGE}/usr/local/bin/cyberdeck-session"

mkdir -p -- "${ROOTFS_STAGE}/etc/systemd/journald.conf.d" "${ROOTFS_STAGE}/etc/sysctl.d"
install -m 0644 "${REPO_ROOT}/distro/overlay/etc/systemd/journald.conf.d/10-cyberdeck-bounded.conf" \
    "${ROOTFS_STAGE}/etc/systemd/journald.conf.d/10-cyberdeck-bounded.conf"
install -m 0644 "${REPO_ROOT}/distro/overlay/etc/sysctl.d/10-cyberdeck-quiet-console.conf" \
    "${ROOTFS_STAGE}/etc/sysctl.d/10-cyberdeck-quiet-console.conf"

mkdir -p -- "${ROOTFS_STAGE}/usr/share/cyberdeck/apps"
chmod 0755 "${ROOTFS_STAGE}/usr/share/cyberdeck" "${ROOTFS_STAGE}/usr/share/cyberdeck/apps"
APP_COUNT=0
for app_toml in "${REPO_ROOT}"/config/apps/*.toml; do
    [[ -f "${app_toml}" ]] || continue
    install -m 0644 "${app_toml}" "${ROOTFS_STAGE}/usr/share/cyberdeck/apps/$(basename "${app_toml}")"
    APP_COUNT=$((APP_COUNT + 1))
done
[[ "${APP_COUNT}" -gt 0 ]] || cd_die "No app descriptors found under config/apps/*.toml"
cd_log "Installed ${APP_COUNT} app descriptor(s) into /usr/share/cyberdeck/apps/"

# Identity, empty machine-id, and build metadata.
printf 'cyberdeck-tablet-tbx304l\n' > "${ROOTFS_STAGE}/etc/hostname"
chmod 0644 "${ROOTFS_STAGE}/etc/hostname"
: > "${ROOTFS_STAGE}/etc/machine-id"
chmod 0444 "${ROOTFS_STAGE}/etc/machine-id"
rm -f -- "${ROOTFS_STAGE}/var/lib/dbus/machine-id"

python3 - \
    "${REPO_ROOT}/distro/overlay/etc/cyberdeck/build-metadata.template" \
    "${ROOTFS_STAGE}/etc/cyberdeck-build" \
    "${BUILD_ID}" "${SOURCE_COMMIT}" "${LOCK_SHA256}" "${BUILT_AT_UTC}" <<'PY'
import re
import sys
from pathlib import Path

tpl_path, out_path, build_id, commit, lock_sha, built_at = sys.argv[1:7]
text = Path(tpl_path).read_text(encoding="utf-8")
replacements = {
    "<BUILD_ID>": build_id,
    "<TARGET>": "tablet-tbx304l",
    "<ARCHITECTURE>": "aarch64",
    "<DEBIAN_ARCH>": "arm64",
    "<PROFILE>": "tablet-minimal",
    "<BOOT_METHOD>": "unverified-msm8917-pending",
    "<KERNEL_VERSION>": "external-msm8917-pending",
    "<SOURCE_COMMIT>": commit,
    "<SOURCE_LOCK_SHA256>": lock_sha,
    "<BUILT_AT_UTC>": built_at,
}
for k, v in replacements.items():
    text = text.replace(k, v)
if re.search(r"<[A-Z0-9_]+>", text):
    raise SystemExit("Unresolved placeholder left in /etc/cyberdeck-build")
Path(out_path).write_text(text.replace("\r\n", "\n"), encoding="utf-8")
PY
chmod 0644 "${ROOTFS_STAGE}/etc/cyberdeck-build"

# Create unprivileged accounts with locked passwords (zero default shared passwords!).
cd_log "Configuring unprivileged accounts 'cyberdeck' and 'cyber' (passwords locked)..."
if ! cd_chroot getent group cyberdeck >/dev/null 2>&1; then
    cd_chroot groupadd --system cyberdeck
fi
if ! cd_chroot id cyberdeck >/dev/null 2>&1; then
    cd_chroot useradd --system --gid cyberdeck --home-dir /nonexistent --shell /usr/sbin/nologin --no-create-home cyberdeck
fi
for grp in video render input; do
    cd_chroot getent group "${grp}" >/dev/null 2>&1 \
        || cd_die "Expected device-access group missing in rootfs: ${grp}"
done
if ! cd_chroot id cyber >/dev/null 2>&1; then
    cd_chroot useradd -m -s /bin/bash -G cyberdeck,video,render,input cyber
else
    cd_chroot usermod -aG cyberdeck,video,render,input cyber
fi
cd_chroot passwd -l root >> "${LOG_FILE}" 2>&1
cd_chroot passwd -l cyber >> "${LOG_FILE}" 2>&1

# Verify neither root nor cyber has an unlocked or empty password hash.
python3 - "${ROOTFS_STAGE}/etc/shadow" <<'PY'
import sys
from pathlib import Path

shadow = {}
for line in Path(sys.argv[1]).read_text(encoding="utf-8").splitlines():
    parts = line.split(":")
    if len(parts) >= 2:
        shadow[parts[0]] = parts[1]
for acct in ("root", "cyber"):
    pw = shadow.get(acct)
    if pw is None:
        raise SystemExit(f"Account {acct!r} missing from /etc/shadow")
    if pw == "" or not (pw.startswith("!") or pw.startswith("*")):
        raise SystemExit(f"Account {acct!r} is NOT locked in /etc/shadow (prefix={pw[:2]!r})")
PY
cd_log "Verified root and cyber accounts are locked in /etc/shadow."

# Verify in-chroot shared library resolution (ldd) for all 3 Rust binaries (zero 'not found').
: > "${OUT_DIR}/reports/ldd-audit.txt"
for guest_bin in /usr/bin/cyberdeckd /usr/bin/cyberdeckctl /usr/bin/cyberdeck-shell; do
    ldd_out="$(cd_chroot ldd "${guest_bin}" 2>&1)" || cd_die "ldd failed for ${guest_bin}: ${ldd_out}"
    printf '=== %s ===\n%s\n' "${guest_bin}" "${ldd_out}" >> "${OUT_DIR}/reports/ldd-audit.txt"
    if [[ "${ldd_out}" == *"not found"* ]]; then
        cd_die "Missing shared library inside ARM64 rootfs for ${guest_bin}: ${ldd_out}"
    fi
    cd_log "Verified in-chroot ldd: ${guest_bin}"
done

# Capture package manifest and fail closed on any forbidden package or VM smoke service.
cd_chroot dpkg-query -W \
    -f='${Package}\t${Version}\t${Architecture}\t${Installed-Size}\t${db:Status-Abbrev}\n' \
    | sort > "${OUT_DIR}/package-manifest.txt"
chmod 0644 "${OUT_DIR}/package-manifest.txt"

PACKAGE_COUNT="$(wc -l < "${OUT_DIR}/package-manifest.txt" | awk '{print $1}')"
cd_log "Installed package count: ${PACKAGE_COUNT}"

: > "${OUT_DIR}/reports/forbidden-audit.txt"
FORBIDDEN_HITS="$(awk -F'\t' '{print $1}' "${OUT_DIR}/package-manifest.txt" | grep -E "${FORBIDDEN_PKG_REGEX}" || true)"
if [[ -n "${FORBIDDEN_HITS}" ]]; then
    printf 'FORBIDDEN_PACKAGES_FOUND:\n%s\n' "${FORBIDDEN_HITS}" >> "${OUT_DIR}/reports/forbidden-audit.txt"
    cd_die "Forbidden package(s) installed in tablet rootfs: ${FORBIDDEN_HITS}"
fi
for unit in "${FORBIDDEN_SYSTEMD_UNITS[@]}"; do
    if [[ -e "${ROOTFS_STAGE}/etc/systemd/system/${unit}" || -L "${ROOTFS_STAGE}/etc/systemd/system/multi-user.target.wants/${unit}" ]]; then
        printf 'FORBIDDEN_UNIT_FOUND:%s\n' "${unit}" >> "${OUT_DIR}/reports/forbidden-audit.txt"
        cd_die "Forbidden VM smoke systemd unit present in tablet rootfs: ${unit}"
    fi
done
if [[ -d "${ROOTFS_STAGE}/boot" ]]; then
    BOOT_KERNELS="$(find "${ROOTFS_STAGE}/boot" -maxdepth 1 -name 'vmlinuz-*' -o -name 'initrd.img-*' || true)"
    if [[ -n "${BOOT_KERNELS}" ]]; then
        printf 'FORBIDDEN_BOOT_PAYLOAD:%s\n' "${BOOT_KERNELS}" >> "${OUT_DIR}/reports/forbidden-audit.txt"
        cd_die "Forbidden VM kernel/initrd found in /boot: ${BOOT_KERNELS}"
    fi
fi
printf 'FORBIDDEN_AUDIT_OK: 0 forbidden packages, 0 VM smoke units, 0 /boot VM kernels\n' > "${OUT_DIR}/reports/forbidden-audit.txt"
cd_log "Forbidden-package and VM-service audit PASSED."

# Unmount virtual filesystems BEFORE packaging.
for (( idx=${#TRACKED_MOUNTS[@]}-1; idx>=0; idx-- )); do
    mp="${TRACKED_MOUNTS[${idx}]}"
    if mountpoint -q "${mp}"; then
        umount -- "${mp}"
        if mountpoint -q "${mp}"; then
            cd_die "Mount remains active after umount: ${mp}"
        fi
    fi
done
TRACKED_MOUNTS=()

# Clean build-only files, APT caches, and temporary artifacts before archiving.
restore_guest_resolv_conf
rm -f -- "${ROOTFS_STAGE}/usr/sbin/policy-rc.d" "${ROOTFS_STAGE}/etc/resolv.conf"
shopt -s nullglob
for _deb in "${ROOTFS_STAGE}"/var/cache/apt/archives/*.deb; do
    rm -f -- "${_deb}"
done
for _part in "${ROOTFS_STAGE}"/var/cache/apt/archives/partial/* "${ROOTFS_STAGE}"/var/lib/apt/lists/partial/*; do
    rm -rf -- "${_part}"
done
for _tmp_entry in "${ROOTFS_STAGE}"/tmp/* "${ROOTFS_STAGE}"/tmp/.[!.]* "${ROOTFS_STAGE}"/tmp/..?*; do
    rm -rf -- "${_tmp_entry}"
done
shopt -u nullglob
[[ ! -e "${ROOTFS_STAGE}/usr/sbin/policy-rc.d" ]] || cd_die "Build-only policy-rc.d still present."

# Measure uncompressed staging rootfs size.
UNCOMPRESSED_BYTES="$(du -sb -- "${ROOTFS_STAGE}" | awk '{print $1}')"

# Package deterministic tar.xz archive (preserving numeric ownership, permissions, ACLs, xattrs).
cd_log "Creating rootfs-tablet-arm64.tar.xz..."
TAR_OUT="${OUT_DIR}/rootfs-tablet-arm64.tar.xz"
LC_ALL=C tar --numeric-owner --sort=name --acls --xattrs --xattrs-include='*' \
    -C "${ROOTFS_STAGE}" -cf - . | xz -6 -T0 > "${TAR_OUT}"
chmod 0644 "${TAR_OUT}"

# Package deterministic squashfs archive.
cd_log "Creating rootfs-tablet-arm64.squashfs (compression=${SQUASHFS_COMP})..."
SQUASHFS_OUT="${OUT_DIR}/rootfs-tablet-arm64.squashfs"
if [[ "${SQUASHFS_COMP}" == "zstd" ]]; then
    mksquashfs "${ROOTFS_STAGE}" "${SQUASHFS_OUT}" -comp zstd -Xcompression-level 15 -noappend -quiet
else
    mksquashfs "${ROOTFS_STAGE}" "${SQUASHFS_OUT}" -comp xz -noappend -quiet
fi
chmod 0644 "${SQUASHFS_OUT}"

TAR_BYTES="$(stat -c %s "${TAR_OUT}")"
SQUASHFS_BYTES="$(stat -c %s "${SQUASHFS_OUT}")"

# Write size comparison report, manifest.json, and SHA256SUMS.
python3 - \
    "${OUT_DIR}" "${BUILD_ID}" "${SOURCE_COMMIT}" "${LOCK_SHA256}" \
    "${BASE_TIMESTAMP}" "${SECURITY_TIMESTAMP}" "${BUILT_AT_UTC}" \
    "${PACKAGE_COUNT}" "${UNCOMPRESSED_BYTES}" "${TAR_BYTES}" "${SQUASHFS_BYTES}" \
    "${SQUASHFS_COMP}" "${APP_COUNT}" <<'PY'
import hashlib
import json
import sys
from pathlib import Path

(
    out_dir_s, build_id, commit, lock_sha,
    base_ts, sec_ts, built_at,
    pkg_count_s, uncomp_s, tar_s, sqfs_s,
    sqfs_comp, app_count_s,
) = sys.argv[1:14]

out_dir = Path(out_dir_s)
pkg_count = int(pkg_count_s)
uncomp_b = int(uncomp_s)
tar_b = int(tar_s)
sqfs_b = int(sqfs_s)
app_count = int(app_count_s)

def mib(n):
    return round(n / (1024 * 1024), 2)

def ratio(n):
    return round(n / uncomp_b, 4) if uncomp_b > 0 else 0.0

def sha256_file(p: Path) -> str:
    h = hashlib.sha256()
    with p.open("rb") as f:
        for chunk in iter(lambda: f.read(1024 * 1024), b""):
            h.update(chunk)
    return h.hexdigest()

size_report = (
    f"CyberDeck OS Phase 14A Tablet ARM64 Rootfs Size Report\n"
    f"build_id: {build_id}\n"
    f"packages_installed: {pkg_count}\n"
    f"app_descriptors: {app_count}\n"
    f"uncompressed_bytes: {uncomp_b} ({mib(uncomp_b):.2f} MiB)\n"
    f"tar_xz_bytes: {tar_b} ({mib(tar_b):.2f} MiB, ratio={ratio(tar_b):.4f})\n"
    f"squashfs_codec: {sqfs_comp}\n"
    f"squashfs_bytes: {sqfs_b} ({mib(sqfs_b):.2f} MiB, ratio={ratio(sqfs_b):.4f})\n"
    f"delta_squashfs_minus_tar_xz_bytes: {sqfs_b - tar_b} ({mib(sqfs_b - tar_b):.2f} MiB)\n"
)
(out_dir / "reports" / "size-report.txt").write_text(size_report, encoding="utf-8")

payload_names = [
    "rootfs-tablet-arm64.tar.xz",
    "rootfs-tablet-arm64.squashfs",
    "package-manifest.txt",
]
files_meta = []
sums_lines = []
for name in payload_names:
    p = out_dir / name
    size = p.stat().st_size
    digest = sha256_file(p)
    files_meta.append({"name": name, "size_bytes": size, "sha256": digest})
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
    "build_id": build_id,
    "source_commit": commit,
    "built_at_utc": built_at,
    "source_lock_sha256": lock_sha,
    "debian_snapshots": {
        "base": base_ts,
        "security": sec_ts,
    },
    "package_count": pkg_count,
    "app_descriptors_installed": app_count,
    "cyberdeck_binaries": [
        "/usr/bin/cyberdeckd",
        "/usr/bin/cyberdeckctl",
        "/usr/bin/cyberdeck-shell",
    ],
    "excluded_categories": [
        "linux-image-*",
        "grub-*",
        "initramfs-tools",
        "gnome-*",
        "kde-*",
        "plasma-*",
        "electron-*",
        "xserver-xorg-*",
        "cyberdeck-arm64-smoke.service",
    ],
    "accounts": {
        "system_daemon": "cyberdeck",
        "user": "cyber",
        "user_groups": ["cyberdeck", "video", "render", "input"],
        "passwords_locked": True,
        "default_shared_password": False,
    },
    "sizes": {
        "uncompressed_bytes": uncomp_b,
        "tar_xz_bytes": tar_b,
        "squashfs_bytes": sqfs_b,
        "squashfs_compression": sqfs_comp,
    },
    "allow_flash": False,
    "hardware_boot": "NOT_STARTED",
    "ci_only": True,
    "files": files_meta,
}

manifest_path = out_dir / "manifest.json"
manifest_path.write_text(json.dumps(manifest, indent=2) + "\n", encoding="utf-8")
sums_lines.append(f"{sha256_file(manifest_path)}  manifest.json")
(out_dir / "SHA256SUMS").write_text(
    "\n".join(sorted(sums_lines, key=lambda s: s.split("  ", 1)[1])) + "\n",
    encoding="utf-8",
)
PY

chmod 0755 "${OUT_DIR}" "${OUT_DIR}/reports"
chmod 0644 "${OUT_DIR}/manifest.json" "${OUT_DIR}/SHA256SUMS" "${OUT_DIR}/build.log" "${OUT_DIR}/package-manifest.txt"
cat "${OUT_DIR}/reports/size-report.txt"
cd_log "Phase 14A tablet ARM64 rootfs build COMPLETE: ${BUILD_ID}"
printf 'CYBERDECK_PHASE14A_BUILD_OK:%s\n' "${BUILD_ID}"
