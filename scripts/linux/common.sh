#!/usr/bin/env bash
# Shared strict Bash helpers for CyberDeck OS Linux builder scripts (Phase 01).
# Intended to be sourced by Linux scripts (e.g., doctor.sh, build-virtual.sh).
# Must remain LF-terminated and safe for paths containing spaces.

if [[ "${CYBERDECK_COMMON_SH_LOADED:-0}" == "1" ]]; then
    return 0 2>/dev/null || exit 0
fi
CYBERDECK_COMMON_SH_LOADED=1

set -euo pipefail
IFS=$'\n\t'

declare -ga CB_CLEANUP_MOUNTS=()
declare -ga CB_CLEANUP_FILES=()
declare -ga CB_CLEANUP_DIRS=()
CB_CLEANUP_INSTALLED=0

cb_timestamp_utc() {
    date -u '+%Y-%m-%dT%H:%M:%SZ'
}

cb_log() {
    local ts
    ts="$(cb_timestamp_utc)"
    printf '[%s] INFO: %s\n' "${ts}" "$*"
}

cb_warn() {
    local ts
    ts="$(cb_timestamp_utc)"
    printf '[%s] WARN: %s\n' "${ts}" "$*" >&2
}

cb_err() {
    local ts
    ts="$(cb_timestamp_utc)"
    printf '[%s] ERROR: %s\n' "${ts}" "$*" >&2
}

cb_die() {
    cb_err "$*"
    exit 1
}

cb_repo_root() {
    local script_dir
    script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
    cd "${script_dir}/../.." && pwd -P
}

cb_require_linux() {
    local os_name
    os_name="$(uname -s 2>/dev/null || printf 'unknown')"
    if [[ "${os_name}" != "Linux" ]]; then
        cb_die "This script must run on native Linux (detected: ${os_name}). Do not require WSL or Docker Desktop."
    fi
}

cb_require_cmd() {
    local cmd="$1"
    if ! command -v -- "${cmd}" >/dev/null 2>&1; then
        cb_die "Required command not found: ${cmd}"
    fi
}

cb_require_file() {
    local path="$1"
    if [[ ! -f "${path}" ]]; then
        cb_die "Required file not found: ${path}"
    fi
}

cb_require_dir() {
    local path="$1"
    if [[ ! -d "${path}" ]]; then
        cb_die "Required directory not found: ${path}"
    fi
}

cb_require_nonempty() {
    local name="$1"
    local val="$2"
    if [[ -z "${val}" ]]; then
        cb_die "Required value '${name}' must not be empty."
    fi
}

cb_require_id() {
    local name="$1"
    local val="$2"
    if [[ ! "${val}" =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$ ]]; then
        cb_die "Invalid ${name} '${val}': must match ^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$"
    fi
}

