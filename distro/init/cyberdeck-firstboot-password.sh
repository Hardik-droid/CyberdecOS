#!/usr/bin/env bash
# CyberDeck OS interactive first-boot password setup for non-root user 'cyber'.
# Runs on tty1 before getty@tty1.service ONLY when:
#   - not booted with cyberdeck.smoke=1
#   - /var/lib/cyberdeck/password-initialized does not exist
#   - account 'cyber' is still locked (no password set)
# Never embeds, accepts, echoes, or logs any plaintext password.
set -euo pipefail

STATE_DIR="/var/lib/cyberdeck"
MARKER_FILE="${STATE_DIR}/password-initialized"
TARGET_USER="cyber"

if [[ -f "${MARKER_FILE}" ]]; then
    exit 0
fi

# Verify target account exists and inspect lock status via passwd -S.
if ! id "${TARGET_USER}" >/dev/null 2>&1; then
    printf 'CyberDeck OS first-boot setup: account %s missing.\n' "${TARGET_USER}" >&2
    exit 0
fi

STATUS_LINE="$(passwd -S "${TARGET_USER}" 2>/dev/null || true)"
STATUS_CODE="$(printf '%s\n' "${STATUS_LINE}" | awk '{print $2}')"

if [[ "${STATUS_CODE}" == "P" ]]; then
    # Password already configured (e.g. by a prior user action); record marker.
    mkdir -p -- "${STATE_DIR}"
    chmod 0755 "${STATE_DIR}"
    : > "${MARKER_FILE}"
    chmod 0644 "${MARKER_FILE}"
    exit 0
fi

clear 2>/dev/null || true
printf '\n'
printf '============================================================\n'
printf '  CyberDeck OS — First-Boot Account Setup\n'
printf '============================================================\n'
printf '\n'
printf 'No default password is included in this image.\n'
printf 'Choose a local password for account '\''%s'\'' to unlock login.\n' "${TARGET_USER}"
printf '(Typing is hidden. Password is stored only in /etc/shadow.)\n'
printf '\n'

ATTEMPTS=0
MAX_ATTEMPTS=5
while (( ATTEMPTS < MAX_ATTEMPTS )); do
    ATTEMPTS=$((ATTEMPTS + 1))
    if passwd "${TARGET_USER}"; then
        AFTER_LINE="$(passwd -S "${TARGET_USER}" 2>/dev/null || true)"
        AFTER_CODE="$(printf '%s\n' "${AFTER_LINE}" | awk '{print $2}')"
        if [[ "${AFTER_CODE}" == "P" ]]; then
            mkdir -p -- "${STATE_DIR}"
            chmod 0755 "${STATE_DIR}"
            : > "${MARKER_FILE}"
            chmod 0644 "${MARKER_FILE}"
            printf '\nAccount '\''%s'\'' unlocked. Continuing to login prompt...\n\n' "${TARGET_USER}"
            exit 0
        fi
    fi
    if (( ATTEMPTS < MAX_ATTEMPTS )); then
        printf '\nPassword setup did not complete (attempt %d/%d). Please try again.\n\n' "${ATTEMPTS}" "${MAX_ATTEMPTS}"
    fi
done

printf '\nAccount '\''%s'\'' remains locked after %d attempts.\n' "${TARGET_USER}" "${MAX_ATTEMPTS}" >&2
printf 'Reboot or press Ctrl+Alt+F2 to retry; no default password was set.\n\n' >&2
exit 1
