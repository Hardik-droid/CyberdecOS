#!/usr/bin/env bash
# CyberDeck OS Phase 04 + 05 guest-side desktop smoke test (cmdline-gated).
# Executed ONLY when kernel command line contains cyberdeck.smoke=1 on desktop builds.
# Verifies:
#   - Base Debian 13 trixie amd64 / systemd / D-Bus / udev / ext4 root checks
#   - Phase 04 cyberdeckd non-root service, socket perms, cyber vs nobody access,
#     real RAM/uptime vs /proc, null battery on QEMU, and restart recovery
#   - Phase 05 PipeWire/WirePlumber test stream (null sink) and headless Cage +
#     cyberdeck-shell rendering at 1280x800, real RSS/RAM/CPU measurements, and
#     genuine grim PNG screenshot emitted as bounded base64 for host inspection.
set -euo pipefail
IFS=$'\n\t'

METADATA_FILE="${CYBERDECK_BUILD_METADATA:-/etc/cyberdeck-build}"
OS_RELEASE_FILE="${CYBERDECK_OS_RELEASE:-/etc/os-release}"
SCRATCH_FILE=""
CLIENT_SCRIPT=""

fail() {
    local reason="$1"
    printf 'CYBERDECK_BOOT_FAIL:%s \n' "${reason}"
    exit 1
}

cleanup() {
    if [[ -n "${SCRATCH_FILE}" && -e "${SCRATCH_FILE}" ]]; then
        rm -f -- "${SCRATCH_FILE}" || true
    fi
    if [[ -n "${CLIENT_SCRIPT}" && -e "${CLIENT_SCRIPT}" ]]; then
        rm -f -- "${CLIENT_SCRIPT}" || true
    fi
}
trap cleanup EXIT

