#!/usr/bin/env bash
# CyberDeck OS guest-side boot smoke test (Phase 02/03).
# Executed only when kernel command line includes cyberdeck.smoke=1.
# Emits CYBERDECK_BOOT_OK:<build-id> ONLY after every check passes.
set -euo pipefail
IFS=$'\n\t'

METADATA_FILE="${CYBERDECK_BUILD_METADATA:-/etc/cyberdeck-build}"
OS_RELEASE_FILE="${CYBERDECK_OS_RELEASE:-/etc/os-release}"
SCRATCH_FILE=""

fail() {
    local reason="$1"
    printf 'CYBERDECK_BOOT_FAIL:%s \n' "${reason}"
    exit 1
}

cleanup() {
    if [[ -n "${SCRATCH_FILE}" && -e "${SCRATCH_FILE}" ]]; then
        rm -f -- "${SCRATCH_FILE}" || true
    fi
}
trap cleanup EXIT

# Safely read a KEY=VALUE field without sourcing/executing file contents.
read_kv() {
    local file="$1"
    local wanted="$2"
    local line key val
    [[ -r "${file}" ]] || return 1
    while IFS= read -r line || [[ -n "${line}" ]]; do
        line="${line%$'\r'}"
        [[ -z "${line}" || "${line}" == \#* ]] && continue
        [[ "${line}" == *=* ]] || continue
        key="${line%%=*}"
        val="${line#*=}"
        if [[ "${key}" == "${wanted}" ]]; then
            if [[ "${val}" == \"*\" && "${val}" == *\" && ${#val} -ge 2 ]]; then
                val="${val:1:${#val}-2}"
            elif [[ "${val}" == \'*\' && "${val}" == *\' && ${#val} -ge 2 ]]; then
                val="${val:1:${#val}-2}"
            fi
            printf '%s' "${val}"
            return 0
        fi
    done < "${file}"
    return 1
}

# 1. Verify build metadata and BUILD_ID format (no placeholders).
[[ -r "${METADATA_FILE}" ]] || fail "missing_metadata_file"
BUILD_ID="$(read_kv "${METADATA_FILE}" "BUILD_ID")" || fail "missing_build_id"
TARGET="$(read_kv "${METADATA_FILE}" "TARGET")" || fail "missing_target"
EXPECTED_ARCH="$(read_kv "${METADATA_FILE}" "DEBIAN_ARCH")" || fail "missing_debian_arch"
EXPECTED_KVER="$(read_kv "${METADATA_FILE}" "KERNEL_VERSION" || true)"

if [[ ! "${BUILD_ID}" =~ ^[A-Za-z0-9._-]+$ ]]; then
    fail "invalid_build_id_format"
fi
upper_build_id="${BUILD_ID^^}"
for bad in PENDING UNVERIFIED TODO CHANGEME PLACEHOLDER; do
    if [[ "${upper_build_id}" == *"${bad}"* ]]; then
        fail "placeholder_build_id"
    fi
done

# 2. Verify PID 1 is systemd.
[[ -r /proc/1/comm ]] || fail "proc_1_comm_unreadable"
pid1_comm="$(< /proc/1/comm)"
pid1_comm="${pid1_comm//$'\r'/}"
[[ "${pid1_comm}" == "systemd" ]] || fail "pid1_not_systemd_${pid1_comm}"

# 3. Verify /proc and /sys are mounted.
mountpoint -q /proc || fail "proc_not_mounted"
[[ -r /proc/self/stat ]] || fail "proc_stat_unreadable"
mountpoint -q /sys || fail "sys_not_mounted"
[[ -d /sys/kernel ]] || fail "sys_kernel_missing"

# 4. Verify D-Bus system service and socket.
systemctl is-active --quiet dbus.service || fail "dbus_not_active"
[[ -S /run/dbus/system_bus_socket ]] || fail "dbus_socket_missing"

# 5. Verify udev service and runtime directory.
systemctl is-active --quiet systemd-udevd.service || fail "udevd_not_active"
[[ -d /run/udev ]] || fail "udev_runtime_missing"

# 6. Verify Debian 13 (trixie) identity in /etc/os-release.
[[ -r "${OS_RELEASE_FILE}" ]] || fail "os_release_missing"
os_id="$(read_kv "${OS_RELEASE_FILE}" "ID")" || fail "os_id_missing"
os_ver="$(read_kv "${OS_RELEASE_FILE}" "VERSION_ID")" || fail "os_version_id_missing"
os_code="$(read_kv "${OS_RELEASE_FILE}" "VERSION_CODENAME")" || fail "os_codename_missing"
[[ "${os_id}" == "debian" ]] || fail "unexpected_os_id_${os_id}"
[[ "${os_ver}" == "13" ]] || fail "unexpected_os_version_${os_ver}"
[[ "${os_code}" == "trixie" ]] || fail "unexpected_os_codename_${os_code}"

# 7. Verify dpkg architecture matches metadata.
dpkg_arch="$(dpkg --print-architecture)"
[[ "${dpkg_arch}" == "${EXPECTED_ARCH}" ]] || fail "dpkg_arch_mismatch_${dpkg_arch}"

# 8. Verify kernel release is non-empty and matches build metadata when provided.
kver="$(uname -r)"
[[ -n "${kver}" ]] || fail "empty_kernel_release"
if [[ -n "${EXPECTED_KVER}" && "${kver}" != "${EXPECTED_KVER}" ]]; then
    fail "kernel_version_mismatch_${kver}"
fi

# 9. Verify root mount filesystem (and expected virtio device for virtual-x86_64).
root_info="$(findmnt -n -o SOURCE,FSTYPE /)" || fail "findmnt_root_failed"
root_src="${root_info%% *}"
root_fstype="${root_info##* }"
[[ "${root_fstype}" == "ext4" ]] || fail "unexpected_root_fstype_${root_fstype}"
if [[ "${TARGET}" == "virtual-x86_64" && "${root_src}" != "/dev/vda" ]]; then
    fail "unexpected_root_source_${root_src}"
fi

# 10. Verify /run is writable and /tmp scratch file round-trips cleanly.
[[ -d /run && -w /run ]] || fail "run_not_writable"
SCRATCH_FILE="$(mktemp /tmp/cyberdeck-smoke.XXXXXX)" || fail "tmp_mktemp_failed"
printf 'ok\n' > "${SCRATCH_FILE}" || fail "tmp_write_failed"
readback="$(< "${SCRATCH_FILE}")"
[[ "${readback}" == "ok" ]] || fail "tmp_readback_mismatch"

# All checks passed.
printf 'CYBERDECK_BOOT_OK:%s \n' "${BUILD_ID}"
