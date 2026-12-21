#!/usr/bin/env bash
# CyberDeck OS Phase 04 guest-side telemetry daemon smoke test (cmdline-gated).
# Executed ONLY when kernel command line includes cyberdeck.phase04_smoke=1.
# Emits CYBERDECK_PHASE04_OK:<build-id> (with trailing space) ONLY after all checks pass.
set -euo pipefail
IFS=$'\n\t'

METADATA_FILE="${CYBERDECK_BUILD_METADATA:-/etc/cyberdeck-build}"
UNIT_PATH="/usr/lib/systemd/system/cyberdeck-daemon.service"
SOCK_DIR="/run/cyberdeck"
SOCK_PATH="${SOCK_DIR}/control.sock"
CTL_BIN="/usr/bin/cyberdeckctl"
TMP_FILES=()

fail() {
    local reason="$1"
    printf 'CYBERDECK_PHASE04_FAIL:%s \n' "${reason}"
    exit 1
}

cleanup() {
    local f
    if [[ ${#TMP_FILES[@]} -gt 0 ]]; then
        for f in "${TMP_FILES[@]}"; do
            if [[ -n "${f}" && -e "${f}" ]]; then
                rm -f -- "${f}" || true
            fi
        done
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

verify_status_json() {
    local label="$1"
    local snap_json daemon_mem_total daemon_uptime proc_mem_kb proc_mem_bytes proc_uptime_s uptime_diff

    local cpu available attempt
    # The initial snapshot has no CPU delta. Allow up to five seconds for
    # the daemon to obtain a second sample, including after a restart.
    for attempt in {1..11}; do
        snap_json="$(su -s /bin/sh cyber -c "${CTL_BIN} status --json" 2>/dev/null)" \
            || fail "ctl_status_json_failed_${label}"
        cpu="$(sed -n 's/.*"cpu_percent":[[:space:]]*\([^,}]*\).*/\1/p' <<< "${snap_json}")"
        [[ "${cpu}" == null && "${attempt}" -lt 11 ]] || break
        sleep 0.5
    done
    [[ "${cpu}" =~ ^[0-9]+([.][0-9]+)?([eE][+-]?[0-9]+)?$ ]] \
        || fail "daemon_cpu_missing_${label}"
    LC_ALL=C awk -v cpu="${cpu}" 'BEGIN {exit !(cpu >= 0 && cpu <= 100)}' \
        || fail "daemon_cpu_invalid_${label}"
    available="$(sed -n 's/.*"memory_available_bytes":[[:space:]]*\([^,}]*\).*/\1/p' <<< "${snap_json}")"

    daemon_mem_total="$(printf '%s' "${snap_json}" | sed -n 's/.*"memory_total_bytes":[[:space:]]*\([0-9][0-9]*\).*/\1/p')"
    daemon_uptime="$(printf '%s' "${snap_json}" | sed -n 's/.*"uptime_seconds":[[:space:]]*\([0-9][0-9]*\).*/\1/p')"
    proc_mem_kb="$(awk '/^MemTotal:/ {print $2}' /proc/meminfo)"
    [[ "${proc_mem_kb}" =~ ^[0-9]+$ && "${proc_mem_kb}" -gt 0 ]] || fail "proc_meminfo_invalid_${label}"
    proc_mem_bytes=$((proc_mem_kb * 1024))
    proc_uptime_s="$(awk '{printf "%d", $1}' /proc/uptime)"

    [[ -n "${daemon_mem_total}" && "${daemon_mem_total}" == "${proc_mem_bytes}" ]] \
        || fail "daemon_mem_mismatch_${label}"
    [[ -n "${daemon_uptime}" && "${daemon_uptime}" =~ ^[0-9]+$ ]] \
        || fail "daemon_uptime_missing_${label}"

    uptime_diff=$((proc_uptime_s - daemon_uptime))
    if (( uptime_diff < 0 )); then
        uptime_diff=$((-uptime_diff))
    fi
    (( uptime_diff <= 15 )) || fail "daemon_uptime_drift_${label}_${uptime_diff}"

    printf '%s' "${snap_json}" | grep -Eq '"battery_percent":[[:space:]]*null' \
        || fail "battery_not_null_${label}"

    [[ "${available}" =~ ^[0-9]+$ && "${available}" -le "${proc_mem_bytes}" ]] \
        || fail "daemon_memory_available_invalid_${label}"
    printf 'PHASE04_GUEST_METRICS sample=%s cpu_percent=%s memory_used_bytes=%s memory_total_bytes=%s uptime_seconds=%s\n' \
        "${label}" "${cpu}" "$((proc_mem_bytes - available))" "${proc_mem_bytes}" "${daemon_uptime}"
}

verify_daemon_identity_and_socket() {
    local label="$1"
    local expected_uid daemon_pid proc_uid run_meta sock_meta

    # Type=simple allows systemd to start this check before bind completes.
    local attempt
    for attempt in {1..20}; do
        if [[ -S "${SOCK_PATH}" ]] && su -s /bin/sh cyber -c "${CTL_BIN} ping" >/dev/null 2>&1; then
            break
        fi
        [[ "${attempt}" -lt 20 ]] || fail "daemon_ping_failed_${label}"
        sleep 0.5
    done

    systemctl is-active --quiet cyberdeck-daemon.service || fail "daemon_not_active_${label}"

    expected_uid="$(id -u cyberdeck 2>/dev/null || true)"
    [[ "${expected_uid}" =~ ^[0-9]+$ && "${expected_uid}" -ne 0 ]] || fail "cyberdeck_uid_invalid"

    daemon_pid="$(systemctl show -p MainPID --value cyberdeck-daemon.service)"
    [[ "${daemon_pid}" =~ ^[0-9]+$ && "${daemon_pid}" -gt 0 ]] || fail "daemon_pid_invalid_${label}"
    [[ -r "/proc/${daemon_pid}/status" ]] || fail "daemon_proc_status_unreadable_${label}"

    proc_uid="$(awk '/^Uid:/ {print $2}' "/proc/${daemon_pid}/status")"
    [[ "${proc_uid}" == "${expected_uid}" && "${proc_uid}" != "0" ]] \
        || fail "daemon_uid_mismatch_${label}_${proc_uid}"

    [[ -d "${SOCK_DIR}" ]] || fail "rundir_missing_${label}"
    run_meta="$(stat -c '%a:%U:%G' "${SOCK_DIR}")"
    [[ "${run_meta}" == "750:cyberdeck:cyberdeck" ]] || fail "rundir_meta_${label}_${run_meta}"

    [[ -S "${SOCK_PATH}" ]] || fail "socket_missing_${label}"
    sock_meta="$(stat -c '%a:%U:%G' "${SOCK_PATH}")"
    [[ "${sock_meta}" == "660:cyberdeck:cyberdeck" ]] || fail "socket_meta_${label}_${sock_meta}"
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

[[ -x "${CTL_BIN}" ]] || fail "cyberdeckctl_missing"
[[ -x /usr/bin/cyberdeckd ]] || fail "cyberdeckd_missing"

# 2. Verify 'cyber' belongs to group 'cyberdeck' and daemon runs non-root with strict socket perms.
cyber_groups="$(id -nG cyber 2>/dev/null || true)"
case " ${cyber_groups} " in
    *" cyberdeck "*) ;;
    *) fail "cyber_not_in_cyberdeck_group" ;;
esac

verify_daemon_identity_and_socket "initial"

# 3. Unauthorized caller ('nobody') MUST fail nonzero.
if su -s /bin/sh nobody -c "${CTL_BIN} ping" >/dev/null 2>&1; then
    fail "unauthorized_nobody_allowed"
fi

# 4. Authorized caller ('cyber') runs ping, version, apps list, and status --json.
ping_out="$(mktemp /tmp/cd-p04-ping.XXXXXX)"
TMP_FILES+=("${ping_out}")
ver_out="$(mktemp /tmp/cd-p04-ver.XXXXXX)"
TMP_FILES+=("${ver_out}")
apps_out="$(mktemp /tmp/cd-p04-apps.XXXXXX)"
TMP_FILES+=("${apps_out}")

su -s /bin/sh cyber -c "${CTL_BIN} ping" > "${ping_out}" 2>&1 || fail "ctl_ping_failed"
su -s /bin/sh cyber -c "${CTL_BIN} version" > "${ver_out}" 2>&1 || fail "ctl_version_failed"
su -s /bin/sh cyber -c "${CTL_BIN} apps list" > "${apps_out}" 2>&1 || fail "ctl_apps_failed"
verify_status_json "initial"

# 5. Restart cyberdeck-daemon.service, wait for socket, re-verify identity, ping, and status --json.
systemctl restart cyberdeck-daemon.service || fail "daemon_restart_failed"
verify_daemon_identity_and_socket "restart"
verify_status_json "restart"

# 6. Run systemd-analyze verify when present (log honestly if absent).
if command -v systemd-analyze >/dev/null 2>&1; then
    sa_unit="${UNIT_PATH}"
    if [[ ! -f "${sa_unit}" && -f /lib/systemd/system/cyberdeck-daemon.service ]]; then
        sa_unit="/lib/systemd/system/cyberdeck-daemon.service"
    fi
    set +e
    sa_out="$(systemd-analyze verify "${sa_unit}" 2>&1)"
    sa_rc=$?
    set -e
    if [[ -n "${sa_out}" ]]; then
        printf 'PHASE04_SYSTEMD_ANALYZE_OUT:%s \n' "$(printf '%s' "${sa_out}" | tr '\n' ' ')"
    fi
    if [[ "${sa_rc}" -ne 0 ]]; then
        printf 'PHASE04_SYSTEMD_ANALYZE:FAIL_RC_%d \n' "${sa_rc}"
        fail "systemd_analyze_verify_rc_${sa_rc}"
    fi
    printf 'PHASE04_SYSTEMD_ANALYZE:OK \n'
else
    printf 'PHASE04_SYSTEMD_ANALYZE:ABSENT \n'
fi

printf 'CYBERDECK_PHASE04_OK:%s \n' "${BUILD_ID}"
