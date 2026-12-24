#!/bin/sh
# CyberDeck OS Phase 14C.2 bounded, scrubbed diagnostic snapshot collector.
# Writes strictly to volatile tmpfs (/run/cyberdeck-diag/latest.txt, capped <= 256 KiB).
# NEVER writes to internal eMMC, NEVER logs passwords, hashes, or private keys.
set -eu

OUT_DIR="/run/cyberdeck-diag"
OUT_FILE="${OUT_DIR}/latest.txt"
TMP_FILE="${OUT_DIR}/latest.tmp"
MAX_BYTES=262144

mkdir -p "${OUT_DIR}"
chmod 0750 "${OUT_DIR}"

{
    echo "=== CYBERDECK DIAGNOSTIC SNAPSHOT ==="
    echo "timestamp_utc=$(date -u '+%Y-%m-%dT%H:%M:%SZ' 2>/dev/null || echo unknown)"
    [ -r /run/cyberdeck-ramboot-info ] && cat /run/cyberdeck-ramboot-info
    echo "=== UPTIME & UNAME ==="
    uptime 2>/dev/null || true
    uname -a 2>/dev/null || true
    echo "=== MEMORY ==="
    free -m 2>/dev/null || true
    grep -E '^(MemTotal|MemFree|MemAvailable|Cached|SwapTotal):' /proc/meminfo 2>/dev/null || true
    echo "=== THERMAL ==="
    for z in /sys/class/thermal/thermal_zone*; do
        [ -d "${z}" ] || continue
        printf '%s type=%s temp=%s\n' "${z##*/}" \
            "$(cat "${z}/type" 2>/dev/null || echo unknown)" \
            "$(cat "${z}/temp" 2>/dev/null || echo unknown)"
    done
    echo "=== POWER / BATTERY ==="
    for ps in /sys/class/power_supply/*; do
        [ -d "${ps}" ] || continue
        printf '%s status=%s capacity=%s\n' "${ps##*/}" \
            "$(cat "${ps}/status" 2>/dev/null || echo unknown)" \
            "$(cat "${ps}/capacity" 2>/dev/null || echo unknown)"
    done
    echo "=== DRM / GPU / BACKLIGHT ==="
    ls -la /dev/dri 2>/dev/null || echo "no /dev/dri"
    for bl in /sys/class/backlight/*; do
        [ -d "${bl}" ] || continue
        printf '%s brightness=%s/%s\n' "${bl##*/}" \
            "$(cat "${bl}/brightness" 2>/dev/null || echo ?)" \
            "$(cat "${bl}/max_brightness" 2>/dev/null || echo ?)"
    done
    echo "=== TOUCH / INPUT ==="
    ls -la /dev/input/event* 2>/dev/null || echo "no /dev/input/event*"
    grep -E '^[INH]:' /proc/bus/input/devices 2>/dev/null | head -n 40 || true
    echo "=== USB GADGET ==="
    for u in /sys/class/udc/*; do
        [ -d "${u}" ] || continue
        printf 'udc=%s state=%s\n' "${u##*/}" "$(cat "${u}/state" 2>/dev/null || echo unknown)"
    done
    echo "=== NETWORK ==="
    ip -brief addr 2>/dev/null || true
    echo "=== SYSTEMD FAILED UNITS ==="
    systemctl --failed --no-pager 2>/dev/null || true
    echo "=== TOP PROCESSES ==="
    ps -eo pid,comm,%cpu,%mem --sort=-%mem 2>/dev/null | head -n 15 || true
    echo "=== JOURNAL (LAST 40) ==="
    journalctl -n 40 --no-pager 2>/dev/null || true
    echo "=== DMESG (LAST 40) ==="
    dmesg 2>/dev/null | tail -n 40 || true
    echo "=== PSTORE CRASH LOGS (LAST 60) ==="
    if [ -d /sys/fs/pstore ]; then
        for pf in /sys/fs/pstore/*; do
            [ -r "${pf}" ] || continue
            echo "--- ${pf##*/} ---"
            tail -n 60 "${pf}" 2>/dev/null || true
        done
    else
        echo "pstore not mounted"
    fi
    echo "=== SESSION LOG (LAST 25) ==="
    tail -n 25 /home/cyber/.local/state/cyberdeck/session.log 2>/dev/null || true
} | tail -c "${MAX_BYTES}" > "${TMP_FILE}"

# Redact any accidental credential/key/token strings before publishing.
sed -i -E 's/(password|passwd|secret|dev\.key|dev_key|token|hash)=([^ ]+)/\1=[REDACTED]/Ig' "${TMP_FILE}" 2>/dev/null || true
mv -f "${TMP_FILE}" "${OUT_FILE}"
chmod 0640 "${OUT_FILE}"
echo "DIAG_SNAPSHOT_WRITTEN=${OUT_FILE} bytes=$(wc -c < "${OUT_FILE}")"
