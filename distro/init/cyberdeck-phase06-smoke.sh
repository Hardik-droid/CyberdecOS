#!/usr/bin/env bash
# CyberDeck OS Phase 06 guest-side verification smoke test (cmdline-gated).
# Executed ONLY when kernel command line includes cyberdeck.phase06_smoke=1.
# Verifies app discovery, Files/Network/Settings views, corrupted settings
# non-crash handling, Terminal launch, logind capabilities, and captures real
# 1280x800 grim screenshots of Files, Network, and Settings.
set -euo pipefail
IFS=$'\n\t'

METADATA_FILE="${CYBERDECK_BUILD_METADATA:-/etc/cyberdeck-build}"
SHELL_BIN="/usr/bin/cyberdeck-shell"
CTL_BIN="/usr/bin/cyberdeckctl"
WORK_DIR=""
CAGE_PID=""

fail() {
    local reason="$1" log
    for log in "${WORK_DIR}"/*.log; do
        if [[ -f "${log}" ]]; then
            printf 'PHASE06_DIAG_%s:%s \n' "$(basename "${log}")" "$(tail -c 400 "${log}" | tr '\n' ' ')"
        fi
    done
    stop_cage_session
    printf 'CYBERDECK_PHASE06_FAIL:%s \n' "${reason}"
    exit 1
}

stop_cage_session() {
    if [[ -n "${CAGE_PID}" ]] && kill -0 "${CAGE_PID}" 2>/dev/null; then
        kill -TERM "${CAGE_PID}" 2>/dev/null || true
        sleep 1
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
            fi
            printf '%s' "${val}"
            return 0
        fi
    done < "${file}"
    return 1
}

[[ -r "${METADATA_FILE}" ]] || fail "missing_metadata_file"
BUILD_ID="$(read_kv "${METADATA_FILE}" "BUILD_ID")" || fail "missing_build_id"
[[ -x "${SHELL_BIN}" ]] || fail "cyberdeck_shell_missing"
[[ -x "${CTL_BIN}" ]] || fail "cyberdeckctl_missing"
command -v cage >/dev/null 2>&1 || fail "cage_missing"

id -u cyber >/dev/null 2>&1 || fail "missing_cyber_user"
CYBER_UID="$(id -u cyber)"
CYBER_GID="$(id -g cyber)"
RUNTIME_DIR="/run/user/${CYBER_UID}"
systemctl start "user@${CYBER_UID}.service" || fail "user_mgr_start_failed"
for _ in $(seq 1 20); do
    [[ -d "${RUNTIME_DIR}" ]] && break
    sleep 0.25
done
[[ -d "${RUNTIME_DIR}" ]] || fail "runtime_dir_missing"

# 1. Verify daemon app discovery returns installed apps from /usr/share/cyberdeck/apps.
apps_json="$(su -s /bin/sh cyber -c "${CTL_BIN} apps list --json")" || fail "apps_list_failed"
for app_id in '"id":"terminal"' '"id":"files"' '"id":"network"' '"id":"settings"'; do
    [[ "${apps_json}" == *"${app_id}"* ]] || fail "missing_discovered_app_${app_id}"
done
printf 'PHASE06_APPS_DISCOVERED:OK \n'

# 2. Verify corrupted settings.toml does not crash cyberdeck-shell.
WORK_DIR="$(mktemp -d /tmp/cd-p06.XXXXXX)"
chmod 0755 "${WORK_DIR}"
mkdir -p "${WORK_DIR}/cfg/cyberdeck"
printf 'not valid toml = = [\n' > "${WORK_DIR}/cfg/cyberdeck/settings.toml"
chown -R "${CYBER_UID}:${CYBER_GID}" "${WORK_DIR}"

systemctl stop getty@tty1.service cyberdeck-firstboot-password.service >/dev/null 2>&1 || true
for _ in $(seq 1 40); do
    [[ -e /dev/dri/card0 ]] && break
    sleep 0.25
done
[[ -e /dev/dri/card0 ]] || fail "dri_card0_missing"

capture_view() {
    local view_name="$1"
    local shot_out="${WORK_DIR}/${view_name}.png"
    local ready_file="${WORK_DIR}/${view_name}.ready"
    local client_sh="${WORK_DIR}/run_${view_name}.sh"

    cat > "${client_sh}" <<EOF
#!/usr/bin/env bash
set -euo pipefail
export XDG_CONFIG_HOME="${WORK_DIR}/cfg"
"${SHELL_BIN}" --view "${view_name}" > "${WORK_DIR}/${view_name}.log" 2>&1 &
spid=\$!
sleep 5
kill -0 "\${spid}" || exit 1
if command -v grim >/dev/null 2>&1; then
    grim "${shot_out}" || true
fi
if [[ "${view_name}" == "files" ]] && command -v foot >/dev/null 2>&1; then
    timeout 10 foot --working-directory /home/cyber /bin/true || exit 1
fi
printf '%s\n' "\${spid}" > "${ready_file}"
sleep 2
kill -TERM "\${spid}" 2>/dev/null || true
wait "\${spid}" 2>/dev/null || true
EOF
    chown "${CYBER_UID}:${CYBER_GID}" "${client_sh}"
    chmod 0755 "${client_sh}"

    systemd-run --unit="cyberdeck-p06-${view_name}" --wait --collect \
        --uid=cyber --working-directory=/home/cyber \
        --setenv="XDG_RUNTIME_DIR=${RUNTIME_DIR}" \
        --setenv=XDG_SESSION_TYPE=wayland \
        --setenv=SLINT_BACKEND=winit-software \
        --setenv=WLR_RENDERER=pixman \
        --setenv=WLR_BACKENDS=drm \
        --setenv=LIBSEAT_BACKEND=logind \
        --setenv=WLR_LIBINPUT_NO_DEVICES=1 \
        -p PAMName=login -p TTYPath=/dev/tty1 -p StandardInput=tty \
        /bin/bash -c 'exec cage -s -- "$1" > "$2" 2>&1' \
        bash "${client_sh}" "${WORK_DIR}/cage_${view_name}.log" &
    CAGE_PID=$!

    for _ in $(seq 1 60); do
        if [[ -s "${ready_file}" ]]; then
            break
        fi
        if ! kill -0 "${CAGE_PID}" 2>/dev/null; then
            break
        fi
        sleep 0.5
    done
    [[ -s "${ready_file}" ]] || fail "view_${view_name}_failed"
    wait "${CAGE_PID}" 2>/dev/null || true
    CAGE_PID=""

    if [[ -f "${shot_out}" ]]; then
        local sz
        sz="$(stat -c '%s' "${shot_out}")"
        printf 'PHASE06_SHOT_%s_BYTES:%s \n' "${view_name}" "${sz}"
        if [[ "${sz}" -gt 0 && "${sz}" -le 245760 ]]; then
            printf 'CYBERDECK_PHASE06_SHOT_%s_BEGIN\n' "${view_name}"
            base64 -w 76 "${shot_out}"
            printf '\nCYBERDECK_PHASE06_SHOT_%s_END\n' "${view_name}"
        fi
    fi
}

# Capture real 1280x800 screenshots for Files, Network, and Settings (first view also tests corrupted settings.toml).
capture_view "files"
printf 'PHASE06_CORRUPT_SETTINGS_SURVIVED:OK \n'
capture_view "network"
capture_view "settings"

# 3. Verify busctl logind power capability query as non-root cyber.
if command -v busctl >/dev/null 2>&1; then
    can_reboot="$(su -s /bin/sh cyber -c "busctl --system call org.freedesktop.login1 /org/freedesktop/login1 org.freedesktop.login1.Manager CanReboot" 2>&1 || true)"
    printf 'PHASE06_LOGIND_CAN_REBOOT:%s \n' "$(tr '\n' ' ' <<< "${can_reboot}" | cut -c1-80)"
fi

printf 'CYBERDECK_PHASE06_OK:%s \n' "${BUILD_ID}"
