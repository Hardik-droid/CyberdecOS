#!/usr/bin/env bash
# CyberDeck OS Phase 05 guest-side desktop smoke test (cmdline-gated).
# Executed ONLY when kernel command line includes cyberdeck.phase05_smoke=1.
# Sets up a CI-only non-root 'cyber' graphical test session (NO production autologin).
# Emits CYBERDECK_PHASE05_OK:<build-id> (with trailing space) while Cage +
# cyberdeck-shell are STILL live so host QMP screendump captures the 1280x800 frame,
# holds briefly, then cleanly tears down the test session.
set -euo pipefail
IFS=$'\n\t'

METADATA_FILE="${CYBERDECK_BUILD_METADATA:-/etc/cyberdeck-build}"
SHELL_BIN="/usr/bin/cyberdeck-shell"
CTL_BIN="/usr/bin/cyberdeckctl"
WORK_DIR=""
CLIENT_SCRIPT=""
CAGE_PID=""
CAGE_LOG=""
BACKEND_USED="none"

fail() {
    local reason="$1" log
    for log in cage shell pipewire; do
        if [[ -n "${WORK_DIR}" && -f "${WORK_DIR}/${log}.log" && ! -L "${WORK_DIR}/${log}.log" ]]; then
            printf 'PHASE05_DIAGNOSTIC_%s\n' "${log}"
            su -s /bin/sh cyber -c "tail -c 1200 '${WORK_DIR}/${log}.log'" || true
        fi
    done
    stop_cage_session
    printf 'CYBERDECK_PHASE05_FAIL:%s \n' "${reason}"
    exit 1
}

stop_cage_session() {
    if [[ -n "${WORK_DIR}" && -d "${WORK_DIR}" ]]; then
        : > "${WORK_DIR}/stop" 2>/dev/null || true
    fi
    if [[ -n "${CAGE_PID}" ]] && kill -0 "${CAGE_PID}" 2>/dev/null; then
        for _ in $(seq 1 10); do
            if ! kill -0 "${CAGE_PID}" 2>/dev/null; then
                break
            fi
            sleep 0.5
        done
        if kill -0 "${CAGE_PID}" 2>/dev/null; then
            kill -TERM "${CAGE_PID}" 2>/dev/null || true
            sleep 1
        fi
        if kill -0 "${CAGE_PID}" 2>/dev/null; then
            kill -KILL "${CAGE_PID}" 2>/dev/null || true
        fi
        wait "${CAGE_PID}" 2>/dev/null || true
    fi
    CAGE_PID=""
}

