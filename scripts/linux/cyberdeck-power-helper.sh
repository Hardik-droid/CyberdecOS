#!/bin/sh
# CyberDeck OS Phase 14G safe brightness, thermal, battery, and CPU profile helper.
# Read-only by default; brightness clamped >= 5% so the display can never be blacked out.
# Zero unsafe voltage, overclock, or thermal-limit modifications.
set -eu

CMD="${1:-status}"

show_status() {
    echo "=== BACKLIGHT ==="
    for bl in /sys/class/backlight/*; do
        [ -d "${bl}" ] || continue
        printf '%s cur=%s max=%s\n' "${bl##*/}" \
            "$(cat "${bl}/brightness" 2>/dev/null || echo ?)" \
            "$(cat "${bl}/max_brightness" 2>/dev/null || echo ?)"
    done
    echo "=== BATTERY ==="
    for ps in /sys/class/power_supply/*; do
        [ -d "${ps}" ] || continue
        printf '%s status=%s capacity=%s\n' "${ps##*/}" \
            "$(cat "${ps}/status" 2>/dev/null || echo unknown)" \
            "$(cat "${ps}/capacity" 2>/dev/null || echo unknown)"
    done
    echo "=== THERMAL ==="
    for z in /sys/class/thermal/thermal_zone*; do
        [ -d "${z}" ] || continue
        printf '%s type=%s temp_mc=%s\n' "${z##*/}" \
            "$(cat "${z}/type" 2>/dev/null || echo unknown)" \
            "$(cat "${z}/temp" 2>/dev/null || echo unknown)"
    done
    echo "=== CPUFREQ ==="
    for g in /sys/devices/system/cpu/cpu0/cpufreq/scaling_governor /sys/devices/system/cpu/cpu0/cpufreq/scaling_available_governors; do
        [ -r "${g}" ] && printf '%s=%s\n' "${g##*/}" "$(cat "${g}")"
    done
    echo "=== ZRAM ==="
    grep '^/dev/zram' /proc/swaps 2>/dev/null || echo "zram=inactive"
}

set_brightness_pct() {
    pct="$1"
    case "${pct}" in ''|*[!0-9]*) echo "Invalid percent" >&2; exit 2 ;; esac
    [ "${pct}" -lt 5 ] && pct=5
    [ "${pct}" -gt 100 ] && pct=100
    for bl in /sys/class/backlight/*; do
        [ -d "${bl}" ] && [ -w "${bl}/brightness" ] || continue
        max_b="$(cat "${bl}/max_brightness" 2>/dev/null || echo 0)"
        [ "${max_b}" -gt 0 ] || continue
        target=$(( (max_b * pct) / 100 ))
        [ "${target}" -lt 1 ] && target=1
        printf '%s\n' "${target}" > "${bl}/brightness"
        echo "BRIGHTNESS_SET=${bl##*/} pct=${pct} raw=${target}/${max_b}"
        return 0
    done
    echo "No writable backlight device found." >&2
    exit 1
}

set_profile() {
    prof="$1"
    case "${prof}" in
        powersave)   gov="powersave" ;;
        balanced)    gov="schedutil" ;;
        performance) gov="performance" ;;
        *) echo "Usage: set-profile powersave|balanced|performance" >&2; exit 2 ;;
    esac
    avail="$(cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_available_governors 2>/dev/null || echo '')"
    if ! printf '%s' "${avail}" | grep -qw "${gov}"; then
        if [ "${gov}" = "schedutil" ] && printf '%s' "${avail}" | grep -qw "ondemand"; then
            gov="ondemand"
        else
            echo "Governor '${gov}' unavailable (available: ${avail})." >&2
            exit 1
        fi
    fi
    for gf in /sys/devices/system/cpu/cpu*/cpufreq/scaling_governor; do
        [ -w "${gf}" ] && printf '%s\n' "${gov}" > "${gf}"
    done
    echo "POWER_PROFILE=${prof} governor=${gov}"
}

case "${CMD}" in
    status) show_status ;;
    set-brightness) set_brightness_pct "${2:-50}" ;;
    set-profile) set_profile "${2:-balanced}" ;;
    *) echo "Usage: $0 status | set-brightness <5..100> | set-profile <powersave|balanced|performance>" >&2; exit 2 ;;
esac