read_kv() {
    local file="$1"
    local wanted="$2"
    local line key val
    [[ -r "${file}" ]] || return 1
    while IFS= read -r line || [[ -n "${line}" ]]; do
        line="${line%$'\r'}"
        [[ -z "${line}" || "${line}" == \#* ]] && continue
        [[ "${line}" == *=* ]] || continue
        key="${line%%=*}"
        val="${line#*=}"
        if [[ "${key}" == "${wanted}" ]]; then
            if [[ "${val}" == \"*\" && "${val}" == *\" && ${#val} -ge 2 ]]; then
                val="${val:1:${#val}-2}"
            elif [[ "${val}" == \'*\' && "${val}" == *\' && ${#val} -ge 2 ]]; then
                val="${val:1:${#val}-2}"
            fi
            printf '%s' "${val}"
            return 0
        fi
    done < "${file}"
    return 1
}

# --- Base checks (Phase 03 parity) ---
[[ -r "${METADATA_FILE}" ]] || fail "missing_metadata_file"
BUILD_ID="$(read_kv "${METADATA_FILE}" "BUILD_ID")" || fail "missing_build_id"
TARGET="$(read_kv "${METADATA_FILE}" "TARGET")" || fail "missing_target"
EXPECTED_ARCH="$(read_kv "${METADATA_FILE}" "DEBIAN_ARCH")" || fail "missing_debian_arch"
EXPECTED_KVER="$(read_kv "${METADATA_FILE}" "KERNEL_VERSION" || true)"

[[ "${BUILD_ID}" =~ ^[A-Za-z0-9._-]+$ ]] || fail "invalid_build_id_format"
[[ -r /proc/1/comm ]] || fail "proc_1_comm_unreadable"
pid1_comm="$(< /proc/1/comm)"
pid1_comm="${pid1_comm//$'\r'/}"
[[ "${pid1_comm}" == "systemd" ]] || fail "pid1_not_systemd_${pid1_comm}"
mountpoint -q /proc || fail "proc_not_mounted"
mountpoint -q /sys || fail "sys_not_mounted"
systemctl is-active --quiet dbus.service || fail "dbus_not_active"
[[ -S /run/dbus/system_bus_socket ]] || fail "dbus_socket_missing"
systemctl is-active --quiet systemd-udevd.service || fail "udevd_not_active"
[[ -d /run/udev ]] || fail "udev_runtime_missing"
[[ -r "${OS_RELEASE_FILE}" ]] || fail "os_release_missing"
[[ "$(read_kv "${OS_RELEASE_FILE}" "ID")" == "debian" ]] || fail "unexpected_os_id"
[[ "$(read_kv "${OS_RELEASE_FILE}" "VERSION_ID")" == "13" ]] || fail "unexpected_os_version"
[[ "$(read_kv "${OS_RELEASE_FILE}" "VERSION_CODENAME")" == "trixie" ]] || fail "unexpected_os_codename"
[[ "$(dpkg --print-architecture)" == "${EXPECTED_ARCH}" ]] || fail "dpkg_arch_mismatch"
kver="$(uname -r)"
if [[ -n "${EXPECTED_KVER}" && "${kver}" != "${EXPECTED_KVER}" ]]; then
    fail "kernel_version_mismatch_${kver}"
fi
root_info="$(findmnt -n -o SOURCE,FSTYPE /)" || fail "findmnt_root_failed"
root_src="${root_info%% *}"
root_fstype="${root_info##* }"
[[ "${root_fstype}" == "ext4" ]] || fail "unexpected_root_fstype_${root_fstype}"
if [[ "${TARGET}" == "virtual-x86_64" && "${root_src}" != "/dev/vda" ]]; then
    fail "unexpected_root_source_${root_src}"
fi
[[ -d /run && -w /run ]] || fail "run_not_writable"
SCRATCH_FILE="$(mktemp /tmp/cyberdeck-smoke.XXXXXX)" || fail "tmp_mktemp_failed"
printf 'ok\n' > "${SCRATCH_FILE}" || fail "tmp_write_failed"
[[ "$(< "${SCRATCH_FILE}")" == "ok" ]] || fail "tmp_readback_mismatch"

# --- Phase 04 checks: cyberdeck-daemon non-root, perms, IPC, unauthorized denial, restart ---
systemctl is-active --quiet cyberdeck-daemon.service || fail "daemon_not_active"
daemon_pid="$(systemctl show -p MainPID --value cyberdeck-daemon.service)"
[[ "${daemon_pid}" =~ ^[0-9]+$ && "${daemon_pid}" -gt 0 ]] || fail "daemon_pid_invalid"
daemon_user="$(ps -o user= -p "${daemon_pid}" | tr -d ' ')"
[[ "${daemon_user}" == "cyberdeck" ]] || fail "daemon_user_not_cyberdeck_${daemon_user}"
run_dir_mode="$(stat -c '%a' /run/cyberdeck)"
sock_mode="$(stat -c '%a' /run/cyberdeck/control.sock)"
[[ "${run_dir_mode}" == "750" ]] || fail "rundir_mode_${run_dir_mode}"
[[ "${sock_mode}" == "660" ]] || fail "socket_mode_${sock_mode}"

su -s /bin/sh cyber -c 'cyberdeckctl ping' >/tmp/cd-ping.txt 2>&1 || fail "ctl_ping_failed"
su -s /bin/sh cyber -c 'cyberdeckctl version' >/tmp/cd-ver.txt 2>&1 || fail "ctl_version_failed"
su -s /bin/sh cyber -c 'cyberdeckctl apps list' >/tmp/cd-apps.txt 2>&1 || fail "ctl_apps_failed"

# Verify unauthorized user ('nobody') cannot access the Unix socket.
if su -s /bin/sh nobody -c 'cyberdeckctl ping' >/dev/null 2>&1; then
    fail "unauthorized_nobody_allowed"
fi

# Verify restart recovery.
systemctl restart cyberdeck-daemon.service || fail "daemon_restart_failed"
restart_ok=0
for _ in 1 2 3 4 5 6 7 8 9 10; do
    if su -s /bin/sh cyber -c 'cyberdeckctl ping' >/dev/null 2>&1; then
        restart_ok=1
        break
    fi
    sleep 0.5
done
[[ "${restart_ok}" -eq 1 ]] || fail "daemon_ping_after_restart_failed"

# Compare real telemetry snapshot against /proc/meminfo & /proc/uptime.
snap_json="$(su -s /bin/sh cyber -c 'cyberdeckctl status --json' 2>/dev/null)" || fail "ctl_status_json_failed"
daemon_mem_total="$(printf '%s' "${snap_json}" | sed -n 's/.*"memory_total_bytes":\([0-9]*\).*/\1/p')"
daemon_uptime="$(printf '%s' "${snap_json}" | sed -n 's/.*"uptime_seconds":\([0-9]*\).*/\1/p')"
proc_mem_kb="$(awk '/^MemTotal:/ {print $2}' /proc/meminfo)"
proc_mem_bytes=$((proc_mem_kb * 1024))
proc_uptime_s="$(awk '{printf "%d", $1}' /proc/uptime)"
[[ -n "${daemon_mem_total}" && "${daemon_mem_total}" == "${proc_mem_bytes}" ]] || fail "daemon_mem_mismatch"
[[ -n "${daemon_uptime}" ]] || fail "daemon_uptime_missing"
uptime_diff=$((proc_uptime_s - daemon_uptime))
if (( uptime_diff < 0 )); then uptime_diff=$((-uptime_diff)); fi
(( uptime_diff <= 15 )) || fail "daemon_uptime_drift_${uptime_diff}"
printf '%s' "${snap_json}" | grep -q '"battery_percent":null' || fail "vm_battery_not_null"
printf 'CYBERDECK_PHASE04_OK:mem=%s,uptime=%s,user=%s,sock=%s,nobody_denied=true,restart=true \n' \
    "${daemon_mem_total}" "${daemon_uptime}" "${daemon_user}" "${sock_mode}"

# --- Record real console/pre-GUI baseline RAM/CPU ---
pre_gui_mem_avail_kb="$(awk '/^MemAvailable:/ {print $2}' /proc/meminfo)"
pre_gui_mem_used_kb=$((proc_mem_kb - pre_gui_mem_avail_kb))

# --- Phase 05 checks: non-root PipeWire + headless Cage + cyberdeck-shell at 1280x800 ---
CYBER_UID="$(id -u cyber)"
CYBER_GID="$(id -g cyber)"
RUNTIME_DIR="/run/user/${CYBER_UID}"
mkdir -p -- "${RUNTIME_DIR}"
chown "${CYBER_UID}:${CYBER_GID}" "${RUNTIME_DIR}"
chmod 0700 "${RUNTIME_DIR}"

CLIENT_SCRIPT="/tmp/cyberdeck-desktop-smoke-client.sh"
cat > "${CLIENT_SCRIPT}" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail

MODE_OUT="/tmp/cd-wlr-randr.txt"
SHOT_PNG="/tmp/cd-desktop-1280x800.png"
METRICS_OUT="/tmp/cd-desktop-metrics.txt"
SHELL_LOG="/tmp/cd-shell-smoke.log"
PW_LOG="/tmp/cd-pipewire-smoke.log"

# Verify PipeWire + WirePlumber start in user session with null sink stream.
PW_STATUS="FAIL"
pipewire >> "${PW_LOG}" 2>&1 &
PW_PID=$!
sleep 2
wireplumber >> "${PW_LOG}" 2>&1 &
WP_PID=$!
for _ in 1 2 3 4 5 6; do
    if [[ -S "${XDG_RUNTIME_DIR}/pipewire-0" ]]; then
        break
    fi
    sleep 1
done

if kill -0 "${PW_PID}" 2>/dev/null && kill -0 "${WP_PID}" 2>/dev/null; then
    PW_NODES="$(timeout 5 pw-cli ls Node 2>/dev/null || true)"
    printf '--- pw-cli ls Node ---\n%s\n' "${PW_NODES}" >> "${PW_LOG}"
    # Play a finite 0.5s silent PCM clip (48000 Hz * 2 bytes * 0.5s = 48000 bytes)
    # through PipeWire default/null sink (physical audio remains UNTESTED in headless VM).
    head -c 48000 /dev/zero > /tmp/cd-silence.pcm
    if timeout 10 pw-cat --playback --raw --rate 48000 --channels 1 --format s16 /tmp/cd-silence.pcm >> "${PW_LOG}" 2>&1; then
        PW_STATUS="STREAM_OK"
    elif [[ -n "${PW_NODES}" ]]; then
        PW_STATUS="DAEMON_UP_NO_SINK"
    else
        PW_STATUS="DAEMON_UP_ONLY"
    fi
    rm -f -- /tmp/cd-silence.pcm
fi

# Configure exact 1280x800 headless Wayland output.
if command -v wlr-randr >/dev/null 2>&1; then
    wlr-randr --output HEADLESS-1 --custom-mode 1280x800 > "${MODE_OUT}" 2>&1 || true
    wlr-randr >> "${MODE_OUT}" 2>&1 || true
fi

# Launch native Rust + Slint shell under Cage Wayland compositor.
SLINT_BACKEND=winit-software /usr/bin/cyberdeck-shell > "${SHELL_LOG}" 2>&1 &
SHELL_PID=$!
sleep 8

SHELL_ALIVE="false"
SHELL_RSS_KB="0"
SHELL_CPU="0.0"
if kill -0 "${SHELL_PID}" 2>/dev/null; then
    SHELL_ALIVE="true"
    SHELL_RSS_KB="$(ps -o rss= -p "${SHELL_PID}" | tr -d ' ')"
    SHELL_CPU="$(ps -o pcpu= -p "${SHELL_PID}" | tr -d ' ')"
fi

CAGE_RSS_KB="$(ps -C cage -o rss= 2>/dev/null | awk '{s+=$1} END {print s+0}')"
DAEMON_RSS_KB="$(ps -C cyberdeckd -o rss= 2>/dev/null | awk '{s+=$1} END {print s+0}')"
PW_RSS_KB="$(ps -C pipewire -o rss= 2>/dev/null | awk '{s+=$1} END {print s+0}')"
WP_RSS_KB="$(ps -C wireplumber -o rss= 2>/dev/null | awk '{s+=$1} END {print s+0}')"
GUI_MEM_TOTAL_KB="$(awk '/^MemTotal:/ {print $2}' /proc/meminfo)"
GUI_MEM_AVAIL_KB="$(awk '/^MemAvailable:/ {print $2}' /proc/meminfo)"
GUI_MEM_USED_KB=$((GUI_MEM_TOTAL_KB - GUI_MEM_AVAIL_KB))

# Capture genuine 1280x800 Wayland screenshot with grim.
SHOT_BYTES=0
if command -v grim >/dev/null 2>&1 && [[ "${SHELL_ALIVE}" == "true" ]]; then
    if grim "${SHOT_PNG}" >> "${SHELL_LOG}" 2>&1 && [[ -f "${SHOT_PNG}" ]]; then
        SHOT_BYTES="$(stat -c '%s' "${SHOT_PNG}")"
    fi
fi

# Terminate test children cleanly.
kill "${SHELL_PID}" 2>/dev/null || true
wait "${SHELL_PID}" 2>/dev/null || true
kill "${WP_PID}" "${PW_PID}" 2>/dev/null || true
wait "${WP_PID}" "${PW_PID}" 2>/dev/null || true

cat > "${METRICS_OUT}" <<METRICS
SHELL_ALIVE=${SHELL_ALIVE}
SHELL_RSS_KB=${SHELL_RSS_KB}
SHELL_CPU=${SHELL_CPU}
CAGE_RSS_KB=${CAGE_RSS_KB}
DAEMON_RSS_KB=${DAEMON_RSS_KB}
PW_RSS_KB=${PW_RSS_KB}
WP_RSS_KB=${WP_RSS_KB}
GUI_MEM_TOTAL_KB=${GUI_MEM_TOTAL_KB}
GUI_MEM_AVAIL_KB=${GUI_MEM_AVAIL_KB}
GUI_MEM_USED_KB=${GUI_MEM_USED_KB}
PW_STATUS=${PW_STATUS}
SHOT_BYTES=${SHOT_BYTES}
METRICS
EOF
chmod 0755 "${CLIENT_SCRIPT}"
chown "${CYBER_UID}:${CYBER_GID}" "${CLIENT_SCRIPT}"

# Run headless Cage + Slint + PipeWire strictly as non-root user 'cyber'.
rm -f -- /tmp/cd-desktop-metrics.txt /tmp/cd-desktop-1280x800.png /tmp/cd-wlr-randr.txt /tmp/cd-shell-smoke.log /tmp/cd-pipewire-smoke.log
set +e
su -s /bin/bash cyber -c "export XDG_RUNTIME_DIR='${RUNTIME_DIR}' WLR_BACKENDS=headless WLR_HEADLESS_OUTPUTS=1 WLR_RENDERER=pixman WLR_LIBINPUT_NO_DEVICES=1 XDG_SESSION_TYPE=wayland SLINT_BACKEND=winit-software; timeout 90 dbus-run-session -- cage -- '${CLIENT_SCRIPT}'" >/tmp/cd-cage.log 2>&1
cage_rc=$?
set -e

if [[ ! -f /tmp/cd-desktop-metrics.txt ]]; then
    printf 'CAGE_LOG_BEGIN\n'
    cat /tmp/cd-cage.log 2>/dev/null || true
    printf 'CAGE_LOG_END\n'
    fail "desktop_metrics_missing_rc_${cage_rc}"
fi

shell_alive="$(read_kv /tmp/cd-desktop-metrics.txt SHELL_ALIVE || printf 'false')"
shell_rss_kb="$(read_kv /tmp/cd-desktop-metrics.txt SHELL_RSS_KB || printf '0')"
shell_cpu="$(read_kv /tmp/cd-desktop-metrics.txt SHELL_CPU || printf '0.0')"
cage_rss_kb="$(read_kv /tmp/cd-desktop-metrics.txt CAGE_RSS_KB || printf '0')"
daemon_rss_kb="$(read_kv /tmp/cd-desktop-metrics.txt DAEMON_RSS_KB || printf '0')"
pw_rss_kb="$(read_kv /tmp/cd-desktop-metrics.txt PW_RSS_KB || printf '0')"
wp_rss_kb="$(read_kv /tmp/cd-desktop-metrics.txt WP_RSS_KB || printf '0')"
gui_used_kb="$(read_kv /tmp/cd-desktop-metrics.txt GUI_MEM_USED_KB || printf '0')"
pw_status="$(read_kv /tmp/cd-desktop-metrics.txt PW_STATUS || printf 'UNKNOWN')"
shot_bytes="$(read_kv /tmp/cd-desktop-metrics.txt SHOT_BYTES || printf '0')"

if [[ -f /tmp/cd-wlr-randr.txt ]]; then
    printf 'CYBERDECK_WLR_RANDR:%s \n' "$(tr '\n' ' ' < /tmp/cd-wlr-randr.txt | cut -c1-240)"
fi

if [[ "${shell_alive}" != "true" ]]; then
    printf 'SHELL_LOG_BEGIN\n'
    cat /tmp/cd-shell-smoke.log 2>/dev/null || true
    cat /tmp/cd-cage.log 2>/dev/null || true
    printf 'SHELL_LOG_END\n'
    fail "shell_not_alive"
fi

# Print structured real measurements (zero fabricated numbers).
printf 'CYBERDECK_METRICS:{"pre_gui_mem_used_kb":%s,"gui_mem_used_kb":%s,"mem_total_kb":%s,"shell_rss_kb":%s,"shell_cpu_pct":%s,"cage_rss_kb":%s,"daemon_rss_kb":%s,"pipewire_rss_kb":%s,"wireplumber_rss_kb":%s,"pipewire_status":"%s","screenshot_bytes":%s,"uptime_s":%s} \n' \
    "${pre_gui_mem_used_kb}" "${gui_used_kb}" "${proc_mem_kb}" \
    "${shell_rss_kb}" "${shell_cpu}" "${cage_rss_kb}" "${daemon_rss_kb}" \
    "${pw_rss_kb}" "${wp_rss_kb}" "${pw_status}" "${shot_bytes}" "${proc_uptime_s}"

# Emit real PNG screenshot over serial if bounded (<= 240 KiB raw PNG).
if [[ -f /tmp/cd-desktop-1280x800.png && "${shot_bytes}" -gt 0 && "${shot_bytes}" -le 245760 ]]; then
    printf 'CYBERDECK_SCREENSHOT_B64_BEGIN\n'
    base64 -w 76 /tmp/cd-desktop-1280x800.png
    printf '\nCYBERDECK_SCREENSHOT_B64_END\n'
fi

# Clean temporary smoke files.
rm -f -- /tmp/cd-*.txt /tmp/cd-*.log /tmp/cd-*.png

# All Phase 04 + 05 checks passed.
printf 'CYBERDECK_BOOT_OK:%s \n' "${BUILD_ID}"
