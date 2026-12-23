#!/bin/sh
# CyberDeck OS restricted graphical first-boot session launcher (runs as cyberdeck-setup).
# Launches Cage + cyberdeck-firstboot with software rendering (zero GPU requirement).
# If graphics initialization fails, prints clear diagnostics to tty1 rather than a black screen.
set -eu

export WLR_RENDERER="${WLR_RENDERER:-pixman}"
export WLR_BACKENDS="${WLR_BACKENDS:-drm,libinput}"
export SLINT_BACKEND="${SLINT_BACKEND:-winit-software}"
export XDG_SESSION_TYPE="wayland"
export XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run/cyberdeck-setup-xdg}"
export CYBERDECK_PROVISION_SOCK="${CYBERDECK_PROVISION_SOCK:-/run/cyberdeck-provision/setup.sock}"

if [ "$(id -u)" -eq 0 ]; then
    printf 'cyberdeck-firstboot-launch: refusing to run graphical setup as root.\n' >&2
    exit 1
fi

mkdir -p "${XDG_RUNTIME_DIR}"
chmod 0700 "${XDG_RUNTIME_DIR}"

if [ -f /var/lib/cyberdeck/password-initialized ]; then
    exit 0
fi

# Check DRM node availability early so failure messages are immediately readable.
if ! ls /dev/dri/card* >/dev/null 2>&1; then
    printf '\n[CyberDeck First-Boot ERROR] No DRM display device found in /dev/dri/card*.\n' >&2
    printf 'Check kernel MSM DRM/DSI initialization or use USB fallback provisioning.\n' >&2
    exit 2
fi

if ! command -v cage >/dev/null 2>&1 || [ ! -x /usr/bin/cyberdeck-firstboot ]; then
    printf '\n[CyberDeck First-Boot ERROR] Missing cage or /usr/bin/cyberdeck-firstboot.\n' >&2
    exit 3
fi

LOG_FILE="${XDG_RUNTIME_DIR}/firstboot.log"
set +e
cage -s -- /usr/bin/cyberdeck-firstboot >"${LOG_FILE}" 2>&1
rc=$?
set -e

if [ "${rc}" -ne 0 ] && [ ! -f /var/lib/cyberdeck/password-initialized ]; then
    printf '\n[CyberDeck First-Boot ERROR] Wayland/Cage exited (rc=%d).\n' "${rc}" >&2
    printf 'DRM devices: %s\n' "$(ls /dev/dri 2>/dev/null || printf 'none')" >&2
    printf 'Input devices: %s\n' "$(ls /dev/input/event* 2>/dev/null || printf 'none')" >&2
    printf '--- Last log lines ---\n' >&2
    tail -n 20 "${LOG_FILE}" >&2 || true
    printf 'Recovery: reboot and use Send-TabletRootfs.ps1 -ProvisionUserPassword for USB fallback.\n' >&2
    sleep 10 || true
    exit "${rc}"
fi
exit 0
