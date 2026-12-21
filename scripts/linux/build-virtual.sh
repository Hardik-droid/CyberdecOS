#!/usr/bin/env bash
# CyberDeck OS virtual-x86_64 minimal Debian 13 (trixie) amd64 rootfs builder (Phase 02).
# Usage: bash scripts/linux/build-virtual.sh --profile console --out <explicit-output-directory>
#
# Safety invariants:
# - Never targets host / or system directories.
# - Fails closed if config/sources.lock.json is missing, malformed, or UNVERIFIED.
# - Prevents guest service starts during staging via policy-rc.d and removes it before packaging.
# - Creates rootfs.ext4 as a regular file via mke2fs -t ext4 -d (never touches block devices).
# - Sets verification.vm_boot = "NOT_STARTED" (boot testing belongs to Phase 03).
set -euo pipefail
IFS=$'\n\t'

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"

if [[ -f "${SCRIPT_DIR}/common.sh" ]]; then
    # shellcheck source=scripts/linux/common.sh
    source "${SCRIPT_DIR}/common.sh"
fi

PROFILE=""
OUT_DIR=""
LOCK_FILE="${REPO_ROOT}/config/sources.lock.json"
KEYRING_OVERRIDE=""
TELEMETRY_DEB=""
SHELL_BIN=""
WORKSPACE_BASE="${CYBERDECK_WORK_DIR:-${REPO_ROOT}/work}"
BUILD_ID=""
IMAGE_SIZE_MB=""
DRY_RUN=0

STAGING_ROOT=""
LOG_FILE=""
TRACKED_MOUNTS=()
RESOLV_CONF_BACKUP=""
RESOLV_CONF_WAS_SYMLINK=0
RESOLV_CONF_LINK_TARGET=""
RESOLV_CONF_MODIFIED=0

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
    if [[ -n "${RESOLV_CONF_BACKUP}" && -f "${RESOLV_CONF_BACKUP}" ]]; then
        rm -f -- "${RESOLV_CONF_BACKUP}" || true
    fi
    return "${rc}"
}
trap cd_cleanup EXIT

