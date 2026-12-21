#!/usr/bin/env bash
# CyberDeck OS cmdline-gated dev login configurator (non-root user 'cyber' only).
# Executed ONLY when kernel command line includes cyberdeck.dev_login=1 and
# /dev/disk/by-id/virtio-cddevauth is attached read-only.
#
# Security invariants:
# - Reads strictly the first 4096 bytes read-only (zero mounts, zero writes).
# - Accepts ONLY magic header CYBERDECK_DEV_AUTH_V1 and ONE hash line for 'cyber'.
# - Rejects root, extra lines, blank lines, embedded NULs, colons, CR injection,
#   and shell metacharacters.
# - Pipes line 2 directly into `chpasswd -e`; NEVER echoes or logs the hash.
set -euo pipefail
IFS=$'\n\t'
export LC_ALL=C

DEV_PATH="${CYBERDECK_DEV_AUTH_DEVICE:-/dev/disk/by-id/virtio-cddevauth}"
DEFAULT_DEV_PATH="/dev/disk/by-id/virtio-cddevauth"
STATE_DIR="${CYBERDECK_STATE_DIR:-/var/lib/cyberdeck}"
MARKER_FILE="${STATE_DIR}/password-initialized"

fail() {
    local reason="$1"
    printf 'CYBERDECK_DEV_LOGIN_FAIL:%s \n' "${reason}" >&2
    exit 1
}

if [[ "${DEV_PATH}" == "${DEFAULT_DEV_PATH}" ]]; then
    # udev may still be populating by-id when local-fs.target is reached.
    for ((attempt=0; attempt<100; attempt++)); do
        [[ -b "${DEV_PATH}" ]] && break
        sleep 0.1
    done
    [[ -b "${DEV_PATH}" ]] || fail "device_not_block"
    device="$(readlink -f -- "${DEV_PATH}")" || fail "device_unresolved"
    [[ "$(cat "/sys/class/block/${device##*/}/ro")" == 1 ]] || fail "device_writable"
else
    [[ -b "${DEV_PATH}" || -f "${DEV_PATH}" ]] || fail "device_invalid_type"
fi

cyber_uid="$(id -u cyber 2>/dev/null || true)"
if [[ ! "${cyber_uid}" =~ ^[0-9]+$ || "${cyber_uid}" -eq 0 ]]; then
    fail "invalid_cyber_account"
fi

command -v chpasswd >/dev/null 2>&1 || fail "chpasswd_missing"

# Replace NUL bytes with SOH (\001) so Bash never emits NUL warnings and embedded
# NUL bytes inside the payload are caught rather than silently collapsed.
# Append sentinel 'X' so command substitution preserves trailing newlines accurately.
raw_payload="$(dd if="${DEV_PATH}" bs=4096 count=1 status=none 2>/dev/null | LC_ALL=C tr '\000' '\001' && printf 'X')" \
    || fail "device_read_failed"
raw_payload="${raw_payload%X}"

# Strip trailing SOH (original NUL padding) only.
trimmed="${raw_payload%"${raw_payload##*[!$'\001']}"}"
unset raw_payload

if [[ -z "${trimmed}" ]]; then
    fail "empty_auth_payload"
fi

if [[ "${trimmed}" == *$'\001'* ]]; then
    fail "embedded_nul_rejected"
fi

if [[ "${trimmed}" == *$'\n\n'* ]]; then
    fail "blank_line_rejected"
fi

# Strip at most one trailing LF; any remaining trailing LF means an extra blank line.
trimmed="${trimmed%$'\n'}"
if [[ "${trimmed}" == *$'\n' ]]; then
    fail "trailing_blank_line_rejected"
fi

mapfile -t auth_lines <<< "${trimmed}"
unset trimmed

if [[ ${#auth_lines[@]} -ne 2 ]]; then
    fail "unexpected_line_count_${#auth_lines[@]}"
fi

line1="${auth_lines[0]%$'\r'}"
line2="${auth_lines[1]%$'\r'}"
unset auth_lines

if [[ "${line1}" != "CYBERDECK_DEV_AUTH_V1" ]]; then
    fail "invalid_magic_header"
fi

# Strictly require user 'cyber' with SHA-512 ($6$) or yescrypt ($y$) hash only.
# Match the host's SHA-512 crypt format and Debian's default yescrypt settings.
hash_re='^cyber:\$(6\$[A-Za-z0-9./]{1,16}\$[A-Za-z0-9./]{86}|y\$j9T\$[A-Za-z0-9./]{1,86}\$[A-Za-z0-9./]{43})$'
if [[ ! "${line2}" =~ ${hash_re} ]]; then
    unset line2
    fail "invalid_auth_entry"
fi

# Pipe directly to chpasswd -e without echoing or logging stdout/stderr containing input.
if ! printf '%s\n' "${line2}" | chpasswd -e >/dev/null 2>&1; then
    unset line2
    fail "chpasswd_failed"
fi
unset line2

mkdir -p -- "${STATE_DIR}"
chmod 0755 "${STATE_DIR}"
: > "${MARKER_FILE}"
chmod 0644 "${MARKER_FILE}"

printf 'CYBERDECK_DEV_LOGIN_CONFIGURED \n'
