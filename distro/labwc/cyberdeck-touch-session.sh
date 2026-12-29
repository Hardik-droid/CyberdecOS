#!/bin/sh
# Unprivileged default session dispatch for the matched RAM-rootfs.
set -eu
[ "$(id -u)" -ne 0 ] || { echo "Refusing root desktop" >&2; exit 1; }
if command -v labwc >/dev/null 2>&1 && command -v cyberdeck-desktop >/dev/null 2>&1; then
    exec /usr/local/bin/cyberdeck-labwc-session
fi
exec /usr/local/bin/cyberdeck-cage-session
