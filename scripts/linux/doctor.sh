#!/usr/bin/env bash
# CyberDeck OS Linux builder doctor (Phase 01).
# Checks all prerequisites for deterministic minimal Debian 13 (trixie) amd64 builds
# and QEMU verification. Prints CYBERDECK_BUILDER_READY ONLY when every required check passes.
#
# Usage:
#   bash scripts/linux/doctor.sh [--json] [--workspace <dir>] [--require-lock] [--lock <file>]
set -euo pipefail
IFS=$'\n\t'

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
# shellcheck source=scripts/linux/common.sh
source "${SCRIPT_DIR}/common.sh"

REPO_ROOT="$(cb_repo_root)"
JSON_MODE=0
REQUIRE_LOCK=0
LOCK_FILE="${REPO_ROOT}/config/sources.lock.json"
KEYRING_PATH="/usr/share/keyrings/debian-archive-keyring.gpg"
WORKSPACE_DIR="${CYBERDECK_WORK_DIR:-${REPO_ROOT}/work}"

usage() {
    cat >&2 <<'EOF'
Usage: bash scripts/linux/doctor.sh [options]

Options:
  --json               Output machine-readable JSON report to stdout
  --workspace <dir>    Directory to check for filesystem type and free space
  --keyring <path>     Path to Debian archive keyring GPG file (default: /usr/share/keyrings/debian-archive-keyring.gpg)
  --require-lock       Also require config/sources.lock.json to be VERIFIED (and match keyring SHA-256)
  --lock <file>        Path to sources.lock.json (default: config/sources.lock.json)
  -h, --help           Show this help
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --json)
            JSON_MODE=1
            shift
            ;;
        --workspace)
            [[ $# -ge 2 ]] || cb_die "Missing value for --workspace"
            WORKSPACE_DIR="$2"
            shift 2
            ;;
        --keyring)
            [[ $# -ge 2 ]] || cb_die "Missing value for --keyring"
            KEYRING_PATH="$2"
            shift 2
            ;;
        --require-lock)
            REQUIRE_LOCK=1
            shift
            ;;
        --lock)
            [[ $# -ge 2 ]] || cb_die "Missing value for --lock"
            LOCK_FILE="$2"
            shift 2
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            cb_die "Unknown argument: $1"
            ;;
    esac
done

# Ensure /sbin and /usr/sbin are checked for e2fsprogs without mutating caller's environment files.
PATH="${PATH}:/usr/local/sbin:/usr/sbin:/sbin"
export PATH

REQUIRED_FAILURES=()
WARNINGS=()
CHECKS_LINES=()

record_check() {
    local name="$1"
    local required="$2"
    local status="$3"
    local detail="$4"
    CHECKS_LINES+=("${name}|${required}|${status}|${detail}")
    if [[ "${required}" == "true" && "${status}" != "PASS" ]]; then
        REQUIRED_FAILURES+=("${name}")
    fi
}

first_line() {
    local text="${1:-}"
    local line="${text%%$'\n'*}"
    printf '%s' "${line%$'\r'}"
}

check_os_linux() {
    local os_name
    os_name="$(uname -s 2>/dev/null || printf 'unknown')"
    if [[ "${os_name}" == "Linux" ]]; then
        local arch
        arch="$(uname -m 2>/dev/null || printf 'unknown')"
        record_check "linux_os" "true" "PASS" "${os_name} ${arch}"
    else
        record_check "linux_os" "true" "FAIL" "Detected ${os_name}; Linux builder required"
    fi
}

check_tool() {
    local name="$1"
    local cmd="$2"
    local required="$3"
    local ver_flag="${4:---version}"
    local found_path=""
    if found_path="$(command -v -- "${cmd}" 2>/dev/null)"; then
        local ver="installed"
        if [[ -n "${ver_flag}" ]]; then
            local raw
            raw="$("${found_path}" "${ver_flag}" 2>&1 || true)"
            if [[ -n "${raw}" ]]; then
                ver="$(first_line "${raw}")"
            fi
        fi
        record_check "${name}" "${required}" "PASS" "${found_path} | ${ver}"
    else
        record_check "${name}" "${required}" "MISSING" "${cmd} not found in PATH or sbin"
    fi
}

check_bash_version() {
    local maj="${BASH_VERSINFO[0]:-0}"
    local min="${BASH_VERSINFO[1]:-0}"
    local ver="${BASH_VERSION:-unknown}"
    if (( maj >= 4 )); then
        record_check "bash" "true" "PASS" "$(command -v bash) | GNU bash ${ver}"
    else
        record_check "bash" "true" "FAIL" "bash >= 4.0 required (got ${ver}, major=${maj} minor=${min})"
    fi
}

check_python3_version() {
    if ! command -v python3 >/dev/null 2>&1; then
        record_check "python3" "true" "MISSING" "python3 not found"
        return
    fi
    local py_path py_ver
    py_path="$(command -v python3)"
    py_ver="$(python3 -c 'import sys; print(sys.version.split()[0])' 2>/dev/null || printf 'unknown')"
    if python3 -c 'import sys; raise SystemExit(0 if sys.version_info >= (3, 11) else 1)' >/dev/null 2>&1; then
        record_check "python3" "true" "PASS" "${py_path} | Python ${py_ver}"
    else
        record_check "python3" "true" "FAIL" "${py_path} | Python ${py_ver} (< 3.11)"
    fi
}

check_bootstrap_tool() {
    local has_mm=0
    local has_db=0
    local details=()
    if command -v mmdebstrap >/dev/null 2>&1; then
        has_mm=1
        details+=("mmdebstrap=$(first_line "$(mmdebstrap --version 2>&1 || true)")")
    fi
    if command -v debootstrap >/dev/null 2>&1; then
        has_db=1
        details+=("debootstrap=$(first_line "$(debootstrap --version 2>&1 || true)")")
    fi
    if (( has_mm == 1 || has_db == 1 )); then
        local joined
        joined="$(IFS=,; printf '%s' "${details[*]}")"
        record_check "bootstrap_tool" "true" "PASS" "${joined}"
    else
        record_check "bootstrap_tool" "true" "MISSING" "Neither mmdebstrap nor debootstrap is installed"
    fi
}

check_debian_keyring() {
    local keyring_path="${KEYRING_PATH}"
    if [[ -f "${keyring_path}" ]]; then
        local detail="${keyring_path}"
        if [[ "${keyring_path}" == "/usr/share/keyrings/debian-archive-keyring.gpg" ]] && command -v dpkg-query >/dev/null 2>&1; then
            local q
            q="$(dpkg-query -W -f='${Version}' debian-archive-keyring 2>/dev/null || true)"
            if [[ -n "${q}" ]]; then
                detail="${keyring_path} (dpkg=${q})"
            fi
        fi
        if [[ -f "${LOCK_FILE}" ]] && command -v python3 >/dev/null 2>&1 && command -v sha256sum >/dev/null 2>&1; then
            local expected_sha actual_sha
            expected_sha="$(python3 -c 'import json,sys; d=json.load(open(sys.argv[1], encoding="utf-8")).get("debian",{}); print(d.get("keyring_sha256") or "")' "${LOCK_FILE}" 2>/dev/null || true)"
            if [[ -n "${expected_sha}" ]]; then
                actual_sha="$(sha256sum -- "${keyring_path}" | cut -d' ' -f1)"
                if [[ "${actual_sha}" != "${expected_sha}" ]]; then
                    record_check "debian-archive-keyring" "true" "FAIL" "${detail} SHA-256 mismatch (expected=${expected_sha}, actual=${actual_sha})"
                    return
                fi
                detail="${detail} (sha256-verified)"
            fi
        fi
        record_check "debian-archive-keyring" "true" "PASS" "${detail}"
    else
        record_check "debian-archive-keyring" "true" "MISSING" "Missing ${keyring_path}"
    fi
}

check_e2fsprogs() {
    local ok=1
    local parts=()
    if command -v mke2fs >/dev/null 2>&1; then
        parts+=("mke2fs=$(command -v mke2fs)")
    else
        ok=0
        parts+=("mke2fs=MISSING")
    fi
    if command -v e2fsck >/dev/null 2>&1; then
        parts+=("e2fsck=$(command -v e2fsck)")
    else
        ok=0
        parts+=("e2fsck=MISSING")
    fi
    local joined
    joined="$(IFS=,; printf '%s' "${parts[*]}")"
    if (( ok == 1 )); then
        local ver
        ver="$(first_line "$(mke2fs -V 2>&1 || true)")"
        record_check "e2fsprogs" "true" "PASS" "${joined} | ${ver}"
    else
        record_check "e2fsprogs" "true" "MISSING" "${joined}"
    fi
}

check_privileges() {
    if (( EUID == 0 )); then
        record_check "privileges" "true" "PASS" "running as root (EUID=0)"
    elif command -v sudo >/dev/null 2>&1 && sudo -n true >/dev/null 2>&1; then
        record_check "privileges" "true" "PASS" "non-interactive sudo available"
    elif command -v mmdebstrap >/dev/null 2>&1 && command -v unshare >/dev/null 2>&1 && unshare -r true >/dev/null 2>&1; then
        record_check "privileges" "true" "PASS" "unprivileged user namespaces available for mmdebstrap"
    else
        record_check "privileges" "true" "FAIL" "Need EUID=0, passwordless sudo, or unprivileged userns (mmdebstrap + unshare -r)"
    fi
}

check_workspace() {
    local check_path="${WORKSPACE_DIR}"
    if [[ ! -d "${check_path}" ]]; then
        check_path="$(dirname "${check_path}")"
    fi
    if [[ ! -d "${check_path}" ]]; then
        WARNINGS+=("Workspace parent does not exist yet: ${WORKSPACE_DIR}")
        record_check "workspace_fs" "false" "WARN" "Not yet created: ${WORKSPACE_DIR}"
        return
    fi
    local fs_type="unknown"
    if command -v stat >/dev/null 2>&1; then
        fs_type="$(stat -f -c '%T' -- "${check_path}" 2>/dev/null || printf 'unknown')"
    fi
    local free_kb="unknown"
    if command -v df >/dev/null 2>&1; then
        free_kb="$(df -Pk -- "${check_path}" 2>/dev/null | awk 'NR==2 {print $4}' || printf 'unknown')"
    fi
    case "${fs_type}" in
        ntfs|fuseblk|cifs|smb2|9p|v9fs|drvfs)
            WARNINGS+=("Workspace '${check_path}' uses non-native filesystem '${fs_type}'; prefer ext4/tmpfs.")
            record_check "workspace_fs" "false" "WARN" "fs=${fs_type}, free_kib=${free_kb}"
            ;;
        *)
            record_check "workspace_fs" "false" "PASS" "fs=${fs_type}, free_kib=${free_kb}"
            ;;
    esac
}

check_source_lock() {
    if [[ ! -f "${LOCK_FILE}" ]]; then
        if (( REQUIRE_LOCK == 1 )); then
            record_check "sources_lock" "true" "MISSING" "Missing ${LOCK_FILE}"
        else
            record_check "sources_lock" "false" "WARN" "Missing ${LOCK_FILE}"
        fi
        return
    fi
    local out=""
    if out="$(cb_require_verified_source_lock "${LOCK_FILE}" 2>&1)"; then
        record_check "sources_lock" "$([[ ${REQUIRE_LOCK} -eq 1 ]] && printf 'true' || printf 'false')" "PASS" "${LOCK_FILE}: ${out}"
    else
        local req_flag="false"
        if (( REQUIRE_LOCK == 1 )); then
            req_flag="true"
        fi
        record_check "sources_lock" "${req_flag}" "FAIL" "${LOCK_FILE}: $(first_line "${out}")"
    fi
}

check_os_linux
check_bash_version
check_tool "curl" "curl" "true" "--version"
check_tool "tar" "tar" "true" "--version"
check_tool "sha256sum" "sha256sum" "true" "--version"
check_e2fsprogs
check_tool "file" "file" "true" "--version"
check_tool "qemu-system-x86_64" "qemu-system-x86_64" "true" "--version"
check_python3_version
check_bootstrap_tool
check_debian_keyring
check_tool "apt-get" "apt-get" "true" "--version"
check_tool "dpkg" "dpkg" "true" "--version"
check_tool "dpkg-query" "dpkg-query" "true" "--version"
check_tool "mount" "mount" "true" "--version"
check_tool "umount" "umount" "true" "--version"
check_tool "mountpoint" "mountpoint" "true" "--version"
check_tool "chroot" "chroot" "true" "--version"
check_tool "realpath" "realpath" "true" "--version"
check_tool "truncate" "truncate" "true" "--version"
check_tool "mktemp" "mktemp" "true" "--version"
check_tool "cut" "cut" "true" "--version"
check_tool "du" "du" "true" "--version"
check_tool "find" "find" "true" "--version"
check_tool "awk" "awk" "true" "--version"
check_tool "ln" "ln" "true" "--version"
check_tool "cp" "cp" "true" "--version"
check_tool "chmod" "chmod" "true" "--version"
check_tool "chown" "chown" "true" "--version"
check_tool "git" "git" "true" "--version"
check_privileges

# Optional tools useful for verification, linting, and Rust builds.
check_tool "shellcheck" "shellcheck" "false" "--version"
check_tool "timeout" "timeout" "false" "--version"
check_tool "gpg" "gpg" "false" "--version"
check_tool "gpgv" "gpgv" "false" "--version"
check_tool "sqv" "sqv" "false" "--version"
check_tool "qemu-img" "qemu-img" "false" "--version"
check_tool "findmnt" "findmnt" "false" "--version"
check_tool "rustc" "rustc" "false" "--version"
check_tool "cargo" "cargo" "false" "--version"

check_workspace
check_source_lock

READY=0
if [[ ${#REQUIRED_FAILURES[@]} -eq 0 ]]; then
    READY=1
fi

if (( JSON_MODE == 1 )); then
    if command -v python3 >/dev/null 2>&1; then
        python3 - "${READY}" "${WORKSPACE_DIR}" "${LOCK_FILE}" "${CHECKS_LINES[@]}" <<'PY'
import datetime
import json
import sys

ready = sys.argv[1] == "1"
workspace = sys.argv[2]
lock_file = sys.argv[3]
checks = []
missing_required = []
for row in sys.argv[4:]:
    name, required, status, detail = row.split("|", 3)
    req_bool = required == "true"
    checks.append({
        "name": name,
        "required": req_bool,
        "status": status,
        "detail": detail,
    })
    if req_bool and status != "PASS":
        missing_required.append(name)

report = {
    "schema_version": 1,
    "timestamp_utc": datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
    "ready": ready,
    "marker": "CYBERDECK_BUILDER_READY" if ready else None,
    "workspace": workspace,
    "lock_file": lock_file,
    "missing_required": missing_required,
    "checks": checks,
}
print(json.dumps(report, indent=2))
PY
    else
        # Fallback if python3 is absent (ready is guaranteed 0 in that case).
        printf '{"schema_version":1,"ready":false,"marker":null,"error":"python3 missing"}\n'
    fi
else
    printf 'CyberDeck OS Linux Builder Doctor\n'
    printf 'Timestamp (UTC): %s\n' "$(cb_timestamp_utc)"
    printf 'Workspace:       %s\n' "${WORKSPACE_DIR}"
    printf 'Lock file:       %s\n\n' "${LOCK_FILE}"
    for row in "${CHECKS_LINES[@]}"; do
        IFS='|' read -r name required status detail <<< "${row}"
        req_tag="opt"
        if [[ "${required}" == "true" ]]; then
            req_tag="req"
        fi
        printf '  [%-7s] (%s) %-24s %s\n' "${status}" "${req_tag}" "${name}" "${detail}"
    done
    if [[ ${#WARNINGS[@]} -gt 0 ]]; then
        printf '\nWarnings:\n'
        for w in "${WARNINGS[@]}"; do
            printf '  - %s\n' "${w}"
        done
    fi
    printf '\n'
    if (( READY == 1 )); then
        printf 'CYBERDECK_BUILDER_READY\n'
    else
        failed_joined="$(IFS=,; printf '%s' "${REQUIRED_FAILURES[*]}")"
        printf 'Builder NOT ready. Failing required check(s): %s\n' "${failed_joined}" >&2
    fi
fi

if (( READY == 1 )); then
    exit 0
fi
exit 2