cb_require_positive_int() {
    local name="$1"
    local val="$2"
    local min_val="${3:-1}"
    local max_val="${4:-86400}"
    if [[ ! "${val}" =~ ^[0-9]+$ ]]; then
        cb_die "Invalid ${name} '${val}': must be a positive integer."
    fi
    local num=$((10#${val}))
    if (( num < min_val || num > max_val )); then
        cb_die "Invalid ${name} '${val}': must be between ${min_val} and ${max_val}."
    fi
}

cb_require_safe_relpath() {
    local rel="$1"
    if [[ -z "${rel}" ]]; then
        cb_die "Relative path must not be empty."
    fi
    if [[ "${rel}" == /* ]]; then
        cb_die "Absolute path rejected where relative path required: ${rel}"
    fi
    if [[ "${rel}" == *$'\n'* || "${rel}" == *$'\r'* ]]; then
        cb_die "Control character rejected in relative path."
    fi
    local IFS='/'
    local -a parts
    read -r -a parts <<< "${rel}"
    local part
    for part in "${parts[@]}"; do
        if [[ "${part}" == ".." ]]; then
            cb_die "Path traversal rejected: ${rel}"
        fi
    done
}

cb_resolve_path() {
    local target="$1"
    if command -v realpath >/dev/null 2>&1; then
        realpath -m -- "${target}"
    else
        python3 -c 'import os, sys; print(os.path.realpath(os.path.abspath(sys.argv[1])))' "${target}"
    fi
}

cb_require_not_root_target() {
    local label="$1"
    local target="$2"
    if [[ -z "${target}" ]]; then
        cb_die "${label} path must not be empty."
    fi
    if [[ "${target}" == *$'\n'* || "${target}" == *$'\r'* ]]; then
        cb_die "${label} path contains control characters."
    fi
    local resolved
    resolved="$(cb_resolve_path "${target}")" || cb_die "Failed to resolve ${label} path: ${target}"
    case "${resolved}" in
        ""|"/"|"/bin"|"/boot"|"/dev"|"/etc"|"/home"|"/lib"|"/lib32"|"/lib64"|"/media"|"/mnt"|"/opt"|"/proc"|"/root"|"/run"|"/sbin"|"/srv"|"/sys"|"/tmp"|"/usr"|"/var")
            cb_die "Refusing unsafe system path for ${label}: ${resolved}"
            ;;
    esac
    case "${resolved}" in
        /dev/*|/proc/*|/sys/*|/boot/*|/etc/*|/usr/*|/bin/*|/sbin/*|/lib/*|/lib64/*)
            cb_die "Refusing protected system tree for ${label}: ${resolved}"
            ;;
    esac
}

cb_warn_if_non_native_fs() {
    local path="$1"
    local fs_type=""
    if command -v stat >/dev/null 2>&1; then
        fs_type="$(stat -f -c '%T' -- "${path}" 2>/dev/null || true)"
    fi
    case "${fs_type}" in
        ntfs|fuseblk|cifs|smb2|9p|v9fs|drvfs)
            cb_warn "Path '${path}' appears to reside on non-native filesystem '${fs_type}'. Use a native Linux filesystem (e.g., ext4/tmpfs) for rootfs builds."
            ;;
    esac
}

cb_has_active_mount_under() {
    local dir="$1"
    if command -v findmnt >/dev/null 2>&1; then
        local found
        found="$(findmnt -rn -o TARGET 2>/dev/null || true)"
        if [[ -n "${found}" ]]; then
            local line
            while IFS= read -r line; do
                if [[ "${line}" == "${dir}" || "${line}" == "${dir}/"* ]]; then
                    return 0
                fi
            done <<< "${found}"
        fi
        return 1
    fi
    if [[ ${#CB_CLEANUP_MOUNTS[@]} -gt 0 ]]; then
        local mp
        for mp in "${CB_CLEANUP_MOUNTS[@]}"; do
            if [[ "${mp}" == "${dir}" || "${mp}" == "${dir}/"* ]]; then
                if ! command -v mountpoint >/dev/null 2>&1 || mountpoint -q -- "${mp}" 2>/dev/null; then
                    return 0
                fi
            fi
        done
    fi
    if command -v mountpoint >/dev/null 2>&1 && mountpoint -q -- "${dir}" 2>/dev/null; then
        return 0
    fi
    return 1
}

cb_register_mount() {
    local mp="$1"
    local resolved
    resolved="$(cb_resolve_path "${mp}")"
    cb_require_not_root_target "mountpoint" "${resolved}"
    local existing
    if [[ ${#CB_CLEANUP_MOUNTS[@]} -gt 0 ]]; then
        for existing in "${CB_CLEANUP_MOUNTS[@]}"; do
            if [[ "${existing}" == "${resolved}" ]]; then
                return 0
            fi
        done
    fi
    CB_CLEANUP_MOUNTS+=("${resolved}")
}

cb_register_temp_file() {
    local f="$1"
    local resolved
    resolved="$(cb_resolve_path "${f}")"
    cb_require_not_root_target "temp file" "${resolved}"
    CB_CLEANUP_FILES+=("${resolved}")
}

cb_register_temp_dir() {
    local d="$1"
    local resolved
    resolved="$(cb_resolve_path "${d}")"
    cb_require_not_root_target "temp dir" "${resolved}"
    CB_CLEANUP_DIRS+=("${resolved}")
}

cb_mktemp_dir() {
    local prefix="${1:-cyberdeck}"
    local base_dir="${2:-${CYBERDECK_WORK_DIR:-${TMPDIR:-/tmp}}}"
    cb_require_id "temp prefix" "${prefix}"
    mkdir -p -- "${base_dir}"
    cb_require_dir "${base_dir}"
    cb_warn_if_non_native_fs "${base_dir}"
    local created
    created="$(mktemp -d "${base_dir}/${prefix}.XXXXXXXX")"
    cb_register_temp_dir "${created}"
    printf '%s\n' "${created}"
}

cb_mount_image_file() {
    local image_file="$1"
    local mountpoint="$2"
    local allowed_root="$3"
    local options="${4:-loop,nodev,nosuid}"

    cb_require_linux
    local img_resolved mp_resolved root_resolved
    img_resolved="$(cb_resolve_path "${image_file}")"
    mp_resolved="$(cb_resolve_path "${mountpoint}")"
    root_resolved="$(cb_resolve_path "${allowed_root}")"

    cb_require_not_root_target "mount root" "${root_resolved}"
    cb_require_not_root_target "mountpoint" "${mp_resolved}"

    if [[ ! -f "${img_resolved}" || -L "${img_resolved}" ]]; then
        cb_die "Refusing to mount non-regular file or symlink: ${img_resolved}"
    fi
    if [[ -b "${img_resolved}" ]]; then
        cb_die "Refusing to mount block device: ${img_resolved}"
    fi
    if [[ "${img_resolved}" != "${root_resolved}/"* ]]; then
        cb_die "Image file must reside inside workspace '${root_resolved}': ${img_resolved}"
    fi
    if [[ "${mp_resolved}" != "${root_resolved}/"* ]]; then
        cb_die "Mountpoint must reside inside workspace '${root_resolved}': ${mp_resolved}"
    fi
    if [[ ! -d "${mp_resolved}" ]]; then
        cb_die "Mountpoint directory does not exist: ${mp_resolved}"
    fi

    cb_register_mount "${mp_resolved}"
    if (( EUID == 0 )); then
        mount -o "${options}" -- "${img_resolved}" "${mp_resolved}"
    elif command -v sudo >/dev/null 2>&1 && sudo -n true >/dev/null 2>&1; then
        sudo -n mount -o "${options}" -- "${img_resolved}" "${mp_resolved}"
    else
        cb_die "Mounting loop image requires root or passwordless sudo."
    fi
}

cb_unmount_tracked() {
    local rc=0
    local idx mp
    if [[ ${#CB_CLEANUP_MOUNTS[@]} -eq 0 ]]; then
        return 0
    fi
    for (( idx=${#CB_CLEANUP_MOUNTS[@]}-1; idx>=0; idx-- )); do
        mp="${CB_CLEANUP_MOUNTS[${idx}]}"
        if [[ -z "${mp}" ]]; then
            continue
        fi
        if command -v mountpoint >/dev/null 2>&1 && ! mountpoint -q -- "${mp}" 2>/dev/null; then
            continue
        fi
        cb_log "Unmounting tracked path: ${mp}"
        if (( EUID == 0 )); then
            if ! umount -- "${mp}"; then
                cb_warn "Failed to unmount '${mp}'; leaving path intact for safety."
                rc=1
            fi
        elif command -v sudo >/dev/null 2>&1 && sudo -n true >/dev/null 2>&1; then
            if ! sudo -n umount -- "${mp}"; then
                cb_warn "Failed to unmount '${mp}' via sudo; leaving path intact for safety."
                rc=1
            fi
        else
            cb_warn "Cannot unmount '${mp}' without privileges; leaving path intact for safety."
            rc=1
        fi
    done
    return "${rc}"
}

cb_cleanup() {
    local original_rc=$?
    local idx target unmount_failed=0

    # Always unmount first so subsequent removal can never cross an active mount.
    if ! cb_unmount_tracked; then
        unmount_failed=1
        cb_warn "One or more mounts remained active during cleanup; refusing to remove tracked directories."
    fi

    if [[ ${#CB_CLEANUP_FILES[@]} -gt 0 ]]; then
        for (( idx=${#CB_CLEANUP_FILES[@]}-1; idx>=0; idx-- )); do
            target="${CB_CLEANUP_FILES[${idx}]}"
            if [[ -n "${target}" && -e "${target}" && ! -d "${target}" ]]; then
                rm -f -- "${target}" || cb_warn "Failed to remove temp file: ${target}"
            fi
        done
    fi

    if (( unmount_failed == 0 )) && [[ ${#CB_CLEANUP_DIRS[@]} -gt 0 ]]; then
        for (( idx=${#CB_CLEANUP_DIRS[@]}-1; idx>=0; idx-- )); do
            target="${CB_CLEANUP_DIRS[${idx}]}"
            if [[ -z "${target}" || ! -d "${target}" ]]; then
                continue
            fi
            if cb_has_active_mount_under "${target}"; then
                cb_warn "Refusing to remove directory with active mount underneath: ${target}"
                continue
            fi
            rm -rf --one-file-system -- "${target}" || cb_warn "Failed to remove temp directory: ${target}"
        done
    fi

    return "${original_rc}"
}

cb_install_cleanup_trap() {
    if [[ "${CB_CLEANUP_INSTALLED}" == "1" ]]; then
        return 0
    fi
    CB_CLEANUP_INSTALLED=1
    trap cb_cleanup EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
}

cb_run_timeout() {
    local seconds="$1"
    shift
    cb_require_positive_int "timeout seconds" "${seconds}" 1 7200
    cb_require_cmd timeout
    timeout --signal=TERM --kill-after=10 "${seconds}" "$@"
}

cb_sha256_file() {
    local file="$1"
    cb_require_file "${file}"
    cb_require_cmd sha256sum
    local line
    line="$(sha256sum -- "${file}")"
    printf '%s\n' "${line%% *}"
}

cb_require_verified_source_lock() {
    local lock_file="$1"
    cb_require_file "${lock_file}"
    cb_require_cmd python3
    python3 - "${lock_file}" <<'PY'
import json
import re
import sys
from pathlib import Path

path = Path(sys.argv[1])
def reject_dups(pairs):
    obj = {}
    for k, v in pairs:
        if k in obj:
            raise SystemExit(f"LOCK_INVALID: duplicate key {k!r}")
        obj[k] = v
    return obj

data = json.loads(path.read_text(encoding="utf-8"), object_pairs_hook=reject_dups)
if not isinstance(data, dict):
    raise SystemExit("LOCK_INVALID: root must be a JSON object")
if data.get("schema_version") != 1:
    raise SystemExit(f"LOCK_INVALID: unsupported schema_version {data.get('schema_version')!r}")
if data.get("lock_ready_for_build") is not True:
    raise SystemExit("LOCK_NOT_VERIFIED: lock_ready_for_build is not true")
if data.get("verification_status") != "VERIFIED":
    raise SystemExit(f"LOCK_NOT_VERIFIED: top-level verification_status is {data.get('verification_status')!r}")

debian = data.get("debian")
if not isinstance(debian, dict) or debian.get("suite") != "trixie":
    raise SystemExit("LOCK_NOT_VERIFIED: debian.suite must be 'trixie'")
if debian.get("verification_status") != "VERIFIED":
    raise SystemExit(f"LOCK_NOT_VERIFIED: debian.verification_status is {debian.get('verification_status')!r}")

keyring_sha = debian.get("keyring_sha256")
if not isinstance(keyring_sha, str) or not re.fullmatch(r"[0-9a-f]{64}", keyring_sha):
    raise SystemExit("LOCK_NOT_VERIFIED: debian.keyring_sha256 must be a 64-hex digest")
keyring_deb_url = debian.get("keyring_deb_url")
if keyring_deb_url is not None and (not isinstance(keyring_deb_url, str) or not keyring_deb_url.startswith("https://")):
    raise SystemExit("LOCK_NOT_VERIFIED: debian.keyring_deb_url must be an https URL")
keyring_deb_sha = debian.get("keyring_deb_sha256")
if keyring_deb_sha is not None and (not isinstance(keyring_deb_sha, str) or not re.fullmatch(r"[0-9a-f]{64}", keyring_deb_sha)):
    raise SystemExit("LOCK_NOT_VERIFIED: debian.keyring_deb_sha256 must be a 64-hex digest")

amd64 = (debian.get("architectures") or {}).get("amd64")
if not isinstance(amd64, dict) or amd64.get("verification_status") != "VERIFIED":
    raise SystemExit("LOCK_NOT_VERIFIED: debian.architectures.amd64 is not VERIFIED")
repos = amd64.get("repositories")
if not isinstance(repos, list) or not repos:
    raise SystemExit("LOCK_NOT_VERIFIED: no amd64 repositories defined")
for i, repo in enumerate(repos):
    if repo.get("verification_status") != "VERIFIED" or repo.get("signature_verified") is not True:
        raise SystemExit(f"LOCK_NOT_VERIFIED: repository[{i}] is not verified/signed")
    url = repo.get("url")
    if not isinstance(url, str) or not url.startswith("https://") or "{" in url:
        raise SystemExit(f"LOCK_NOT_VERIFIED: repository[{i}].url is not a concrete https URL")
    if not isinstance(repo.get("inrelease_sha256"), str) or not re.fullmatch(r"[0-9a-f]{64}", repo["inrelease_sha256"]):
        raise SystemExit(f"LOCK_NOT_VERIFIED: repository[{i}].inrelease_sha256 missing/invalid")

required_pkgs = ("systemd-sysv", "udev", "dbus", "linux-image-amd64", "initramfs-tools", "ca-certificates")
pkgs = amd64.get("packages")
if not isinstance(pkgs, dict):
    raise SystemExit("LOCK_NOT_VERIFIED: amd64.packages missing")
for name in required_pkgs:
    entry = pkgs.get(name)
    if not isinstance(entry, dict) or entry.get("verification_status") != "VERIFIED":
        raise SystemExit(f"LOCK_NOT_VERIFIED: package {name!r} is not VERIFIED")
    if not isinstance(entry.get("version"), str) or not entry["version"].strip():
        raise SystemExit(f"LOCK_NOT_VERIFIED: package {name!r} missing version")
    if not isinstance(entry.get("sha256"), str) or not re.fullmatch(r"[0-9a-f]{64}", entry["sha256"]):
        raise SystemExit(f"LOCK_NOT_VERIFIED: package {name!r} missing/invalid sha256")
print("LOCK_OK")
PY
}