cleanup() {
    stop_cage_session
    if [[ -n "${WORK_DIR}" && -d "${WORK_DIR}" ]]; then
        rm -rf -- "${WORK_DIR}" || true
    fi
    if [[ -n "${CLIENT_SCRIPT}" && -f "${CLIENT_SCRIPT}" ]]; then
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

log_proc_rss() {
    local label="$1"
    local pid="$2"
    local rss_line
    if [[ -r "/proc/${pid}/status" ]]; then
        rss_line="$(awk '/^VmRSS:/ {print $2 " " $3}' "/proc/${pid}/status")"
        printf 'PHASE05_VMRSS:%s:pid=%s:%s \n' "${label}" "${pid}" "${rss_line:-unknown}"
    fi
}

# 1. Verify metadata and BUILD_ID format.
[[ -r "${METADATA_FILE}" ]] || fail "missing_metadata_file"
BUILD_ID="$(read_kv "${METADATA_FILE}" "BUILD_ID")" || fail "missing_build_id"
if [[ ! "${BUILD_ID}" =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$ ]]; then
    fail "invalid_build_id_format"
fi
upper_build_id="${BUILD_ID^^}"
for bad in PENDING UNVERIFIED TODO CHANGEME PLACEHOLDER; do
    if [[ "${upper_build_id}" == *"${bad}"* ]]; then
        fail "placeholder_build_id"
    fi
done

# 2. Verify required binaries and dynamic linking inside guest rootfs.
[[ -x "${SHELL_BIN}" ]] || fail "cyberdeck_shell_missing"
[[ -x "${CTL_BIN}" ]] || fail "cyberdeckctl_missing"
command -v cage >/dev/null 2>&1 || fail "cage_missing"
command -v ldd >/dev/null 2>&1 || fail "ldd_missing"

set +e
ldd_out="$(ldd "${SHELL_BIN}" 2>&1)"
ldd_rc=$?
set -e
if [[ "${ldd_rc}" -ne 0 ]]; then
    printf 'PHASE05_LDD_ERR:%s \n' "$(printf '%s' "${ldd_out}" | tr '\n' ' ' | cut -c1-400)"
    fail "shell_ldd_failed"
fi
if [[ "${ldd_out}" == *"not found"* ]]; then
    printf 'PHASE05_LDD_MISSING:%s \n' "$(printf '%s' "${ldd_out}" | tr '\n' ' ' | cut -c1-400)"
    fail "shell_missing_shared_libs"
fi
printf 'PHASE05_LDD:OK \n'

# 3. Verify daemon active and non-root 'cyber' account.
systemctl is-active --quiet cyberdeck-daemon.service || fail "daemon_not_active"
CYBER_UID="$(id -u cyber 2>/dev/null || true)"
CYBER_GID="$(id -g cyber 2>/dev/null || true)"
if [[ ! "${CYBER_UID}" =~ ^[0-9]+$ || "${CYBER_UID}" -eq 0 ]]; then
    fail "invalid_cyber_uid"
fi
printf 'PHASE05_CYBER_GROUPS:%s \n' "$(id -nG cyber 2>/dev/null || true)"

# 4. Log DRM modes and fb0 virtual size honestly (expect 1280x800 with virtio-vga).
drm_modes_found="none"
shopt -s nullglob
for mode_file in /sys/class/drm/*/modes; do
    if [[ -r "${mode_file}" ]]; then
        modes_txt="$(tr '\n' ',' < "${mode_file}")"
        modes_txt="${modes_txt%,}"
        if [[ -n "${modes_txt}" ]]; then
            printf 'PHASE05_DRM_MODES:%s:%s \n' "${mode_file}" "${modes_txt}"
            drm_modes_found="${modes_txt}"
        fi
    fi
done
shopt -u nullglob
fb0_size="none"
if [[ -r /sys/class/graphics/fb0/virtual_size ]]; then
    fb0_size="$(< /sys/class/graphics/fb0/virtual_size)"
    fb0_size="${fb0_size//$'\r'/}"
fi
printf 'PHASE05_FB0_VIRTUAL_SIZE:%s \n' "${fb0_size}"
if [[ "${drm_modes_found}" == *"1280x800"* || "${fb0_size}" == "1280,800" ]]; then
    printf 'PHASE05_DISPLAY_1280X800:CONFIRMED \n'
else
    printf 'PHASE05_DISPLAY_1280X800:NOT_OBSERVED(drm=%s,fb0=%s) \n' "${drm_modes_found}" "${fb0_size}"
fi

# 5. Ensure XDG_RUNTIME_DIR via systemd user manager if available (fallback documented).
RUNTIME_DIR="/run/user/${CYBER_UID}"
USER_MGR_STATUS="absent"
if systemctl start "user@${CYBER_UID}.service" >/dev/null 2>&1; then
    for _ in $(seq 1 10); do
        if [[ -d "${RUNTIME_DIR}" ]]; then
            USER_MGR_STATUS="started"
            break
        fi
        sleep 0.5
    done
fi
if [[ ! -d "${RUNTIME_DIR}" ]]; then
    mkdir -p -- "${RUNTIME_DIR}"
    chown "${CYBER_UID}:${CYBER_GID}" "${RUNTIME_DIR}"
    chmod 0700 "${RUNTIME_DIR}"
    USER_MGR_STATUS="manual_fallback"
fi
rt_mode="$(stat -c '%a:%U' "${RUNTIME_DIR}")"
[[ "${rt_mode}" == "700:cyber" ]] || fail "xdg_runtime_dir_invalid_${rt_mode}"
printf 'PHASE05_XDG_RUNTIME_DIR:%s:mode=%s:user_mgr=%s \n' "${RUNTIME_DIR}" "${rt_mode}" "${USER_MGR_STATUS}"

# 6. Pre-GUI memory baseline.
pre_mem_total_kb="$(awk '/^MemTotal:/ {print $2}' /proc/meminfo)"
pre_mem_avail_kb="$(awk '/^MemAvailable:/ {print $2}' /proc/meminfo)"
printf 'PHASE05_PRE_GUI_MEMINFO:total_kb=%s:avail_kb=%s \n' "${pre_mem_total_kb:-0}" "${pre_mem_avail_kb:-0}"

# 7. Create isolated work dir and client runner script for non-root 'cyber'.
WORK_DIR="$(mktemp -d /tmp/cd-p05.XXXXXX)"
chown "${CYBER_UID}:${CYBER_GID}" "${WORK_DIR}"
chmod 0700 "${WORK_DIR}"
CAGE_LOG="${WORK_DIR}/cage.log"
CLIENT_SCRIPT="${WORK_DIR}/client-runner.sh"

cat > "${CLIENT_SCRIPT}" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail

WORK_DIR="$1"
USE_HEADLESS="$2"
SHELL_LOG="${WORK_DIR}/shell.log"
PW_LOG="${WORK_DIR}/pipewire.log"
PW_PID=""
WP_PID=""
SHELL_PID=""

cleanup_client() {
    if [[ -n "${SHELL_PID}" ]] && kill -0 "${SHELL_PID}" 2>/dev/null; then
        kill -TERM "${SHELL_PID}" 2>/dev/null || true
        wait "${SHELL_PID}" 2>/dev/null || true
    fi
    if [[ -n "${WP_PID}" ]] && kill -0 "${WP_PID}" 2>/dev/null; then
        kill -TERM "${WP_PID}" 2>/dev/null || true
        wait "${WP_PID}" 2>/dev/null || true
    fi
    if [[ -n "${PW_PID}" ]] && kill -0 "${PW_PID}" 2>/dev/null; then
        kill -TERM "${PW_PID}" 2>/dev/null || true
        wait "${PW_PID}" 2>/dev/null || true
    fi
}
trap cleanup_client EXIT
printf '%s\n' "$PPID" > "${WORK_DIR}/compositor_pid"

printf '%s\n' "${WAYLAND_DISPLAY:-}" > "${WORK_DIR}/wayland_display"

# Set 1280x800 custom mode when running under headless fallback backend.
if [[ "${USE_HEADLESS}" == "1" ]] && command -v wlr-randr >/dev/null 2>&1; then
    wlr-randr --output HEADLESS-1 --custom-mode 1280x800 > "${WORK_DIR}/wlr-randr.txt" 2>&1 || true
    wlr-randr >> "${WORK_DIR}/wlr-randr.txt" 2>&1 || true
elif command -v wlr-randr >/dev/null 2>&1; then
    wlr-randr > "${WORK_DIR}/wlr-randr.txt" 2>&1 || true
fi

# Start PipeWire + WirePlumber if installed and user socket is not yet running.
PW_STATUS="TOOLS_ABSENT"
if [[ ! -S "${XDG_RUNTIME_DIR}/pipewire-0" ]]; then
    if command -v pipewire >/dev/null 2>&1; then
        pipewire >> "${PW_LOG}" 2>&1 &
        PW_PID=$!
        sleep 1
    fi
    if command -v wireplumber >/dev/null 2>&1; then
        wireplumber >> "${PW_LOG}" 2>&1 &
        WP_PID=$!
    fi
    for _ in $(seq 1 12); do
        if [[ -S "${XDG_RUNTIME_DIR}/pipewire-0" ]]; then
            break
        fi
        sleep 0.5
    done
fi

if [[ -S "${XDG_RUNTIME_DIR}/pipewire-0" ]]; then
    # QEMU has no physical sound device. Keep a test sink in this disposable VM.
    if command -v pw-cli >/dev/null 2>&1; then
        timeout 5 pw-cli create-node adapter \
            '{ factory.name=support.null-audio-sink node.name=cyberdeck_test media.class=Audio/Sink object.linger=true audio.position=[ FL FR ] }' \
            >> "${PW_LOG}" 2>&1 || true
        sleep 2
    fi
    PW_NODES=""
    if command -v pw-cli >/dev/null 2>&1; then
        PW_NODES="$(timeout 5 pw-cli ls Node 2>/dev/null || true)"
        printf '%s\n%s\n' '--- pw-cli ls Node ---' "${PW_NODES}" >> "${PW_LOG}"
    fi
    silence_pcm="${WORK_DIR}/silence.pcm"
    head -c 48000 /dev/zero > "${silence_pcm}"
    if command -v pw-play >/dev/null 2>&1; then
        if timeout 10 pw-play --target cyberdeck_test --rate 48000 --channels 1 --format s16 - < "${silence_pcm}" >> "${PW_LOG}" 2>&1; then
            PW_STATUS="STREAM_OK_PW_PLAY"
        elif [[ -n "${PW_NODES}" ]]; then
            PW_STATUS="NODE_UP_PLAY_FAILED"
        else
            PW_STATUS="SOCKET_UP_NO_NODE"
        fi
    elif command -v pw-cat >/dev/null 2>&1; then
        if timeout 10 pw-cat --playback --target cyberdeck_test --rate 48000 --channels 1 --format s16 - < "${silence_pcm}" >> "${PW_LOG}" 2>&1; then
            PW_STATUS="STREAM_OK_PW_CAT"
        elif [[ -n "${PW_NODES}" ]]; then
            PW_STATUS="NODE_UP_CAT_FAILED"
        else
            PW_STATUS="SOCKET_UP_NO_NODE"
        fi
    elif command -v pw-cli >/dev/null 2>&1; then
        if [[ -n "${PW_NODES}" ]]; then
            PW_STATUS="PW_CLI_ONLY_NODE_UP"
        else
            PW_STATUS="PW_CLI_ONLY_NO_NODE"
        fi
    else
        PW_STATUS="SOCKET_UP_CLI_ABSENT"
    fi
    rm -f -- "${silence_pcm}"
elif command -v pipewire >/dev/null 2>&1; then
    PW_STATUS="PIPEWIRE_PRESENT_NO_SOCKET"
fi
printf '%s\n' "${PW_STATUS}" > "${WORK_DIR}/pw_status"

# Launch native Rust + Slint shell under Cage (software renderer).
CYBERDECK_SMOKE_IPC=1 SLINT_BACKEND=winit-software /usr/bin/cyberdeck-shell > "${SHELL_LOG}" 2>&1 &
SHELL_PID=$!
printf '%s\n' "${SHELL_PID}" > "${WORK_DIR}/shell_pid"

# Hold session alive until supervisor touches stop (bounded at 90s).
for _ in $(seq 1 180); do
    if [[ -f "${WORK_DIR}/stop" ]]; then
        break
    fi
    if ! kill -0 "${SHELL_PID}" 2>/dev/null; then
        printf 'EXITED_EARLY\n' > "${WORK_DIR}/shell_state"
        break
    fi
    sleep 0.5
done
EOF
chown "${CYBER_UID}:${CYBER_GID}" "${CLIENT_SCRIPT}"
chmod 0755 "${CLIENT_SCRIPT}"

launch_cage_attempt() {
    local backend_mode="$1"
    local use_headless="$2"
    local -a launch_env

    rm -f -- "${WORK_DIR}/wayland_display" "${WORK_DIR}/shell_pid" "${WORK_DIR}/shell_state" \
        "${WORK_DIR}/pw_status" "${WORK_DIR}/wlr-randr.txt" "${WORK_DIR}/stop"

    launch_env=(--setenv="XDG_RUNTIME_DIR=${RUNTIME_DIR}" --setenv=XDG_SESSION_TYPE=wayland
        --setenv=SLINT_BACKEND=winit-software --setenv=WLR_RENDERER=pixman
        --setenv=WLR_LIBINPUT_NO_DEVICES=1)
    if [[ "${use_headless}" == "1" ]]; then
        launch_env+=(--setenv=WLR_BACKENDS=headless --setenv=WLR_HEADLESS_OUTPUTS=1)
    else
        # A plain su process has no active VT. Register a real PAM/logind
        # session on tty1 only in this kernel-command-line-gated test.
        launch_env+=(--setenv=WLR_BACKENDS=drm --setenv=LIBSEAT_BACKEND=logind
            -p PAMName=login -p TTYPath=/dev/tty1 -p StandardInput=tty)
    fi
    systemd-run --unit="cyberdeck-test-${backend_mode}" --wait --collect \
        --uid=cyber --working-directory=/home/cyber "${launch_env[@]}" \
        /bin/bash -c 'exec cage -s -- "$1" "$2" "$3" > "$2/cage.log" 2>&1' \
        bash "${CLIENT_SCRIPT}" "${WORK_DIR}" "${use_headless}" &
    CAGE_PID=$!

    # Allow up to 45s under TCG so PipeWire/WirePlumber/pw-play probe completes before shell_pid is written.
    for _ in $(seq 1 90); do
        if [[ -s "${WORK_DIR}/shell_pid" && -s "${WORK_DIR}/wayland_display" ]]; then
            BACKEND_USED="${backend_mode}"
            return 0
        fi
        if ! kill -0 "${CAGE_PID}" 2>/dev/null; then
            break
        fi
        sleep 0.5
    done

    stop_cage_session
    return 1
}

systemctl stop getty@tty1.service || fail "tty1_unavailable"
for _ in $(seq 1 40); do
    [[ -e /dev/dri/card0 ]] && break
    sleep 0.25
done

# Prefer DRM (virtio-vga 1280x800) so host QMP screendump captures the live GUI frame.
if [[ -e /dev/dri/card0 ]] && launch_cage_attempt "drm" "0"; then
    printf 'PHASE05_BACKEND:drm \n'
else
    if [[ -f "${CAGE_LOG}" ]]; then
        printf 'PHASE05_DRM_FALLBACK_LOG:%s \n' "$(tr '\n' ' ' < "${CAGE_LOG}" | cut -c1-400)"
    fi
    if ! launch_cage_attempt "headless" "1"; then
        if [[ -f "${CAGE_LOG}" ]]; then
            printf 'PHASE05_CAGE_ERR:%s \n' "$(tr '\n' ' ' < "${CAGE_LOG}" | cut -c1-600)"
        fi
        fail "cage_launch_failed"
    fi
    printf 'PHASE05_BACKEND:headless \n'
fi

# 8. Verify Wayland socket and cyberdeck-shell alive.
wayland_disp="$(< "${WORK_DIR}/wayland_display")"
wayland_disp="${wayland_disp//$'\r'/}"
[[ -n "${wayland_disp}" ]] || fail "wayland_display_empty"
[[ -S "${RUNTIME_DIR}/${wayland_disp}" ]] || fail "wayland_socket_missing_${wayland_disp}"
printf 'PHASE05_WAYLAND_SOCKET:%s \n' "${RUNTIME_DIR}/${wayland_disp}"

shell_pid="$(< "${WORK_DIR}/shell_pid")"
shell_pid="${shell_pid//$'\r'/}"
[[ "${shell_pid}" =~ ^[0-9]+$ && "${shell_pid}" -gt 0 ]] || fail "shell_pid_invalid"

# Allow initial render and PipeWire check to settle.
sleep 4
kill -0 "${shell_pid}" 2>/dev/null || fail "shell_not_alive_initial"

pw_status="UNKNOWN"
if [[ -r "${WORK_DIR}/pw_status" ]]; then
    pw_status="$(< "${WORK_DIR}/pw_status")"
    pw_status="${pw_status//$'\r'/}"
fi
printf 'PHASE05_PIPEWIRE:%s \n' "${pw_status}"

if [[ -r "${WORK_DIR}/wlr-randr.txt" ]]; then
    printf 'PHASE05_WLR_RANDR:%s \n' "$(tr '\n' ' ' < "${WORK_DIR}/wlr-randr.txt" | cut -c1-240)"
fi

# 9. Verify 'foot' Wayland client launches and exits cleanly inside Cage.
if command -v foot >/dev/null 2>&1; then
    set +e
    su -s /bin/bash cyber -c "export XDG_RUNTIME_DIR='${RUNTIME_DIR}' WAYLAND_DISPLAY='${wayland_disp}' XDG_SESSION_TYPE=wayland; exec timeout 15 foot -- /bin/sleep 2" \
        > "${WORK_DIR}/foot.log" 2>&1
    foot_rc=$?
    set -e
    if [[ "${foot_rc}" -ne 0 ]]; then
        printf 'PHASE05_FOOT_ERR:%s \n' "$(tr '\n' ' ' < "${WORK_DIR}/foot.log" | cut -c1-300)"
        fail "foot_launch_failed_rc_${foot_rc}"
    fi
    printf 'PHASE05_FOOT_CLIENT:OK \n'
else
    fail "foot_missing"
fi

# Wait briefly after foot exits so cyberdeck-shell repaints cleanly in foreground.
sleep 2
kill -0 "${shell_pid}" 2>/dev/null || fail "shell_not_alive_after_foot"

# Observe state applied by the Slint event loop in this session, including
# an outage long enough for the worker to detect it.
await_ui_ipc() {
    local expected="$1" after="$2"
    for _ in $(seq 1 30); do
        kill -0 "${shell_pid}" 2>/dev/null || fail "shell_exited_during_${expected}"
        if awk -v after="${after}" -v expected="CYBERDECK_UI_IPC:${expected}" \
            'NR > after && $0 == expected {found=1} END {exit !found}' "${WORK_DIR}/shell.log"; then
            printf 'PHASE05_UI_IPC:%s\n' "${expected}"
            return 0
        fi
        sleep 0.5
    done
    return 1
}

await_ui_ipc LIVE 0 || fail "initial_ui_snapshot_missing"
before_stop="$(wc -l < "${WORK_DIR}/shell.log")"
systemctl stop cyberdeck-daemon.service || fail "daemon_stop_failed"
retry_seen=0
await_ui_ipc RETRY "${before_stop}" && retry_seen=1
before_restart="$(wc -l < "${WORK_DIR}/shell.log")"
systemctl restart cyberdeck-daemon.service || fail "daemon_restart_failed"
[[ "${retry_seen}" == 1 ]] || fail "ui_missed_daemon_outage"
await_ui_ipc LIVE "${before_restart}" || fail "ui_did_not_recover"
restart_ok=0
for _ in $(seq 1 20); do
    if [[ -S /run/cyberdeck/control.sock ]] && su -s /bin/sh cyber -c "${CTL_BIN} ping" >/dev/null 2>&1; then
        restart_ok=1
        break
    fi
    sleep 0.5
done
[[ "${restart_ok}" -eq 1 ]] || fail "daemon_ping_after_restart_failed"
kill -0 "${shell_pid}" 2>/dev/null || fail "shell_died_on_daemon_restart"
printf 'PHASE05_DAEMON_RESTART_SURVIVED:OK \n'

# The background PID belongs to su. Cage is the parent of its client script.
cage_pid="$(< "${WORK_DIR}/compositor_pid")"
[[ "${cage_pid}" =~ ^[1-9][0-9]*$ ]] || fail "invalid_cage_pid"
[[ "$(< "/proc/${cage_pid}/comm")" == cage ]] || fail "missing_cage_process"

# Average utilization across all vCPUs, excluding guest counters already in user/nice.
cpu_ticks() {
    awk 'NR==1 && $1=="cpu" {print $2+$3+$4+$7+$8+$9, $5+$6}' /proc/stat
}
IFS=' ' read -r busy0 idle0 < <(cpu_ticks)
sleep 10
IFS=' ' read -r busy1 idle1 < <(cpu_ticks)
(( busy1 >= busy0 && idle1 >= idle0 && busy1+idle1 > busy0+idle0 )) || fail "invalid_cpu_delta"
cpu="$(LC_ALL=C awk -v b="$((busy1-busy0))" -v i="$((idle1-idle0))" 'BEGIN {printf "%.2f", 100*b/(b+i)}')"
used="$(awk '/^MemTotal:/ {t=$2} /^MemAvailable:/ {a=$2} END {if (t>=a && a>0) print t-a; else exit 1}' /proc/meminfo)" || fail "invalid_meminfo"
rss="$(awk '/^VmRSS:/ {print $2}' "/proc/${shell_pid}/status")"
[[ "${rss}" =~ ^[1-9][0-9]*$ ]] || fail "shell_rss_unavailable"
printf 'CYBERDECK_METRICS:{"guest_cpu_percent":%s,"interval_seconds":10,"guest_used_kib":%s,"shell_rss_kib":%s}\n' "${cpu}" "${used}" "${rss}"

# 11. Log real guest CPU, RAM, uptime, and systemd-analyze measurements.
uptime_raw="$(< /proc/uptime)"
printf 'PHASE05_UPTIME:%s \n' "${uptime_raw}"
awk '/^(MemTotal|MemFree|MemAvailable|Buffers|Cached):/ {printf "PHASE05_MEMINFO:%s=%s_%s \n", $1, $2, $3}' /proc/meminfo

if command -v free >/dev/null 2>&1; then
    printf 'PHASE05_FREE_B:%s \n' "$(free -b | tr '\n' '|' | sed 's/  */ /g')"
else
    printf 'PHASE05_FREE_B:ABSENT \n'
fi

log_proc_rss "cyberdeck-shell" "${shell_pid}"
log_proc_rss "cage" "${cage_pid}"
daemon_pid="$(systemctl show -p MainPID --value cyberdeck-daemon.service 2>/dev/null || true)"
if [[ "${daemon_pid}" =~ ^[0-9]+$ && "${daemon_pid}" -gt 0 ]]; then
    log_proc_rss "cyberdeckd" "${daemon_pid}"
fi

if command -v ps >/dev/null 2>&1; then
    printf 'PHASE05_PS_BEGIN \n'
    ps -eo pid,user,rss,pcpu,comm --sort=-rss | head -n 25 || true
    printf 'PHASE05_PS_END \n'
else
    printf 'PHASE05_PS:ABSENT \n'
fi

if command -v systemd-analyze >/dev/null 2>&1; then
    sa_summary="$(systemd-analyze 2>&1 | tr '\n' ' ' | cut -c1-240 || true)"
    printf 'PHASE05_SYSTEMD_ANALYZE:%s \n' "${sa_summary}"
else
    printf 'PHASE05_SYSTEMD_ANALYZE:ABSENT \n'
fi

# Capture grim screenshot as non-root 'cyber' (bounded base64 if <= 240 KiB).
if command -v grim >/dev/null 2>&1; then
    shot_path="${WORK_DIR}/desktop-1280x800.png"
    if su -s /bin/bash cyber -c "export XDG_RUNTIME_DIR='${RUNTIME_DIR}' WAYLAND_DISPLAY='${wayland_disp}'; exec timeout 10 grim '${shot_path}'" >> "${CAGE_LOG}" 2>&1 \
        && [[ -f "${shot_path}" ]]; then
        shot_bytes="$(stat -c '%s' "${shot_path}")"
        printf 'PHASE05_GRIM_BYTES:%s \n' "${shot_bytes}"
        if [[ "${shot_bytes}" -gt 0 && "${shot_bytes}" -le 245760 ]]; then
            printf 'CYBERDECK_SCREENSHOT_B64_BEGIN\n'
            base64 -w 76 "${shot_path}"
            printf '\nCYBERDECK_SCREENSHOT_B64_END\n'
        fi
    else
        printf 'PHASE05_GRIM_BYTES:FAILED \n'
    fi
else
    printf 'PHASE05_GRIM_BYTES:ABSENT \n'
fi

[[ "${BACKEND_USED}" == drm ]] || fail "headless_only"
[[ "${pw_status}" == STREAM_OK_* ]] || fail "audio_stream_unverified"
kill -0 "${shell_pid}" || fail "shell_exited"
# Emit OK marker while Cage + cyberdeck-shell are STILL displayed so host QMP
# screendump captures the live 1280x800 shell frame, then hold 5s before teardown.
printf 'PHASE05_RESULT_BACKEND:%s \n' "${BACKEND_USED}"
printf 'CYBERDECK_PHASE05_OK:%s \n' "${BUILD_ID}"
sleep 5
stop_cage_session
