#!/bin/sh
# CyberDeck OS Phase 15 Labwc Session Launcher
# Reuses Phase 14 unprivileged user/seat model and software renderer fallback.
set -eu

if [ "$(id -u)" -eq 0 ]; then
    echo "cyberdeck-labwc-session: refusing to run desktop as root" >&2
    exit 1
fi

export XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"
if [ ! -d "$XDG_RUNTIME_DIR" ] || [ ! -w "$XDG_RUNTIME_DIR" ] || [ ! -O "$XDG_RUNTIME_DIR" ]; then
    echo "cyberdeck-labwc-session: no owned writable PAM/logind runtime directory" >&2
    exit 1
fi
# Use the logged-in user's session bus; no root, no shared authentication bypass.
if [ -z "${DBUS_SESSION_BUS_ADDRESS:-}" ] && [ -S "$XDG_RUNTIME_DIR/bus" ]; then
    export DBUS_SESSION_BUS_ADDRESS="unix:path=$XDG_RUNTIME_DIR/bus"
fi
if command -v systemctl >/dev/null 2>&1 && systemctl --user status >/dev/null 2>&1; then
    systemctl --user start pipewire.socket pipewire.service wireplumber.service || echo "User media services unavailable; continuing" >&2
fi
export XDG_SESSION_TYPE="wayland"
export XDG_CURRENT_DESKTOP="CyberDeck:labwc"
export SLINT_BACKEND="${SLINT_BACKEND:-winit-software}"

# Default to reliable software renderer until Adreno 308 Freedreno is physically verified.
if [ -z "${WLR_RENDERER:-}" ]; then
    export WLR_RENDERER="pixman"
fi
export WLR_BACKENDS="${WLR_BACKENDS:-drm,libinput}"

if ! command -v labwc >/dev/null 2>&1; then
    echo "cyberdeck-labwc-session: labwc not installed; falling back to cyberdeck-session" >&2
    exec /usr/local/bin/cyberdeck-cage-session
fi

CFG_DIR="/etc/cyberdeck/labwc"
if [ -d "${CFG_DIR}" ]; then
    set -- labwc -C "${CFG_DIR}"
else
    set -- labwc
fi
if [ -z "${DBUS_SESSION_BUS_ADDRESS:-}" ] && command -v dbus-run-session >/dev/null 2>&1; then
    exec dbus-run-session -- "$@"
fi
exec "$@"