usage() {
    cat >&2 <<'EOF'
Usage: bash scripts/linux/build-virtual.sh --profile console|desktop --out <explicit-output-directory> [options]

Options:
  --profile console|desktop  Build profile ('console' minimal recovery, 'desktop' Cage+Slint+PipeWire)
  --out <dir>                Explicit empty/new output directory for artifact bundle
  --lock <file>              Path to sources.lock.json (default: config/sources.lock.json)
  --keyring <file>           Optional Debian archive keyring path (must match lock keyring_sha256)
  --telemetry-deb <file>     Optional on console; required on desktop (.deb for cyberdeckd/cyberdeckctl)
  --shell-bin <file>         Path to built x86_64 cyberdeck-shell binary (required for desktop)
  --workspace <dir>          Native Linux workspace dir for staging (default: work/)
  --build-id <id>            Explicit build ID ([A-Za-z0-9][A-Za-z0-9._-]{0,127}); otherwise computed
  --image-size-mb <MB>       Optional ext4 image size override (must fit measured rootfs + headroom)
  --dry-run                  Validate arguments, environment, and lock file without building
  -h, --help                 Show this help
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --profile)
            [[ $# -ge 2 ]] || cd_die "Missing value for --profile"
            PROFILE="$2"
            shift 2
            ;;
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
        --telemetry-deb)
            [[ $# -ge 2 ]] || cd_die "Missing value for --telemetry-deb"
            TELEMETRY_DEB="$2"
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
        --image-size-mb)
            [[ $# -ge 2 ]] || cd_die "Missing value for --image-size-mb"
            IMAGE_SIZE_MB="$2"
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

[[ "${PROFILE}" == "console" || "${PROFILE}" == "desktop" ]] || cd_die "Supported profiles are 'console' and 'desktop' (got: '${PROFILE}')."
[[ -n "${OUT_DIR}" ]] || cd_die "Missing required --out <explicit-output-directory>."

if [[ -n "${TELEMETRY_DEB}" ]]; then
    [[ -f "${TELEMETRY_DEB}" ]] || cd_die "--telemetry-deb file not found: ${TELEMETRY_DEB}"
fi

if [[ "${PROFILE}" == "desktop" ]]; then
    [[ -n "${TELEMETRY_DEB}" ]] || cd_die "Desktop profile requires --telemetry-deb <existing .deb file>."
    [[ -n "${SHELL_BIN}" && -f "${SHELL_BIN}" ]] || cd_die "Desktop profile requires --shell-bin <existing cyberdeck-shell binary>."
fi

if [[ -n "${BUILD_ID}" && ! "${BUILD_ID}" =~ ^[A-Za-z0-9._-]+$ ]]; then
    cd_die "Invalid --build-id format: '${BUILD_ID}'"
fi

if [[ -n "${IMAGE_SIZE_MB}" && ! "${IMAGE_SIZE_MB}" =~ ^[0-9]+$ ]]; then
    cd_die "Invalid --image-size-mb (must be positive integer): '${IMAGE_SIZE_MB}'"
fi

# Step 0: Continue to strict Linux host, lock, and tool checks.

# Require Linux builder environment.
OS_NAME="$(uname -s 2>/dev/null || printf 'unknown')"
[[ "${OS_NAME}" == "Linux" ]] || cd_die "build-virtual.sh must run on Linux (detected: ${OS_NAME}). Never run rootfs builds on Windows/WSL."

# Require Python 3.10+ for strict JSON lock validation and manifest generation.
command -v python3 >/dev/null 2>&1 || cd_die "python3 is required."
python3 -c 'import sys; raise SystemExit(0 if sys.version_info >= (3, 10) else 1)' \
    || cd_die "python3 >= 3.10 is required."

# Canonicalize and validate explicit output and workspace paths (never host / or system dirs).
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

# Validate sources.lock.json strictly (fail closed if missing/unverified/placeholder).
[[ -f "${LOCK_FILE}" ]] || cd_die "Source lock file not found: ${LOCK_FILE}"

LOCK_INFO_JSON="$(python3 - "${LOCK_FILE}" <<'PY'
import hashlib
import json
import re
import sys
from pathlib import Path

lock_path = Path(sys.argv[1])
raw = lock_path.read_bytes()
lock_sha256 = hashlib.sha256(raw).hexdigest()

def reject_dups(pairs):
    out = {}
    for k, v in pairs:
        if k in out:
            raise SystemExit(f"Duplicate JSON key in lock file: {k!r}")
        out[k] = v
    return out

try:
    data = json.loads(raw.decode("utf-8"), object_pairs_hook=reject_dups)
except Exception as exc:
    raise SystemExit(f"Malformed sources.lock.json: {exc}")

if not isinstance(data, dict):
    raise SystemExit("sources.lock.json root must be an object")

def fail(msg):
    raise SystemExit(f"LOCK_NOT_VERIFIED: {msg}")

def check_no_placeholder(val, label):
    if not isinstance(val, str) or not val.strip():
        fail(f"{label} is empty or null")
    low = val.lower()
    for tok in ("<", ">", "unverified", "pending", "todo", "changeme", "placeholder", "latest"):
        if tok in low:
            fail(f"{label} contains placeholder token ({tok!r}): {val!r}")

def find_verified_status(obj):
    if isinstance(obj, dict):
        if "verification_status" in obj and obj["verification_status"] != "VERIFIED":
            fail(f"verification_status is {obj['verification_status']!r}, expected 'VERIFIED'")
    return obj.get("verification_status")

if data.get("lock_ready_for_build") is not True:
    fail("lock_ready_for_build is not true")

top_status = find_verified_status(data)
debian = data.get("debian") or data.get("debian_trixie") or data.get("debian_13")
if not isinstance(debian, dict):
    fail("missing debian repository section in sources.lock.json")

deb_status = find_verified_status(debian)
if top_status != "VERIFIED" or deb_status != "VERIFIED":
    fail("top-level and debian verification_status must both be 'VERIFIED'")

arch_block = None
if isinstance(debian.get("architectures"), dict):
    arch_block = debian["architectures"].get("amd64")
elif isinstance(debian.get("amd64"), dict):
    arch_block = debian["amd64"]

if not isinstance(arch_block, dict):
    fail("missing debian.architectures.amd64 block")
find_verified_status(arch_block)

suite = debian.get("suite") or debian.get("codename")
if suite != "trixie":
    fail(f"expected Debian suite 'trixie', got {suite!r}")

repos = arch_block.get("repositories")
if not isinstance(repos, list) or not repos:
    fail("no pinned Debian repository entries found under amd64.repositories")

mirror_url = None
base_components = []
all_snapshot_urls = True
for idx, repo in enumerate(repos):
    if not isinstance(repo, dict):
        fail(f"repository[{idx}] must be an object")
    find_verified_status(repo)
    if repo.get("signature_verified") is not True:
        fail(f"repository[{idx}].signature_verified is not true")
    url = repo.get("url")
    check_no_placeholder(url, f"repository[{idx}].url")
    if not str(url).startswith("https://"):
        fail(f"repository[{idx}].url must use https://")
    inrel_sha = repo.get("inrelease_sha256")
    if not isinstance(inrel_sha, str) or not re.fullmatch(r"[0-9a-f]{64}", inrel_sha) or len(set(inrel_sha)) == 1:
        fail(f"repository[{idx}].inrelease_sha256 missing/invalid")
    if "{" in str(url) or "}" in str(url):
        fail(f"repository[{idx}].url contains unexpanded template braces: {url!r}")
    if not str(url).startswith("https://snapshot.debian.org/"):
        all_snapshot_urls = False
    comps = repo.get("components")
    if not isinstance(comps, list) or not comps:
        fail(f"repository[{idx}].components must be a non-empty list")
    for comp in comps:
        if not isinstance(comp, str) or not re.fullmatch(r"[a-z0-9-]+", comp):
            fail(f"repository[{idx}].components contains invalid entry: {comp!r}")
    if repo.get("suite") == "trixie":
        if mirror_url is not None:
            fail("multiple repository entries declare suite='trixie'")
        mirror_url = url
        base_components = list(comps)
    if "snapshot_timestamp" in repo and repo["snapshot_timestamp"] is not None:
        check_no_placeholder(repo["snapshot_timestamp"], f"repository[{idx}].snapshot_timestamp")

if mirror_url is None:
    fail("no base repository entry with suite='trixie' found under amd64.repositories")

keyring_path = (
    debian.get("keyring_path")
    or (debian.get("keyring", {}) if isinstance(debian.get("keyring"), dict) else {}).get("path")
)
check_no_placeholder(keyring_path, "debian.keyring_path")
keyring_sha = (
    debian.get("keyring_sha256")
    or (debian.get("keyring", {}) if isinstance(debian.get("keyring"), dict) else {}).get("sha256")
)
if not isinstance(keyring_sha, str) or not re.fullmatch(r"[0-9a-f]{64}", keyring_sha) or len(set(keyring_sha)) == 1:
    fail(f"invalid debian.keyring_sha256: {keyring_sha!r}")

# Required packages must be pinned in the lock for amd64 (fail closed if missing/unverified).
required_pkgs = ["systemd-sysv", "udev", "dbus", "linux-image-amd64", "initramfs-tools", "ca-certificates"]
pkg_map = {}
raw_pkgs = arch_block.get("packages")
if not isinstance(raw_pkgs, dict):
    fail("missing pinned packages map for Debian 13 trixie amd64")

for pkg in required_pkgs:
    entry = raw_pkgs.get(pkg)
    if not isinstance(entry, dict):
        fail(f"required package {pkg!r} is missing or not an object in verified lock")
    find_verified_status(entry)
    ver = entry.get("version")
    check_no_placeholder(ver, f"packages.{pkg}.version")
    pkg_sha = entry.get("sha256")
    if not isinstance(pkg_sha, str) or not re.fullmatch(r"[0-9a-f]{64}", pkg_sha) or len(set(pkg_sha)) == 1:
        fail(f"invalid packages.{pkg}.sha256")
    pkg_map[pkg] = ver

# Required desktop packages (only validated/installed when --profile desktop).
desktop_pkg_map = {}
raw_desktop_pkgs = arch_block.get("desktop_packages")
if isinstance(raw_desktop_pkgs, dict):
    for dname, dentry in raw_desktop_pkgs.items():
        if not isinstance(dentry, dict):
            fail(f"desktop_packages.{dname} must be an object")
        find_verified_status(dentry)
        dver = dentry.get("version")
        check_no_placeholder(dver, f"desktop_packages.{dname}.version")
        dsha = dentry.get("sha256")
        if not isinstance(dsha, str) or not re.fullmatch(r"[0-9a-f]{64}", dsha) or len(set(dsha)) == 1:
            fail(f"invalid desktop_packages.{dname}.sha256")
        desktop_pkg_map[dname] = dver

print(json.dumps({
    "lock_sha256": lock_sha256,
    "mirror_url": mirror_url,
    "base_components": base_components,
    "all_snapshot_urls": all_snapshot_urls,
    "keyring_path": keyring_path,
    "keyring_sha256": keyring_sha,
    "repositories": repos,
    "packages": pkg_map,
    "desktop_packages": desktop_pkg_map,
}))
PY
)" || cd_die "Source lock verification failed (refusing to build from unverified sources)."

# Extract verified lock values cleanly via Python.
LOCK_SHA256="$(python3 -c 'import json,sys; print(json.loads(sys.argv[1])["lock_sha256"])' "${LOCK_INFO_JSON}")"
MIRROR_URL="$(python3 -c 'import json,sys; print(json.loads(sys.argv[1])["mirror_url"])' "${LOCK_INFO_JSON}")"
BASE_COMPONENTS_CSV="$(python3 -c 'import json,sys; print(",".join(json.loads(sys.argv[1])["base_components"]))' "${LOCK_INFO_JSON}")"
ALL_SNAPSHOT_URLS="$(python3 -c 'import json,sys; print("1" if json.loads(sys.argv[1])["all_snapshot_urls"] else "0")' "${LOCK_INFO_JSON}")"
LOCK_KEYRING_PATH="$(python3 -c 'import json,sys; print(json.loads(sys.argv[1])["keyring_path"])' "${LOCK_INFO_JSON}")"
KEYRING_SHA256="$(python3 -c 'import json,sys; print(json.loads(sys.argv[1])["keyring_sha256"])' "${LOCK_INFO_JSON}")"

if [[ -n "${KEYRING_OVERRIDE}" ]]; then
    KEYRING_PATH="$(realpath -m -- "${KEYRING_OVERRIDE}")" || cd_die "Failed to resolve --keyring path: ${KEYRING_OVERRIDE}"
else
    KEYRING_PATH="${LOCK_KEYRING_PATH}"
fi

[[ -f "${KEYRING_PATH}" ]] || cd_die "Verified Debian keyring file not found: ${KEYRING_PATH}"
ACTUAL_KEYRING_SHA256="$(sha256sum -- "${KEYRING_PATH}" | cut -d' ' -f1)"
[[ "${ACTUAL_KEYRING_SHA256}" == "${KEYRING_SHA256}" ]] \
    || cd_die "Debian keyring SHA-256 mismatch: expected=${KEYRING_SHA256}, actual=${ACTUAL_KEYRING_SHA256}"

# Determine available bootstrap tool.
BOOTSTRAP_TOOL=""
if command -v mmdebstrap >/dev/null 2>&1; then
    BOOTSTRAP_TOOL="mmdebstrap"
elif command -v debootstrap >/dev/null 2>&1; then
    BOOTSTRAP_TOOL="debootstrap"
else
    cd_die "Neither mmdebstrap nor debootstrap is installed."
fi

# Verify required host Linux build tools.
for tool in git sha256sum mke2fs e2fsck file tar find du cp ln chmod chown chroot truncate awk cut mktemp realpath dpkg-query dpkg-deb mount umount mountpoint; do
    command -v "${tool}" >/dev/null 2>&1 || cd_die "Required build tool missing: ${tool}"
done

# Compute source commit and build ID (safe.directory handles sudo on CI runners).
if git -c "safe.directory=${REPO_ROOT}" -C "${REPO_ROOT}" rev-parse --verify HEAD >/dev/null 2>&1; then
    SOURCE_COMMIT="$(git -c "safe.directory=${REPO_ROOT}" -C "${REPO_ROOT}" rev-parse --short=12 HEAD)"
    if [[ -n "$(git -c "safe.directory=${REPO_ROOT}" -C "${REPO_ROOT}" status --porcelain)" ]]; then
        SOURCE_COMMIT="${SOURCE_COMMIT}-dirty"
    fi
else
    cd_die "Git HEAD commit could not be resolved; commit repo state before producing traceable release artifacts."
fi

BUILT_AT_UTC="$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
if [[ -z "${BUILD_ID}" ]]; then
    BUILD_ID="virtual-x86_64-$(date -u '+%Y%m%dT%H%M%SZ')-${SOURCE_COMMIT%%-*}"
fi

if [[ ! "${BUILD_ID}" =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$ ]]; then
    cd_die "Invalid BUILD_ID format (must match ^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$): '${BUILD_ID}'"
fi

if [[ "${DRY_RUN}" -eq 1 ]]; then
    cd_log "DRY_RUN: profile=${PROFILE} target=virtual-x86_64 build_id=${BUILD_ID} bootstrap=${BOOTSTRAP_TOOL} lock_sha256=${LOCK_SHA256} keyring=${KEYRING_PATH} components=${BASE_COMPONENTS_CSV} snapshot_mode=${ALL_SNAPSHOT_URLS} out=${OUT_DIR}"
    exit 0
fi

# Refuse staging on non-native Linux mounts (NTFS/FUSE/vfat/CIFS).
mkdir -p -- "${WORKSPACE_BASE}"
FS_TYPE="$(stat -f -c %T -- "${WORKSPACE_BASE}" 2>/dev/null || printf 'unknown')"
case "${FS_TYPE}" in
    ntfs|fuseblk|vfat|msdos|cifs|smb2|9p)
        cd_die "Workspace '${WORKSPACE_BASE}' is on '${FS_TYPE}'. Use a native Linux filesystem (e.g. ext4/tmpfs) for rootfs staging."
        ;;
esac

# Create isolated staging directory and output directory.
mkdir -p -- "${OUT_DIR}"
LOG_FILE="${OUT_DIR}/build.log"
: > "${LOG_FILE}"

STAGING_ROOT="$(mktemp -d "${WORKSPACE_BASE}/cyberdeck-staging.XXXXXX")"
ROOTFS_STAGE="${STAGING_ROOT}/rootfs"
mkdir -p -- "${ROOTFS_STAGE}"
chmod 0755 "${ROOTFS_STAGE}"

cd_log "Starting CyberDeck OS Phase 02 build: build_id=${BUILD_ID} target=virtual-x86_64 arch=amd64 profile=${PROFILE}"
cd_log "Source commit: ${SOURCE_COMMIT} | Lock SHA-256: ${LOCK_SHA256} | Bootstrap: ${BOOTSTRAP_TOOL} | Workspace FS: ${FS_TYPE}"

# Scoped Valid-Until relaxation ONLY when all pinned repository URLs are frozen
# https://snapshot.debian.org/ archive URLs. GPG signature verification stays enabled.
APT_VALID_UNTIL_OPTS=()
if [[ "${ALL_SNAPSHOT_URLS}" == "1" ]]; then
    APT_VALID_UNTIL_OPTS=(-o "Acquire::Check-Valid-Until=false")
    cd_log "Using frozen snapshot.debian.org URLs; enabling scoped Acquire::Check-Valid-Until=false (GPG verification remains enforced)."
fi

# Step 1: Bootstrap minimal Debian 13 (trixie) amd64 into isolated staging directory.
if [[ "${BOOTSTRAP_TOOL}" == "mmdebstrap" ]]; then
    cd_log "Bootstrapping trixie amd64 minbase via mmdebstrap (components=${BASE_COMPONENTS_CSV})..."
    MMDEBSTRAP_OPTS=(
        --variant=minbase
        --architectures=amd64
        "--components=${BASE_COMPONENTS_CSV}"
        --include=ca-certificates
        "--keyring=${KEYRING_PATH}"
        '--setup-hook=mkdir -p "$1/usr/sbin" && printf "#!/bin/sh\nexit 101\n" > "$1/usr/sbin/policy-rc.d" && chmod 0755 "$1/usr/sbin/policy-rc.d"'
    )
    if [[ "${ALL_SNAPSHOT_URLS}" == "1" ]]; then
        MMDEBSTRAP_OPTS+=(--aptopt='Acquire::Check-Valid-Until "false"')
    fi
    mmdebstrap \
        "${MMDEBSTRAP_OPTS[@]}" \
        trixie \
        "${ROOTFS_STAGE}" \
        "${MIRROR_URL}" >> "${LOG_FILE}" 2>&1
else
    cd_log "Bootstrapping trixie amd64 minbase via debootstrap (components=${BASE_COMPONENTS_CSV})..."
    debootstrap \
        --variant=minbase \
        --arch=amd64 \
        "--components=${BASE_COMPONENTS_CSV}" \
        --include=ca-certificates \
        "--keyring=${KEYRING_PATH}" \
        trixie \
        "${ROOTFS_STAGE}" \
        "${MIRROR_URL}" >> "${LOG_FILE}" 2>&1
fi

# mmdebstrap cleans up /usr/sbin/policy-rc.d at the end of bootstrap, so (re-)install
# the guard unconditionally before running chroot apt-get install (removed before packaging).
mkdir -p -- "${ROOTFS_STAGE}/usr/sbin"
printf '#!/bin/sh\nexit 101\n' > "${ROOTFS_STAGE}/usr/sbin/policy-rc.d"
chmod 0755 "${ROOTFS_STAGE}/usr/sbin/policy-rc.d"

# Guarantee policy-rc.d prevents any guest service starts during APT install.
[[ -x "${ROOTFS_STAGE}/usr/sbin/policy-rc.d" ]] || cd_die "policy-rc.d guard missing in staging rootfs."

# Write signed APT sources from verified lock (never --allow-unauthenticated).
python3 - "${LOCK_INFO_JSON}" "${ROOTFS_STAGE}/etc/apt/sources.list" <<'PY'
import json
import sys
from pathlib import Path

info = json.loads(sys.argv[1])
out_path = Path(sys.argv[2])
lines = []
for repo in info["repositories"]:
    url = repo.get("url") or repo.get("snapshot_url") or repo.get("mirror_url")
    suite = repo.get("suite") or "trixie"
    components = repo.get("components") or ["main"]
    if isinstance(components, list):
        comp_str = " ".join(components)
    else:
        comp_str = str(components)
    lines.append(f"deb [signed-by=/usr/share/keyrings/debian-archive-keyring.gpg] {url} {suite} {comp_str}")
out_path.write_text("\n".join(lines) + "\n", encoding="utf-8")
PY

mkdir -p -- "${ROOTFS_STAGE}/usr/share/keyrings"
cp -- "${KEYRING_PATH}" "${ROOTFS_STAGE}/usr/share/keyrings/debian-archive-keyring.gpg"
chmod 0644 "${ROOTFS_STAGE}/usr/share/keyrings/debian-archive-keyring.gpg"

# Mount virtual filesystems inside staging rootfs only (tracked for cleanup).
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

# Copy static initramfs-tools module hint before kernel/initramfs generation.
mkdir -p -- "${ROOTFS_STAGE}/etc/initramfs-tools"
cp -- "${REPO_ROOT}/distro/overlay/etc/initramfs-tools/modules" \
      "${ROOTFS_STAGE}/etc/initramfs-tools/modules"
chmod 0644 "${ROOTFS_STAGE}/etc/initramfs-tools/modules"

# Helper: run commands inside staging rootfs with a predictable Debian PATH.
cd_chroot() {
    chroot "${ROOTFS_STAGE}" env PATH=/usr/sbin:/usr/bin:/sbin:/bin "$@"
}

# Temporarily provide a dereferenced regular /etc/resolv.conf for chroot APT fetches.
# On ubuntu-24.04, host /etc/resolv.conf is often a symlink to /run/systemd/resolve/stub-resolv.conf
# which dangles inside a chroot unless dereferenced. Always restored/cleaned before packaging.
install_temp_resolv_conf() {
    local guest_resolv="${ROOTFS_STAGE}/etc/resolv.conf"
    if [[ ! -r /etc/resolv.conf ]]; then
        cd_die "Host /etc/resolv.conf is unreadable; cannot configure temporary chroot DNS."
    fi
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

install_temp_resolv_conf

# Step 2: Install explicit locked packages with --no-install-recommends.
readarray -t PINNED_SPECS < <(python3 - "${LOCK_INFO_JSON}" <<'PY'
import json
import sys
info = json.loads(sys.argv[1])
for pkg in ("systemd-sysv", "udev", "dbus", "linux-image-amd64", "initramfs-tools", "ca-certificates"):
    print(f"{pkg}={info['packages'][pkg]}")
PY
)

cd_log "Installing pinned minimal packages: ${PINNED_SPECS[*]}"
if [[ "${#APT_VALID_UNTIL_OPTS[@]}" -gt 0 ]]; then
    DEBIAN_FRONTEND=noninteractive cd_chroot \
        apt-get "${APT_VALID_UNTIL_OPTS[@]}" update >> "${LOG_FILE}" 2>&1
    DEBIAN_FRONTEND=noninteractive cd_chroot \
        apt-get "${APT_VALID_UNTIL_OPTS[@]}" install -y --no-install-recommends "${PINNED_SPECS[@]}" >> "${LOG_FILE}" 2>&1
else
    DEBIAN_FRONTEND=noninteractive cd_chroot \
        apt-get update >> "${LOG_FILE}" 2>&1
    DEBIAN_FRONTEND=noninteractive cd_chroot \
        apt-get install -y --no-install-recommends "${PINNED_SPECS[@]}" >> "${LOG_FILE}" 2>&1
fi

# Install pinned desktop packages (Cage, Wayland, PipeWire, WirePlumber, foot, fonts, grim, procps, wlr-randr)
# ONLY when --profile desktop is selected. Zero GNOME, KDE, or Electron packages.
if [[ "${PROFILE}" == "desktop" ]]; then
    readarray -t DESKTOP_SPECS < <(python3 - "${LOCK_INFO_JSON}" <<'PY'
import json
import sys
info = json.loads(sys.argv[1])
dp = info.get("desktop_packages") or {}
if not dp:
    raise SystemExit("desktop_packages missing from verified config/sources.lock.json")
for pkg in sorted(dp):
    print(f"{pkg}={dp[pkg]}")
PY
)
    [[ ${#DESKTOP_SPECS[@]} -gt 0 ]] || cd_die "No pinned desktop packages found in lock."
    cd_log "Installing pinned minimal desktop packages (${#DESKTOP_SPECS[@]}): ${DESKTOP_SPECS[*]}"
    if [[ "${#APT_VALID_UNTIL_OPTS[@]}" -gt 0 ]]; then
        DEBIAN_FRONTEND=noninteractive cd_chroot \
            apt-get "${APT_VALID_UNTIL_OPTS[@]}" install -y --no-install-recommends "${DESKTOP_SPECS[@]}" >> "${LOG_FILE}" 2>&1
    else
        DEBIAN_FRONTEND=noninteractive cd_chroot \
            apt-get install -y --no-install-recommends "${DESKTOP_SPECS[@]}" >> "${LOG_FILE}" 2>&1
    fi
fi

restore_guest_resolv_conf

# Verify core Debian/GNU foundation and architecture inside guest.
GUEST_ARCH="$(cd_chroot dpkg --print-architecture)"
[[ "${GUEST_ARCH}" == "amd64" ]] || cd_die "Unexpected guest dpkg architecture: ${GUEST_ARCH}"

for core_pkg in libc6 coreutils apt dpkg systemd-sysv udev dbus linux-image-amd64 initramfs-tools ca-certificates; do
    pkg_status="$(cd_chroot dpkg-query -W -f='${Status}\n' "${core_pkg}" 2>/dev/null || true)"
    [[ "${pkg_status}" == "install ok installed" ]] \
        || cd_die "Required package not installed cleanly: ${core_pkg} (status: '${pkg_status}')"
done

# Verify /sbin/init resolves to systemd inside staging rootfs (no host symlink escape).
INIT_TARGET="$(readlink -- "${ROOTFS_STAGE}/sbin/init" || true)"
case "${INIT_TARGET}" in
    /lib/systemd/systemd|/usr/lib/systemd/systemd|../lib/systemd/systemd|../usr/lib/systemd/systemd)
        cd_log "Verified /sbin/init -> ${INIT_TARGET}"
        ;;
    *)
        cd_die "/sbin/init does not point to systemd (got: '${INIT_TARGET}')"
        ;;
esac

# Step 3: Resolve exact installed kernel release and verify virtio + ext4 support.
mapfile -t KVER_LIST < <(find "${ROOTFS_STAGE}/lib/modules" -mindepth 1 -maxdepth 1 -type d -printf '%f\n' | sort)
[[ ${#KVER_LIST[@]} -eq 1 ]] || cd_die "Expected exactly 1 kernel release in /lib/modules, found ${#KVER_LIST[@]}: ${KVER_LIST[*]:-none}"
KVER="${KVER_LIST[0]}"
cd_log "Resolved kernel release: ${KVER}"

KERNEL_SRC="${ROOTFS_STAGE}/boot/vmlinuz-${KVER}"
CONFIG_SRC="${ROOTFS_STAGE}/boot/config-${KVER}"
INITRD_SRC="${ROOTFS_STAGE}/boot/initrd.img-${KVER}"

[[ -f "${KERNEL_SRC}" ]] || cd_die "Missing kernel binary: ${KERNEL_SRC}"
[[ -f "${CONFIG_SRC}" ]] || cd_die "Missing kernel config: ${CONFIG_SRC}"

check_kernel_feature() {
    local sym="$1"
    local mod_name="$2"
    if grep -qE "^${sym}=y$" "${CONFIG_SRC}"; then
        cd_log "Kernel feature ${sym}=y (built-in)"
        return 0
    elif grep -qE "^${sym}=m$" "${CONFIG_SRC}"; then
        local mod_hits
        mod_hits="$(find "${ROOTFS_STAGE}/lib/modules/${KVER}" -type f \( -name "${mod_name}.ko" -o -name "${mod_name}.ko.xz" -o -name "${mod_name}.ko.zst" -o -name "${mod_name}.ko.gz" \) -print -quit)"
        if [[ -n "${mod_hits}" ]]; then
            cd_log "Kernel feature ${sym}=m (module ${mod_name} present)"
            return 0
        fi
        cd_die "Kernel config has ${sym}=m but module ${mod_name} is missing under /lib/modules/${KVER}"
    else
        cd_die "Required kernel feature ${sym} is neither built-in nor modular in ${CONFIG_SRC}"
    fi
}

check_kernel_feature "CONFIG_VIRTIO_PCI" "virtio_pci"
check_kernel_feature "CONFIG_VIRTIO_BLK" "virtio_blk"
check_kernel_feature "CONFIG_EXT4_FS" "ext4"

cd_log "Regenerating initramfs for ${KVER}..."
cd_chroot update-initramfs -c -k "${KVER}" >> "${LOG_FILE}" 2>&1 || \
    cd_chroot update-initramfs -u -k "${KVER}" >> "${LOG_FILE}" 2>&1
[[ -f "${INITRD_SRC}" ]] || cd_die "Missing generated initramfs: ${INITRD_SRC}"

# Inspect generated initramfs inside the guest chroot (where initramfs-tools is installed).
cd_chroot sh -c 'command -v lsinitramfs >/dev/null 2>&1' \
    || cd_die "lsinitramfs is missing inside guest rootfs; cannot verify initramfs modules."
INITRD_LIST="$(cd_chroot lsinitramfs "/boot/initrd.img-${KVER}")"
for mod_spec in "CONFIG_VIRTIO_PCI:virtio_pci" "CONFIG_VIRTIO_BLK:virtio_blk" "CONFIG_EXT4_FS:ext4"; do
    sym="${mod_spec%%:*}"
    mod="${mod_spec##*:}"
    if grep -qE "^${sym}=m$" "${CONFIG_SRC}"; then
        grep -qE "/${mod}\.ko(\.(xz|zst|gz))?$" <<< "${INITRD_LIST}" \
            || cd_die "Initramfs is missing required loadable module: ${mod}"
        cd_log "Verified ${mod} is present inside initramfs."
    fi
done

# Step 4: Copy static overlay templates (preserving /etc/os-release Debian 13 identity).
cd_log "Applying distro/overlay/ baseline configuration..."
for rel in \
    etc/hostname \
    etc/hosts \
    etc/fstab \
    etc/issue \
    etc/issue.net \
    etc/motd \
    etc/systemd/journald.conf.d/10-cyberdeck-bounded.conf; do
    src="${REPO_ROOT}/distro/overlay/${rel}"
    dst="${ROOTFS_STAGE}/${rel}"
    [[ -f "${src}" ]] || cd_die "Missing overlay template: ${src}"
    mkdir -p -- "$(dirname "${dst}")"
    cp -- "${src}" "${dst}"
    chmod 0644 "${dst}"
done

if [[ "${PROFILE}" == "desktop" ]]; then
    sed -i 's/console profile/desktop profile/g' "${ROOTFS_STAGE}/etc/issue" "${ROOTFS_STAGE}/etc/issue.net"
    sed -i 's/console baseline/Wayland desktop/g' "${ROOTFS_STAGE}/etc/motd"
fi

# Verify Debian 13 identity was preserved.
grep -q '^ID=debian$' "${ROOTFS_STAGE}/etc/os-release" || cd_die "/etc/os-release missing ID=debian"
grep -qE '^VERSION_ID="?13"?$' "${ROOTFS_STAGE}/etc/os-release" || cd_die "/etc/os-release missing VERSION_ID=13"
grep -q '^VERSION_CODENAME=trixie$' "${ROOTFS_STAGE}/etc/os-release" || cd_die "/etc/os-release missing VERSION_CODENAME=trixie"

# Render /etc/cyberdeck-build from template and forbid unresolved placeholders.
python3 - \
    "${REPO_ROOT}/distro/overlay/etc/cyberdeck/build-metadata.template" \
    "${ROOTFS_STAGE}/etc/cyberdeck-build" \
    "${BUILD_ID}" "${KVER}" "${SOURCE_COMMIT}" "${LOCK_SHA256}" "${BUILT_AT_UTC}" "${PROFILE}" <<'PY'
import re
import sys
from pathlib import Path

tpl_path, out_path, build_id, kver, commit, lock_sha, built_at, profile = sys.argv[1:9]
text = Path(tpl_path).read_text(encoding="utf-8")
replacements = {
    "<BUILD_ID>": build_id,
    "<TARGET>": "virtual-x86_64",
    "<ARCHITECTURE>": "x86_64",
    "<DEBIAN_ARCH>": "amd64",
    "<PROFILE>": profile,
    "<BOOT_METHOD>": "qemu-direct-linux",
    "<KERNEL_VERSION>": kver,
    "<SOURCE_COMMIT>": commit,
    "<SOURCE_LOCK_SHA256>": lock_sha,
    "<BUILT_AT_UTC>": built_at,
}
for k, v in replacements.items():
    text = text.replace(k, v)
if re.search(r"<[A-Z0-9_]+>", text):
    raise SystemExit("Unresolved placeholder left in /etc/cyberdeck-build")
Path(out_path).write_text(text, encoding="utf-8")
PY
chmod 0644 "${ROOTFS_STAGE}/etc/cyberdeck-build"

# Configure multi-user target, serial console getty, and empty fresh machine-id.
ln -sfn /lib/systemd/system/multi-user.target "${ROOTFS_STAGE}/etc/systemd/system/default.target"
mkdir -p -- "${ROOTFS_STAGE}/etc/systemd/system/getty.target.wants"
ln -sfn /lib/systemd/system/serial-getty@.service \
    "${ROOTFS_STAGE}/etc/systemd/system/getty.target.wants/serial-getty@ttyS0.service"
: > "${ROOTFS_STAGE}/etc/machine-id"
chmod 0444 "${ROOTFS_STAGE}/etc/machine-id"
rm -f -- "${ROOTFS_STAGE}/var/lib/dbus/machine-id"

# Quiet interactive kernel console (retains all diagnostic logs in dmesg & journald).
mkdir -p -- "${ROOTFS_STAGE}/etc/sysctl.d"
cp -- "${REPO_ROOT}/distro/overlay/etc/sysctl.d/10-cyberdeck-quiet-console.conf" \
      "${ROOTFS_STAGE}/etc/sysctl.d/10-cyberdeck-quiet-console.conf"
chmod 0644 "${ROOTFS_STAGE}/etc/sysctl.d/10-cyberdeck-quiet-console.conf"

# Verify user management tools exist inside the guest before creating 'cyber'.
for acct_cmd in id useradd passwd chpasswd; do
    cd_chroot sh -c 'command -v "$1" >/dev/null 2>&1' -- "${acct_cmd}" \
        || cd_die "Required account tool missing inside guest rootfs: ${acct_cmd}"
done

# Step 5: Create non-root 'cyber' user with locked password (NO hardcoded password).
if ! cd_chroot id cyber >/dev/null 2>&1; then
    cd_chroot useradd -m -s /bin/bash -U cyber >> "${LOG_FILE}" 2>&1
fi
cd_chroot passwd -l cyber >> "${LOG_FILE}" 2>&1

# Install interactive first-boot password setup service (tty1, skipped under cyberdeck.smoke=1).
mkdir -p -- "${ROOTFS_STAGE}/usr/local/lib/cyberdeck"
mkdir -p -- "${ROOTFS_STAGE}/etc/systemd/system/multi-user.target.wants"
cp -- "${REPO_ROOT}/distro/init/cyberdeck-firstboot-password.sh" \
      "${ROOTFS_STAGE}/usr/local/lib/cyberdeck/firstboot-password.sh"
chmod 0755 "${ROOTFS_STAGE}/usr/local/lib/cyberdeck/firstboot-password.sh"
cp -- "${REPO_ROOT}/distro/init/cyberdeck-firstboot-password.service" \
      "${ROOTFS_STAGE}/etc/systemd/system/cyberdeck-firstboot-password.service"
chmod 0644 "${ROOTFS_STAGE}/etc/systemd/system/cyberdeck-firstboot-password.service"
ln -sfn /etc/systemd/system/cyberdeck-firstboot-password.service \
    "${ROOTFS_STAGE}/etc/systemd/system/multi-user.target.wants/cyberdeck-firstboot-password.service"

# Install cmdline-gated dev login password loader (cyberdeck.dev_login=1 + virtio-cddevauth).
cp -- "${REPO_ROOT}/distro/init/cyberdeck-dev-login.sh" \
      "${ROOTFS_STAGE}/usr/local/lib/cyberdeck/dev-login.sh"
chmod 0755 "${ROOTFS_STAGE}/usr/local/lib/cyberdeck/dev-login.sh"
cp -- "${REPO_ROOT}/distro/init/cyberdeck-dev-login.service" \
      "${ROOTFS_STAGE}/etc/systemd/system/cyberdeck-dev-login.service"
chmod 0644 "${ROOTFS_STAGE}/etc/systemd/system/cyberdeck-dev-login.service"
ln -sfn /etc/systemd/system/cyberdeck-dev-login.service \
    "${ROOTFS_STAGE}/etc/systemd/system/multi-user.target.wants/cyberdeck-dev-login.service"

# Install cmdline-gated base boot smoke-test oneshot unit (cyberdeck.smoke=1) on both profiles.
cp -- "${REPO_ROOT}/distro/init/cyberdeck-smoke-test.sh" \
      "${ROOTFS_STAGE}/usr/local/lib/cyberdeck/smoke-test.sh"
chmod 0755 "${ROOTFS_STAGE}/usr/local/lib/cyberdeck/smoke-test.sh"
cp -- "${REPO_ROOT}/distro/init/cyberdeck-smoke-test.service" \
      "${ROOTFS_STAGE}/etc/systemd/system/cyberdeck-smoke-test.service"
chmod 0644 "${ROOTFS_STAGE}/etc/systemd/system/cyberdeck-smoke-test.service"
ln -sfn /etc/systemd/system/cyberdeck-smoke-test.service \
    "${ROOTFS_STAGE}/etc/systemd/system/multi-user.target.wants/cyberdeck-smoke-test.service"

# Optional on console, mandatory on desktop: install cyberdeck-telemetry .deb + Phase 04 smoke unit.
if [[ -n "${TELEMETRY_DEB}" ]]; then
    DEB_ARCH="$(dpkg-deb -f "${TELEMETRY_DEB}" Architecture)"
    [[ "${DEB_ARCH}" == "amd64" ]] || cd_die "Expected amd64 .deb for --telemetry-deb, got '${DEB_ARCH}'"

    cp -- "${TELEMETRY_DEB}" "${ROOTFS_STAGE}/tmp/cyberdeck-telemetry.deb"
    cd_chroot dpkg -i /tmp/cyberdeck-telemetry.deb >> "${LOG_FILE}" 2>&1
    rm -f -- "${ROOTFS_STAGE}/tmp/cyberdeck-telemetry.deb"

    # Verify postinst created non-root 'cyberdeck' system account.
    DAEMON_UID="$(cd_chroot id -u cyberdeck 2>/dev/null || true)"
    [[ "${DAEMON_UID}" =~ ^[0-9]+$ && "${DAEMON_UID}" -ne 0 ]] \
        || cd_die "cyberdeck system user missing or UID 0 after installing --telemetry-deb"

    # Grant non-root 'cyber' access to /run/cyberdeck/control.sock via group 'cyberdeck'.
    cd_chroot usermod -aG cyberdeck cyber >> "${LOG_FILE}" 2>&1

    # Enable cyberdeck-daemon.service using its installed unit path.
    if [[ -f "${ROOTFS_STAGE}/usr/lib/systemd/system/cyberdeck-daemon.service" ]]; then
        ln -sfn /usr/lib/systemd/system/cyberdeck-daemon.service \
            "${ROOTFS_STAGE}/etc/systemd/system/multi-user.target.wants/cyberdeck-daemon.service"
    elif [[ -f "${ROOTFS_STAGE}/lib/systemd/system/cyberdeck-daemon.service" ]]; then
        ln -sfn /lib/systemd/system/cyberdeck-daemon.service \
            "${ROOTFS_STAGE}/etc/systemd/system/multi-user.target.wants/cyberdeck-daemon.service"
    else
        cd_die "cyberdeck-daemon.service missing inside guest rootfs after installing --telemetry-deb"
    fi

    # Verify runtime shared libraries resolve inside the Debian 13 guest rootfs.
    for guest_bin in /usr/bin/cyberdeckd /usr/bin/cyberdeckctl; do
        ldd_out="$(cd_chroot ldd "${guest_bin}" 2>&1)" || cd_die "ldd failed for ${guest_bin}: ${ldd_out}"
        if [[ "${ldd_out}" == *"not found"* ]]; then
            cd_die "Missing shared library in guest for ${guest_bin}: ${ldd_out}"
        fi
        cd_log "Verified guest ldd for ${guest_bin}"
    done

    # Install cmdline-gated Phase 04 telemetry daemon smoke unit (cyberdeck.phase04_smoke=1).
    cp -- "${REPO_ROOT}/distro/init/cyberdeck-phase04-smoke.sh" \
          "${ROOTFS_STAGE}/usr/local/lib/cyberdeck/phase04-smoke.sh"
    chmod 0755 "${ROOTFS_STAGE}/usr/local/lib/cyberdeck/phase04-smoke.sh"
    cp -- "${REPO_ROOT}/distro/init/cyberdeck-phase04-smoke.service" \
          "${ROOTFS_STAGE}/etc/systemd/system/cyberdeck-phase04-smoke.service"
    chmod 0644 "${ROOTFS_STAGE}/etc/systemd/system/cyberdeck-phase04-smoke.service"
    ln -sfn /etc/systemd/system/cyberdeck-phase04-smoke.service \
        "${ROOTFS_STAGE}/etc/systemd/system/multi-user.target.wants/cyberdeck-phase04-smoke.service"
fi

# Desktop profile ONLY: install cyberdeck-shell, tty1 session auto-launch, and Phase 05 smoke unit.
# Console profile stays strictly minimal with NO GUI packages and NO session auto-launch.
if [[ "${PROFILE}" == "desktop" ]]; then
    SHELL_FILE_INFO="$(file -b -- "${SHELL_BIN}")"
    [[ "${SHELL_FILE_INFO}" == *"ELF 64-bit"* && "${SHELL_FILE_INFO}" == *"x86-64"* ]] \
        || cd_die "Expected x86-64 ELF for --shell-bin, got: ${SHELL_FILE_INFO}"
    if command -v readelf >/dev/null 2>&1; then
        SHELL_READELF_MACHINE="$(readelf -h -- "${SHELL_BIN}" 2>/dev/null | awk -F: '/Machine:/ {print $2}')"
        [[ "${SHELL_READELF_MACHINE}" == *"X86-64"* ]] \
            || cd_die "readelf expected Machine X86-64 for --shell-bin, got: ${SHELL_READELF_MACHINE}"
    fi

    # Add non-root 'cyber' to available seat/media groups.
    for grp in video input render audio; do
        if cd_chroot getent group "${grp}" >/dev/null 2>&1; then
            cd_chroot usermod -aG "${grp}" cyber >> "${LOG_FILE}" 2>&1
        fi
    done

    # Install native Rust + Slint shell binary and tty1 display-safe Cage session launcher.
    cp -- "${SHELL_BIN}" "${ROOTFS_STAGE}/usr/bin/cyberdeck-shell"
    chmod 0755 "${ROOTFS_STAGE}/usr/bin/cyberdeck-shell"
    mkdir -p -- "${ROOTFS_STAGE}/usr/local/bin" "${ROOTFS_STAGE}/etc/profile.d"
    cp -- "${REPO_ROOT}/distro/overlay/usr/local/bin/cyberdeck-session" \
          "${ROOTFS_STAGE}/usr/local/bin/cyberdeck-session"
    chmod 0755 "${ROOTFS_STAGE}/usr/local/bin/cyberdeck-session"
    cp -- "${REPO_ROOT}/distro/overlay/etc/profile.d/cyberdeck-session.sh" \
          "${ROOTFS_STAGE}/etc/profile.d/cyberdeck-session.sh"
    chmod 0644 "${ROOTFS_STAGE}/etc/profile.d/cyberdeck-session.sh"

    # Install root-owned Phase 06 application descriptors for cyberdeckd discovery.
    mkdir -p -- "${ROOTFS_STAGE}/usr/share/cyberdeck/apps"
    chmod 0755 "${ROOTFS_STAGE}/usr/share/cyberdeck" "${ROOTFS_STAGE}/usr/share/cyberdeck/apps"
    for app_toml in "${REPO_ROOT}"/config/apps/*.toml; do
        [[ -f "${app_toml}" ]] || continue
        cp -- "${app_toml}" "${ROOTFS_STAGE}/usr/share/cyberdeck/apps/"
        chmod 0644 "${ROOTFS_STAGE}/usr/share/cyberdeck/apps/$(basename "${app_toml}")"
    done

    # Verify runtime shared libraries resolve inside the Debian 13 guest rootfs.
    ldd_out="$(cd_chroot ldd /usr/bin/cyberdeck-shell 2>&1)" || cd_die "ldd failed for /usr/bin/cyberdeck-shell: ${ldd_out}"
    if [[ "${ldd_out}" == *"not found"* ]]; then
        cd_die "Missing shared library in guest for /usr/bin/cyberdeck-shell: ${ldd_out}"
    fi
    cd_log "Verified guest ldd for /usr/bin/cyberdeck-shell"

    # Generate a half-second WAV on the builder. The VM needs no Python runtime.
    python3 - "${ROOTFS_STAGE}/usr/local/lib/cyberdeck/stream-test.wav" <<'PY'
import sys
import wave
with wave.open(sys.argv[1], "wb") as output:
    output.setparams((1, 2, 48000, 0, "NONE", "not compressed"))
    output.writeframes(bytes(48000))
PY
    chmod 0644 "${ROOTFS_STAGE}/usr/local/lib/cyberdeck/stream-test.wav"

    # Install cmdline-gated Phase 05 desktop smoke unit (cyberdeck.phase05_smoke=1).
    cp -- "${REPO_ROOT}/distro/init/cyberdeck-phase05-smoke.sh" \
          "${ROOTFS_STAGE}/usr/local/lib/cyberdeck/phase05-smoke.sh"
    chmod 0755 "${ROOTFS_STAGE}/usr/local/lib/cyberdeck/phase05-smoke.sh"
    cp -- "${REPO_ROOT}/distro/init/cyberdeck-phase05-smoke.service" \
          "${ROOTFS_STAGE}/etc/systemd/system/cyberdeck-phase05-smoke.service"
    chmod 0644 "${ROOTFS_STAGE}/etc/systemd/system/cyberdeck-phase05-smoke.service"
    ln -sfn /etc/systemd/system/cyberdeck-phase05-smoke.service \
        "${ROOTFS_STAGE}/etc/systemd/system/multi-user.target.wants/cyberdeck-phase05-smoke.service"

    # Install cmdline-gated Phase 06 desktop & app integration smoke unit (cyberdeck.phase06_smoke=1).
    cp -- "${REPO_ROOT}/distro/init/cyberdeck-phase06-smoke.sh" \
          "${ROOTFS_STAGE}/usr/local/lib/cyberdeck/phase06-smoke.sh"
    chmod 0755 "${ROOTFS_STAGE}/usr/local/lib/cyberdeck/phase06-smoke.sh"
    cp -- "${REPO_ROOT}/distro/init/cyberdeck-phase06-smoke.service" \
          "${ROOTFS_STAGE}/etc/systemd/system/cyberdeck-phase06-smoke.service"
    chmod 0644 "${ROOTFS_STAGE}/etc/systemd/system/cyberdeck-phase06-smoke.service"
    ln -sfn /etc/systemd/system/cyberdeck-phase06-smoke.service \
        "${ROOTFS_STAGE}/etc/systemd/system/multi-user.target.wants/cyberdeck-phase06-smoke.service"
fi

# Verify smoke-test runtime tools exist inside the guest (bash, mountpoint, findmnt, systemctl, dpkg, mktemp, uname).
for smoke_cmd in bash mountpoint findmnt systemctl dpkg mktemp uname; do
    cd_chroot sh -c 'command -v "$1" >/dev/null 2>&1' -- "${smoke_cmd}" \
        || cd_die "Required smoke-test command missing inside guest rootfs: ${smoke_cmd}"
done
if [[ -n "${TELEMETRY_DEB}" ]]; then
    for p04_cmd in awk sed stat su; do
        cd_chroot sh -c 'command -v "$1" >/dev/null 2>&1' -- "${p04_cmd}" \
            || cd_die "Required Phase 04 smoke command missing inside guest rootfs: ${p04_cmd}"
    done
fi

# Capture installed package manifest before cleanup.
cd_chroot dpkg-query -W \
    -f='${Package}\t${Version}\t${Architecture}\t${Installed-Size}\t${db:Status-Abbrev}\n' \
    | sort > "${OUT_DIR}/package-manifest.txt"
chmod 0644 "${OUT_DIR}/package-manifest.txt"

# Copy matching kernel and initramfs out before unmounting/packaging.
cp -- "${KERNEL_SRC}" "${OUT_DIR}/kernel"
cp -- "${INITRD_SRC}" "${OUT_DIR}/initramfs"
chmod 0644 "${OUT_DIR}/kernel" "${OUT_DIR}/initramfs"

# Unmount staging virtual filesystems BEFORE creating rootfs.ext4.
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

# Guarantee guest /etc/resolv.conf is restored/cleaned before packaging even if a future step edits it.
restore_guest_resolv_conf
rm -f -- "${ROOTFS_STAGE}/usr/sbin/policy-rc.d"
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
[[ ! -e "${ROOTFS_STAGE}/usr/sbin/policy-rc.d" ]] || cd_die "Build-only policy-rc.d still present before packaging."

# Step 6: Build regular-file ext4 image using mke2fs -t ext4 -d (no block device, no loop mount).
MEASURED_MB="$(du -sm -- "${ROOTFS_STAGE}" | cut -f1)"
AUTO_MB="$(python3 - "${MEASURED_MB}" <<'PY'
import math
import sys
measured = int(sys.argv[1])
target = max(512, int(math.ceil((measured * 1.4 + 256) / 64.0)) * 64)
print(target)
PY
)"

if [[ -n "${IMAGE_SIZE_MB}" ]]; then
    if (( 10#${IMAGE_SIZE_MB} < AUTO_MB )); then
        cd_die "--image-size-mb (${IMAGE_SIZE_MB}) is smaller than minimum recommended (${AUTO_MB} MB for ${MEASURED_MB} MB rootfs)."
    fi
    FINAL_SIZE_MB="$((10#${IMAGE_SIZE_MB}))"
else
    FINAL_SIZE_MB="${AUTO_MB}"
fi

cd_log "Creating rootfs.ext4 regular file (${FINAL_SIZE_MB} MiB for ${MEASURED_MB} MiB staging tree)..."
truncate -s "${FINAL_SIZE_MB}M" "${OUT_DIR}/rootfs.ext4"
mke2fs -t ext4 -L cyberdeck-root -d "${ROOTFS_STAGE}" -F "${OUT_DIR}/rootfs.ext4" >> "${LOG_FILE}" 2>&1
chmod 0644 "${OUT_DIR}/rootfs.ext4"

cd_log "Running non-modifying e2fsck check..."
e2fsck -n -f "${OUT_DIR}/rootfs.ext4" >> "${LOG_FILE}" 2>&1

cd_log "Inspecting generated artifact file types..."
file -b "${OUT_DIR}/kernel" >> "${LOG_FILE}"
file -b "${OUT_DIR}/initramfs" >> "${LOG_FILE}"
file -b "${OUT_DIR}/rootfs.ext4" >> "${LOG_FILE}"

# Write boot instructions (explicitly NOT a standalone ISO, never for tablet).
cat > "${OUT_DIR}/boot-instructions.md" <<EOF
# CyberDeck OS — Virtual Edition Boot Instructions (${BUILD_ID})

> **Important:** This is a **QEMU direct-kernel-boot bundle** (\`kernel\`,
> \`initramfs\`, and raw \`rootfs.ext4\`), **not a standalone bootable ISO**.
> Never flash or write these files to \`tablet-tbx304l\` or any physical drive.

## Verification Status

- Build: \`PASS\` (Phase 02 offline artifact checks)
- VM boot: \`NOT_STARTED\` (requires Phase 03 QEMU smoke run)
- Hardware boot: \`NOT_APPLICABLE\`

## Artifact Summary

- Target: \`virtual-x86_64\` (\`x86_64\` / Debian \`amd64\`)
- Release: Debian 13 (\`trixie\`), profile \`${PROFILE}\`
- Kernel release: \`${KVER}\`
- Source commit: \`${SOURCE_COMMIT}\`
- Source lock SHA-256: \`${LOCK_SHA256}\`

## Booting a Disposable Copy in QEMU

Always copy \`rootfs.ext4\` to a disposable file (or QCOW2 overlay) before booting:

\`\`\`bash
cp rootfs.ext4 /tmp/test-rootfs.ext4
qemu-system-x86_64 \\
  -machine q35 -accel tcg -m 2048 -smp 2 \\
  -kernel kernel -initrd initramfs \\
  -drive file=/tmp/test-rootfs.ext4,format=raw,if=virtio \\
  -append "root=/dev/vda rw rootwait console=ttyS0" \\
  -display none -serial stdio -monitor none -nic none -no-reboot
\`\`\`

Append \`cyberdeck.smoke=1\` to \`-append\` to run the one-shot boot verification
service, which emits \`CYBERDECK_BOOT_OK:${BUILD_ID}\` on serial after all checks pass.
When \`cyberdeck-telemetry\` is installed, append \`cyberdeck.phase04_smoke=1\` for
\`CYBERDECK_PHASE04_OK:${BUILD_ID}\`. On \`desktop\` builds, append
\`cyberdeck.phase05_smoke=1\` for \`CYBERDECK_PHASE05_OK:${BUILD_ID}\`, or
\`cyberdeck.console=1\` to bypass tty1 GUI auto-launch for recovery.
EOF

cd_log "Build complete; finalizing manifest.json and SHA256SUMS (vm_boot=NOT_STARTED)."

# Generate manifest.json and SHA256SUMS from actual finalized files on disk.
python3 - "${OUT_DIR}" "${BUILD_ID}" "${SOURCE_COMMIT}" "${LOCK_SHA256}" "${KVER}" "${PROFILE}" "${BUILT_AT_UTC}" <<'PY'
import hashlib
import json
import sys
from pathlib import Path

out_dir = Path(sys.argv[1])
build_id, commit, lock_sha, kver, profile, built_at = sys.argv[2:8]

payload_names = [
    "kernel",
    "initramfs",
    "rootfs.ext4",
    "package-manifest.txt",
    "build.log",
    "boot-instructions.md",
]

def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(1024 * 1024), b""):
            h.update(chunk)
    return h.hexdigest()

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
    "target": "virtual-x86_64",
    "architecture": "x86_64",
    "boot_method": "qemu-direct-linux",
    "standalone_iso": False,
    "build_id": build_id,
    "profile": profile,
    "source_commit": commit,
    "built_at_utc": built_at,
    "distribution": "debian",
    "debian_release": "13",
    "suite": "trixie",
    "debian_arch": "amd64",
    "source_lock_sha256": lock_sha,
    "kernel_version": kver,
    "files": files_meta,
    "verification": {
        "build": "PASS",
        "vm_boot": "NOT_STARTED",
        "hardware_boot": "NOT_APPLICABLE",
    },
}

manifest_path = out_dir / "manifest.json"
manifest_path.write_text(json.dumps(manifest, indent=2) + "\n", encoding="utf-8")
manifest_sha = sha256_file(manifest_path)
sums_lines.append(f"{manifest_sha}  manifest.json")

(out_dir / "SHA256SUMS").write_text("\n".join(sorted(sums_lines, key=lambda s: s.split("  ", 1)[1])) + "\n", encoding="utf-8")
PY

# Make output bundle world-readable (0755 dir, 0644 files) so non-root CI upload-artifact succeeds.
chmod 0755 "${OUT_DIR}"
for out_name in kernel initramfs rootfs.ext4 package-manifest.txt build.log boot-instructions.md manifest.json SHA256SUMS; do
    [[ -f "${OUT_DIR}/${out_name}" ]] && chmod 0644 "${OUT_DIR}/${out_name}"
done

# Self-verify bundle without appending to already-hashed build.log.
bash "${SCRIPT_DIR}/verify-artifacts.sh" "${OUT_DIR}"
printf 'CYBERDECK_VIRTUAL_BUILD_OK:%s\n' "${BUILD_ID}"
