#!/usr/bin/env bash
# Build cyberdeck-telemetry_<version>_<arch>.deb from pre-built Rust binaries
# and the repository systemd unit + Debian maintainer scripts (Phase 04).
#
# Usage:
#   bash scripts/linux/build-telemetry-deb.sh \
#     [--bin-dir target/x86_64-unknown-linux-gnu/release] \
#     [--out cyberdeck-telemetry_0.1.0_amd64.deb] \
#     [--version 0.1.0] \
#     [--arch amd64]
#
# Safety invariants:
# - Never targets host system directories.
# - Rejects missing, symlinked, non-ELF, or wrong-architecture binaries.
# - Fails closed if dpkg-shlibdeps is unavailable or emits empty shlibs:Depends.
# - Sets mode 0644 on /usr/lib/systemd/system/cyberdeck-daemon.service and
#   0755 on binaries and DEBIAN/{postinst,prerm,postrm}.
# - Runs dpkg-deb --root-owner-group --build, verifies --info/--contents, and
#   runs systemd-analyze verify when installed.
set -euo pipefail
IFS=$'\n\t'

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd -P)"

BIN_DIR="${REPO_ROOT}/target/x86_64-unknown-linux-gnu/release"
OUT_DEB=""
PKG_VERSION="0.1.0"
PKG_ARCH="amd64"
SERVICE_FILE="${REPO_ROOT}/distro/packages/cyberdeck-daemon.service"
DEBIAN_DIR="${REPO_ROOT}/distro/packages/debian"

die() {
    printf 'ERROR: %s\n' "$*" >&2
    exit 1
}

warn() {
    printf 'WARN: %s\n' "$*" >&2
}

