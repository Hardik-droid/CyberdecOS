# shellcheck shell=sh
# Auto-launch the CyberDeck OS Wayland/Cage/Slint shell ONLY on an interactive
# non-root local login on /dev/tty1 in the desktop profile.
# Leaves ttyS0 and tty2-tty6 as plain recovery consoles.
# Bypass with kernel cmdline cyberdeck.console=1 or ~/.cyberdeck-no-gui.

case "$-" in
    *i*) ;;
    *) return 0 2>/dev/null || exit 0 ;;
esac

if [ ! -t 0 ] || [ ! -t 1 ]; then
    return 0 2>/dev/null || exit 0
fi

if [ "$(id -u)" -eq 0 ] || [ "$(id -un)" != cyber ]; then
    return 0 2>/dev/null || exit 0
fi

_cd_tty="$(tty 2>/dev/null || true)"
if [ "${_cd_tty}" != "/dev/tty1" ]; then
    unset _cd_tty
    return 0 2>/dev/null || exit 0
fi
unset _cd_tty

if [ -n "${WAYLAND_DISPLAY:-}" ] || [ -n "${DISPLAY:-}" ]; then
    return 0 2>/dev/null || exit 0
fi

if [ -e "${HOME}/.cyberdeck-no-gui" ]; then
    return 0 2>/dev/null || exit 0
fi

if [ ! -r /etc/cyberdeck-build ] || ! grep -q '^PROFILE=desktop$' /etc/cyberdeck-build 2>/dev/null; then
    return 0 2>/dev/null || exit 0
fi

if grep -qE '(^|[[:space:]])cyberdeck\.(console=1|mode=console|smoke=1|phase04_smoke=1|phase05_smoke=1)([[:space:]]|$)' /proc/cmdline 2>/dev/null; then
    return 0 2>/dev/null || exit 0
fi

if [ -x /usr/local/bin/cyberdeck-session ]; then
    /usr/local/bin/cyberdeck-session
fi
