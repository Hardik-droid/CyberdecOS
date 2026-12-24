#!/bin/sh
# CyberDeck OS Phase 15 Labwc Session Launcher
# Reuses Phase 14 unprivileged user/seat model and software renderer fallback.
set -eu

if [ "$(id -u)" -eq 0 ]; then
    echo "cyberdeck-labwc-session: refusing to run desktop as root" >&2
    exit 1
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
    exec /usr/local/bin/cyberdeck-session
fi

CFG_DIR="/etc/cyberdeck/labwc"
if [ -d "${CFG_DIR}" ]; then
    exec labwc -C "${CFG_DIR}"
fi
exec labwc
