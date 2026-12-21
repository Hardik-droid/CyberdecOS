# Auto-launch the CyberDeck OS Wayland/Cage/Slint shell ONLY for non-root
# local login on tty1 when booted in the desktop profile.
# Recovery console remains available via Ctrl+Alt+F2 (tty2), the console
# edition bundle, or booting with kernel parameter cyberdeck.mode=console.

case "$-" in
    *i*) ;;
    *) return 0 2>/dev/null || exit 0 ;;
esac

if [ "$(id -u)" -eq 0 ]; then
    return 0 2>/dev/null || exit 0
fi

if [ -n "${WAYLAND_DISPLAY:-}" ] || [ -n "${DISPLAY:-}" ]; then
    return 0 2>/dev/null || exit 0
fi

if [ "${XDG_VTNR:-}" != "1" ]; then
    return 0 2>/dev/null || exit 0
fi

if [ ! -r /etc/cyberdeck-build ] || ! grep -q '^PROFILE=desktop$' /etc/cyberdeck-build 2>/dev/null; then
    return 0 2>/dev/null || exit 0
fi

if grep -qE '(^|[[:space:]])cyberdeck\.mode=console([[:space:]]|$)|(^|[[:space:]])cyberdeck\.smoke=1([[:space:]]|$)' /proc/cmdline 2>/dev/null; then
    return 0 2>/dev/null || exit 0
fi

if [ -x /usr/local/bin/cyberdeck-session ]; then
    /usr/local/bin/cyberdeck-session
fi