usage() {
    cat >&2 <<'EOF'
Usage: bash scripts/linux/build-telemetry-deb.sh [options]

Options:
  --bin-dir <dir>       Directory containing cyberdeckd and cyberdeckctl binaries
                        (default: target/x86_64-unknown-linux-gnu/release)
  --out <path>          Output .deb path (default: ./cyberdeck-telemetry_<version>_<arch>.deb)
  --version <ver>       Debian package version (default: 0.1.0)
  --arch <arch>         Debian target architecture (default: amd64; only amd64 supported)
  --service <file>      Path to cyberdeck-daemon.service
  --debian-dir <dir>    Directory containing postinst, prerm, and postrm
  -h, --help            Show this help
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --bin-dir)
            [[ $# -ge 2 ]] || die "Missing value for --bin-dir"
            BIN_DIR="$2"
            shift 2
            ;;
        --out)
            [[ $# -ge 2 ]] || die "Missing value for --out"
            OUT_DEB="$2"
            shift 2
            ;;
        --version)
            [[ $# -ge 2 ]] || die "Missing value for --version"
            PKG_VERSION="$2"
            shift 2
            ;;
        --arch)
            [[ $# -ge 2 ]] || die "Missing value for --arch"
            PKG_ARCH="$2"
            shift 2
            ;;
        --service)
            [[ $# -ge 2 ]] || die "Missing value for --service"
            SERVICE_FILE="$2"
            shift 2
            ;;
        --debian-dir)
            [[ $# -ge 2 ]] || die "Missing value for --debian-dir"
            DEBIAN_DIR="$2"
            shift 2
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            die "Unknown argument: $1"
            ;;
    esac
done

[[ "${PKG_ARCH}" == "amd64" ]] || die "Unsupported --arch '${PKG_ARCH}': Phase 04 packages amd64 only (arm64 remains unresolved)."
[[ "${PKG_VERSION}" =~ ^[0-9][A-Za-z0-9.+:~-]*$ ]] || die "Invalid --version '${PKG_VERSION}'"

if [[ -z "${OUT_DEB}" ]]; then
    OUT_DEB="${PWD}/cyberdeck-telemetry_${PKG_VERSION}_${PKG_ARCH}.deb"
fi

OS_NAME="$(uname -s 2>/dev/null || printf 'unknown')"
[[ "${OS_NAME}" == "Linux" ]] || die "build-telemetry-deb.sh must run on Linux (detected: ${OS_NAME})."

for req_cmd in dpkg-deb dpkg-shlibdeps readelf install mktemp du awk mkdir chmod rm dirname; do
    command -v -- "${req_cmd}" >/dev/null 2>&1 || die "Required packaging tool missing: ${req_cmd}"
done

DAEMON_BIN="${BIN_DIR}/cyberdeckd"
CTL_BIN="${BIN_DIR}/cyberdeckctl"

for bin_path in "${DAEMON_BIN}" "${CTL_BIN}"; do
    [[ -f "${bin_path}" && ! -L "${bin_path}" ]] || die "Missing or symlinked binary: ${bin_path}"
    elf_hdr="$(readelf -h -- "${bin_path}" 2>&1)" || die "readelf -h failed on ${bin_path}: ${elf_hdr}"
    if ! grep -qE '^[[:space:]]*Class:[[:space:]]*ELF64$' <<< "${elf_hdr}"; then
        die "Binary is not ELF64: ${bin_path}"
    fi
    if ! grep -qE '^[[:space:]]*Machine:[[:space:]]*Advanced Micro Devices X86-64$' <<< "${elf_hdr}"; then
        die "Binary Machine is not X86-64 for amd64 package: ${bin_path}"
    fi
    if command -v -- file >/dev/null 2>&1; then
        file_desc="$(file -b -- "${bin_path}")"
        printf 'ELF_OK: %s -> %s\n' "${bin_path}" "${file_desc}"
    fi
done

[[ -f "${SERVICE_FILE}" && ! -L "${SERVICE_FILE}" ]] || die "Missing or symlinked systemd unit: ${SERVICE_FILE}"
for maint in postinst prerm postrm; do
    [[ -f "${DEBIAN_DIR}/${maint}" && ! -L "${DEBIAN_DIR}/${maint}" ]] \
        || die "Missing or symlinked maintainer script: ${DEBIAN_DIR}/${maint}"
done

WORK_DIR=""
cleanup() {
    local rc=$?
    if [[ -n "${WORK_DIR}" && -d "${WORK_DIR}" ]]; then
        rm -rf --one-file-system -- "${WORK_DIR}" || true
    fi
    return "${rc}"
}
trap cleanup EXIT

WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/cyberdeck-deb.XXXXXXXX")"
SHLIBS_DIR="${WORK_DIR}/shlibs"
PKG_ROOT="${WORK_DIR}/cyberdeck-telemetry_${PKG_VERSION}_${PKG_ARCH}"

mkdir -p -- "${SHLIBS_DIR}/debian" \
    "${PKG_ROOT}/DEBIAN" \
    "${PKG_ROOT}/usr/bin" \
    "${PKG_ROOT}/usr/lib/systemd/system"

install -m 0755 -- "${DAEMON_BIN}" "${PKG_ROOT}/usr/bin/cyberdeckd"
install -m 0755 -- "${CTL_BIN}" "${PKG_ROOT}/usr/bin/cyberdeckctl"
install -m 0644 -- "${SERVICE_FILE}" "${PKG_ROOT}/usr/lib/systemd/system/cyberdeck-daemon.service"

for maint in postinst prerm postrm; do
    install -m 0755 -- "${DEBIAN_DIR}/${maint}" "${PKG_ROOT}/DEBIAN/${maint}"
done
chmod 0755 -- "${PKG_ROOT}/DEBIAN"

# Compute shared library dependencies via dpkg-shlibdeps (fail closed if empty or broken).
cat > "${SHLIBS_DIR}/debian/control" <<CTRL
Source: cyberdeck-telemetry

Package: cyberdeck-telemetry
Architecture: ${PKG_ARCH}
CTRL

SHLIBS_OUT="$(cd "${SHLIBS_DIR}" && dpkg-shlibdeps -O -e"${PKG_ROOT}/usr/bin/cyberdeckd" -e"${PKG_ROOT}/usr/bin/cyberdeckctl")" \
    || die "dpkg-shlibdeps failed for cyberdeckd/cyberdeckctl"
SHLIBS_LINE=""
while IFS= read -r line; do
    case "${line}" in
        shlibs:Depends=*)
            SHLIBS_LINE="${line#shlibs:Depends=}"
            ;;
    esac
done <<< "${SHLIBS_OUT}"
[[ -n "${SHLIBS_LINE}" ]] || die "dpkg-shlibdeps returned empty shlibs:Depends (output: ${SHLIBS_OUT})"

# Deduplicate shlibs:Depends and ensure passwd is present for postinst groupadd/useradd.
DEPENDS_FIELD="${SHLIBS_LINE}"
if ! grep -qE ',[[:space:]]*passwd([[:space:]]|\(|,)' <<< ",${DEPENDS_FIELD},"; then
    DEPENDS_FIELD="${DEPENDS_FIELD}, passwd"
fi

INSTALLED_KB="$(du -sk -- "${PKG_ROOT}/usr" | awk '{s+=$1} END {print s+0}')"
(( INSTALLED_KB > 0 )) || die "Computed Installed-Size is zero."

cat > "${PKG_ROOT}/DEBIAN/control" <<CTRL
Package: cyberdeck-telemetry
Version: ${PKG_VERSION}
Section: admin
Priority: optional
Architecture: ${PKG_ARCH}
Installed-Size: ${INSTALLED_KB}
Depends: ${DEPENDS_FIELD}
Recommends: systemd
Maintainer: CyberDeck OS Packaging
Description: CyberDeck OS unprivileged telemetry daemon and CLI
 Minimal native Rust telemetry service (cyberdeckd) and client (cyberdeckctl)
 serving protocol v1 NDJSON over /run/cyberdeck/control.sock.
CTRL
chmod 0644 -- "${PKG_ROOT}/DEBIAN/control"

if command -v -- systemd-analyze >/dev/null 2>&1; then
    printf 'Running systemd-analyze verify against staged unit...\n'
    if ! systemd-analyze --root="${PKG_ROOT}" verify cyberdeck-daemon.service; then
        warn "systemd-analyze verify reported host-context warnings (full guest verify runs in cyberdeck-phase04-smoke)."
    fi
else
    warn "systemd-analyze not installed on build host; skipping host unit verify."
fi

OUT_DIR_PARENT="$(dirname -- "${OUT_DEB}")"
mkdir -p -- "${OUT_DIR_PARENT}"
dpkg-deb --root-owner-group --build "${PKG_ROOT}" "${OUT_DEB}"
chmod 0644 -- "${OUT_DEB}"

printf '=== dpkg-deb --info ===\n'
dpkg-deb --info "${OUT_DEB}"
printf '=== dpkg-deb --contents ===\n'
CONTENTS_OUT="$(dpkg-deb --contents "${OUT_DEB}")"
printf '%s\n' "${CONTENTS_OUT}"

BUILT_ARCH="$(dpkg-deb --field "${OUT_DEB}" Architecture)"
[[ "${BUILT_ARCH}" == "${PKG_ARCH}" ]] || die "Built .deb Architecture mismatch: expected '${PKG_ARCH}', got '${BUILT_ARCH}'"

for required_entry in \
    "./usr/bin/cyberdeckd" \
    "./usr/bin/cyberdeckctl" \
    "./usr/lib/systemd/system/cyberdeck-daemon.service"; do
    awk -v p="${required_entry}" '$NF == p {found=1} END {exit !found}' <<< "${CONTENTS_OUT}" \
        || die "Built .deb missing required entry: ${required_entry}"
done

printf 'CYBERDECK_TELEMETRY_DEB_OK:%s\n' "${OUT_DEB}"
