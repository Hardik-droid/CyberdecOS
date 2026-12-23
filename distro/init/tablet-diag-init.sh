#!/bin/sh
# CyberDeck OS: Minimal Read-Only RAM Diagnostic /init for tablet-tbx304l
#
# Target: Lenovo TB-X304L (ARM64 / MSM8917) Phase 12I/13 RAM initramfs ONLY.
# Safety contract:
#   - Mounts ONLY virtual/RAM pseudo-filesystems: /proc, /sys, /dev, /run,
#     plus optional /sys/kernel/config (configfs) for write-only CDC-ACM logging.
#   - NEVER redirects to /dev/null before devtmpfs is mounted and /dev/null is
#     verified to be a character device.
#   - Intentionally leaves eMMC and ALL block devices UNMOUNTED (read-only listing only).
#   - Performs ZERO formatting, partitioning, raw block writes, or firmware writes.
#   - Write-only USB CDC-ACM log replay (/dev/ttyGS0): NO shell, NO getty, NO stdin read.
#   - Device open() and write() both execute inside the timeout-controlled child process.
#   - Continues collecting diagnostics into /run tmpfs even when no display/console exists.
#   - PID-1 aware: attempts clean halt/poweroff on completion or failure; never spins forever.
#   - Redacts serial fields if present in /proc/cmdline or /proc/cpuinfo.
#   - Separate from final Debian 13 arm64 systemd root filesystem (Phase 14).

set -eu
umask 077

PATH=/bin:/sbin:/usr/bin:/usr/sbin
export PATH

ROOT_PREFIX="${CYBERDECK_DIAG_ROOT_PREFIX:-}"
PROC_DIR="${ROOT_PREFIX}/proc"
SYS_DIR="${ROOT_PREFIX}/sys"
DEV_DIR="${ROOT_PREFIX}/dev"
RUN_DIR="${ROOT_PREFIX}/run"
CONFIGFS_DIR="${SYS_DIR}/kernel/config"
LOG_FILE="${RUN_DIR}/cyberdeck-diag.log"
DEV_NULL="${DEV_DIR}/null"
DEV_CONSOLE="${DEV_DIR}/console"
DEV_KMSG="${DEV_DIR}/kmsg"
DEV_TTYGS0="${DEV_DIR}/ttyGS0"
USB_GADGET_DIR="${CONFIGFS_DIR}/usb_gadget/cyberdeck_diag"
USB_STATE_FILE="${RUN_DIR}/usb-diag.state"
USB_STOP_FILE="${RUN_DIR}/usb-diag.stop"
HW_PROBES_LOG="${RUN_DIR}/hw-probes.log"
HW_SNAPSHOT_FILE="${RUN_DIR}/hw-snapshot.state"
PROBE_STATE_DIR="${RUN_DIR}/probes"
PROBE_NAMES="clk_summary devices_deferred udc drm fb input"
SERIAL_BEACON_STATE_FILE="${RUN_DIR}/serial-beacon.state"
SERIAL_BEACON_ERR_FILE="${RUN_DIR}/serial-beacon.err"
SERIAL_BEACON_STOP_FILE="${RUN_DIR}/serial-beacon.stop"
SERIAL_BEACON_INTERVAL=5
RUNTIME_HOLD_SECONDS="${CYBERDECK_RUNTIME_HOLD_SECONDS:-20}"
HEARTBEAT_MARKS="1 5 10 15 30 60 120 180 240 300"

BUILD_ID="${CYBERDECK_BUILD_ID:-p13e-b03}"
BOOT_ID="UNINITIALIZED"
CONSOLE_OK=0
RUN_OK=0
DEV_OK=0
EARLY_TRACKING=0
EARLY_CONSOLE_BUF=""
EARLY_LOG_BUF=""
EARLY_KMSG_BUF=""
SHUTDOWN_EMITTED=0
FATAL_REASON=""
HB_COUNT=0
USB_UDC_NAME=""
USB_GADGET_ACTIVE=0
USB_WORKER_PID=""
HW_PROBES_PID=""
HW_SNAPSHOT_PID=""
SERIAL_BEACON_PID=""
SERIAL_BEACON_WRITER_STATE="WAIT"
SERIAL_BEACON_LAST_OK_UPTIME="0"
SERIAL_BEACON_BYTES_WRITTEN="0"
SERIAL_BEACON_WRITES_OK="0"
SERIAL_BEACON_WRITES_FAIL="0"
SERIAL_BEACON_PARTIAL_WRITES="0"
SERIAL_BEACON_SENT_BYTES="0"
SERIAL_BEACON_FD_OPEN=0
SERIAL_BEACON_TTY_PRESENT="0"
SERIAL_BEACON_TTY_MODE="unavailable"
SERIAL_BEACON_REASON="not_started"
PROBE_PID_CLK_SUMMARY=""
PROBE_PID_DEVICES_DEFERRED=""
PROBE_PID_UDC=""
PROBE_PID_DRM=""
PROBE_PID_FB=""
PROBE_PID_INPUT=""
PROBE_START_CLK_SUMMARY="0"
PROBE_START_DEVICES_DEFERRED="0"
PROBE_START_UDC="0"
PROBE_START_DRM="0"
PROBE_START_FB="0"
PROBE_START_INPUT="0"
USB_STATE="WAIT"
USB_REASON="not_started"
USB_STAGES_LIST=""
USB_ATTEMPTS=0
USB_S06_KEY=""
USB_S07_KEY=""
USB_S08_KEY=""
USB_S09_KEY=""
ST_USB_STATE="WAIT"
ST_USB_REASON="not_started"
ST_USB_UDC="none"
ST_USB_GADGET_STATE="unavailable"
ST_USB_STAGES="none"
ST_USB_ATTEMPTS="0"
DIAG_TIMEOUT_DEFAULT=300
DIAG_TIMEOUT_MIN=15
DIAG_TIMEOUT_MAX=600
DIAG_TIMEOUT="${DIAG_TIMEOUT_DEFAULT}"

REQUIRED_APPLETS="sh mount umount ls cat cp mv rm mkdir chmod ln echo tr grep head tail dmesg uname sleep timeout poweroff halt reboot sync find readlink awk sed printf basename dirname wc sort cut"

diag_is_pid1() {
    if [ "$$" -eq 1 ]; then
        return 0
    fi
    return 1
}

diag_is_char_dev() {
    [ -c "$1" ]
}

# Pure-shell PATH lookup with zero /dev/null redirections.
diag_find_cmd() {
    target_cmd="$1"
    old_ifs="${IFS}"
    IFS=':'
    for search_dir in ${PATH}; do
        [ -n "${search_dir}" ] || continue
        if [ -x "${search_dir}/${target_cmd}" ] && [ ! -d "${search_dir}/${target_cmd}" ]; then
            IFS="${old_ifs}"
            return 0
        fi
    done
    IFS="${old_ifs}"
    return 1
}

# Pure-shell /proc/mounts filesystem type check (exact mountpoint + exact fstype).
# Returns 0 iff mountpoint $1 is mounted with fstype $2. Zero external commands or /dev/null redirects.
diag_is_mounted_fstype() {
    check_mp="$1"
    check_fs="$2"
    mounts_file="${PROC_DIR}/mounts"
    [ -r "${mounts_file}" ] || return 1
    found_match=1
    while read -r _mnt_src mnt_point mnt_type _mnt_rest; do
        if [ "${mnt_point}" = "${check_mp}" ] && [ "${mnt_type}" = "${check_fs}" ]; then
            found_match=0
            break
        fi
    done < "${mounts_file}"
    return "${found_match}"
}

# Emit without touching /dev/null before DEV_OK=1.
diag_emit() {
    line="[cyberdeck-diag] $1"
    if [ "${CONSOLE_OK}" -eq 1 ]; then
        if [ "${DEV_OK}" -eq 1 ]; then
            printf '%s\n' "${line}" 2>/dev/null || CONSOLE_OK=0
        else
            printf '%s\n' "${line}" || CONSOLE_OK=0
        fi
    fi
    if [ "${RUN_OK}" -eq 1 ]; then
        if [ "${DEV_OK}" -eq 1 ]; then
            printf '%s\n' "${line}" >> "${LOG_FILE}" 2>/dev/null || true
        else
            printf '%s\n' "${line}" >> "${LOG_FILE}" || true
        fi
    fi
    if [ "${DEV_OK}" -eq 1 ] && [ -w "${DEV_KMSG}" ] && diag_is_char_dev "${DEV_KMSG}"; then
        printf '%s\n' "<6>${line}" >> "${DEV_KMSG}" 2>/dev/null || true
    fi
}

diag_emit_stage() {
    stage_msg="$1"
    diag_flush_early_buffers
    line="[cyberdeck-diag] ${stage_msg}"
    if [ "${CONSOLE_OK}" -eq 1 ]; then
        if [ "${DEV_OK}" -eq 1 ]; then
            printf '%s\n' "${line}" 2>/dev/null || CONSOLE_OK=0
        else
            printf '%s\n' "${line}" || CONSOLE_OK=0
        fi
    elif [ "${EARLY_TRACKING}" -eq 1 ]; then
        EARLY_CONSOLE_BUF="${EARLY_CONSOLE_BUF}${line}
"
    fi
    if [ "${RUN_OK}" -eq 1 ]; then
        if [ "${DEV_OK}" -eq 1 ]; then
            printf '%s\n' "${line}" >> "${LOG_FILE}" 2>/dev/null || true
        else
            printf '%s\n' "${line}" >> "${LOG_FILE}" || true
        fi
    elif [ "${EARLY_TRACKING}" -eq 1 ]; then
        EARLY_LOG_BUF="${EARLY_LOG_BUF}${line}
"
    fi
    if [ "${DEV_OK}" -eq 1 ] && [ -w "${DEV_KMSG}" ] && diag_is_char_dev "${DEV_KMSG}"; then
        printf '%s\n' "<6>${line}" >> "${DEV_KMSG}" 2>/dev/null || true
    elif [ "${EARLY_TRACKING}" -eq 1 ]; then
        EARLY_KMSG_BUF="${EARLY_KMSG_BUF}<6>${line}
"
    fi
}

diag_flush_early_buffers() {
    if [ "${CONSOLE_OK}" -eq 1 ] && [ -n "${EARLY_CONSOLE_BUF}" ]; then
        if [ "${DEV_OK}" -eq 1 ]; then
            printf '%s' "${EARLY_CONSOLE_BUF}" 2>/dev/null || CONSOLE_OK=0
        else
            printf '%s' "${EARLY_CONSOLE_BUF}" || CONSOLE_OK=0
        fi
        EARLY_CONSOLE_BUF=""
    fi
    if [ "${RUN_OK}" -eq 1 ] && [ -n "${EARLY_LOG_BUF}" ]; then
        if [ "${DEV_OK}" -eq 1 ]; then
            printf '%s' "${EARLY_LOG_BUF}" >> "${LOG_FILE}" 2>/dev/null || true
        else
            printf '%s' "${EARLY_LOG_BUF}" >> "${LOG_FILE}" || true
        fi
        EARLY_LOG_BUF=""
    fi
    if [ "${DEV_OK}" -eq 1 ] && [ -w "${DEV_KMSG}" ] && diag_is_char_dev "${DEV_KMSG}" && [ -n "${EARLY_KMSG_BUF}" ]; then
        printf '%s' "${EARLY_KMSG_BUF}" >> "${DEV_KMSG}" 2>/dev/null || true
        EARLY_KMSG_BUF=""
    fi
}

diag_init_boot_id() {
    raw_boot_id=""
    if [ -r "${PROC_DIR}/sys/kernel/random/boot_id" ]; then
        raw_boot_id="$(diag_read_sanitized_single_line "${PROC_DIR}/sys/kernel/random/boot_id")"
        raw_boot_id="${raw_boot_id%% *}"
    fi
    case "${raw_boot_id}" in
        ""|"UNAVAILABLE"|"UNREADABLE")
            fb_rel="unknown"
            if diag_find_cmd uname; then
                if [ "${DEV_OK}" -eq 1 ]; then
                    fb_rel="$(uname -r 2>/dev/null || printf 'unknown')"
                else
                    fb_rel="$(uname -r || printf 'unknown')"
                fi
            fi
            fb_up="0"
            if [ -r "${PROC_DIR}/uptime" ]; then
                fb_up="$(diag_read_sanitized_single_line "${PROC_DIR}/uptime")"
                fb_up="${fb_up%% *}"
            fi
            BOOT_ID="${fb_rel}-${fb_up}-$$"
            ;;
        *)
            BOOT_ID="${raw_boot_id}"
            ;;
    esac
}

diag_parse_runtime_hold() {
    case "${RUNTIME_HOLD_SECONDS}" in
        ''|*[!0-9]*)
            RUNTIME_HOLD_SECONDS=20
            ;;
        *)
            if [ "${RUNTIME_HOLD_SECONDS}" -gt 60 ]; then
                RUNTIME_HOLD_SECONDS=60
            fi
            ;;
    esac
}

diag_uptime_seconds() {
    up_val="UNAVAILABLE"
    if [ -r "${PROC_DIR}/uptime" ]; then
        up_val="$(diag_read_sanitized_single_line "${PROC_DIR}/uptime")"
    fi
    up_val="${up_val%% *}"
    up_val="${up_val%%.*}"
    case "${up_val}" in
        ''|*[!0-9]*) printf '0' ;;
        *) printf '%s' "${up_val}" ;;
    esac
}

# Atomic tmpfs file writer (no /dev/null redirect before DEV_OK verified).
diag_write_tmpfs_atomic() {
    wa_path="$1"
    wa_body="$2"
    [ "${RUN_OK}" -eq 1 ] || return 0
    wa_tmp="${wa_path}.tmp.$$"
    if [ "${DEV_OK}" -eq 1 ]; then
        printf '%s\n' "${wa_body}" > "${wa_tmp}" 2>/dev/null || return 0
    else
        printf '%s\n' "${wa_body}" > "${wa_tmp}" || return 0
    fi
    if diag_find_cmd mv; then
        if [ "${DEV_OK}" -eq 1 ]; then
            mv -f "${wa_tmp}" "${wa_path}" 2>/dev/null || true
        else
            mv -f "${wa_tmp}" "${wa_path}" || true
        fi
    elif diag_find_cmd rm; then
        if [ "${DEV_OK}" -eq 1 ]; then
            rm -f "${wa_tmp}" 2>/dev/null || true
        else
            rm -f "${wa_tmp}" || true
        fi
    fi
}

diag_probe_suffix() {
    case "$1" in
        clk_summary) printf 'CLK_SUMMARY' ;;
        devices_deferred) printf 'DEVICES_DEFERRED' ;;
        udc) printf 'UDC' ;;
        drm) printf 'DRM' ;;
        fb) printf 'FB' ;;
        input) printf 'INPUT' ;;
        *) return 1 ;;
    esac
}

diag_probe_get_pid() {
    pg_sfx="$(diag_probe_suffix "$1")" || return 1
    eval "printf '%s' \"\${PROBE_PID_${pg_sfx}:-}\""
}

diag_probe_get_start() {
    ps_sfx="$(diag_probe_suffix "$1")" || return 1
    eval "printf '%s' \"\${PROBE_START_${ps_sfx}:-0}\""
}

diag_probe_set_tracking() {
    pt_sfx="$(diag_probe_suffix "$1")" || return 1
    eval "PROBE_PID_${pt_sfx}=\$2"
    eval "PROBE_START_${pt_sfx}=\$3"
}

diag_probe_write_state() {
    pw_name="$1"
    pw_state="$2"
    pw_reason="$3"
    pw_start="$4"
    pw_pid="$5"
    pw_wchan="$6"
    pw_proc_state="$7"
    pw_summary="${8:-unavailable}"
    pw_fixed_elapsed="${9:-}"
    [ "${RUN_OK}" -eq 1 ] || return 0
    if [ -n "${pw_fixed_elapsed}" ]; then
        pw_elapsed="${pw_fixed_elapsed}"
    else
        pw_now="$(diag_uptime_seconds)"
        pw_elapsed=$((pw_now - pw_start))
        [ "${pw_elapsed}" -ge 0 ] || pw_elapsed=0
    fi
    pw_body="name=${pw_name}
start_time=${pw_start}
elapsed_time=${pw_elapsed}
state=${pw_state}
pid=${pw_pid}
wchan=${pw_wchan}
proc_state=${pw_proc_state}
summary=${pw_summary}
reason=${pw_reason}"
    diag_write_tmpfs_atomic "${PROBE_STATE_DIR}/${pw_name}.state" "${pw_body}"
}

diag_probe_emit_isolated() {
    pe_name="$1"
    pe_out="${PROBE_STATE_DIR}/${pe_name}.out"
    pe_done="${PROBE_STATE_DIR}/${pe_name}.done"
    pe_tmp="${pe_out}.tmp.$$"
    if [ "${RUN_OK}" -ne 1 ]; then
        exit 0
    fi
    if [ "${DEV_OK}" -eq 1 ]; then
        : > "${pe_tmp}" 2>/dev/null || exit 0
    else
        : > "${pe_tmp}" || exit 0
    fi
    pe_status="DONE"
    pe_reason="ok"
    pe_summary="ok"
    case "${pe_name}" in
        clk_summary)
            if [ -r "${SYS_DIR}/kernel/debug/clk/clk_summary" ] && diag_find_cmd wc; then
                if [ "${DEV_OK}" -eq 1 ]; then
                    pe_clk="$(wc -l < "${SYS_DIR}/kernel/debug/clk/clk_summary" 2>/dev/null || printf 'ERR')"
                else
                    pe_clk="$(wc -l < "${SYS_DIR}/kernel/debug/clk/clk_summary" || printf 'ERR')"
                fi
                printf 'clk_summary_lines=%s\n' "${pe_clk}" >> "${pe_tmp}"
                pe_summary="lines=${pe_clk}"
                [ "${pe_clk}" != "ERR" ] || { pe_status="FAILED"; pe_reason="clk_summary_unreadable"; }
            else
                printf 'clk_summary_lines=UNAVAILABLE\n' >> "${pe_tmp}"
                pe_summary="UNAVAILABLE"
                pe_status="FAILED"; pe_reason="clk_summary_missing"
            fi
            ;;
        devices_deferred)
            if [ -r "${SYS_DIR}/kernel/debug/devices_deferred" ]; then
                pe_def=0
                _cr="$(printf '\r')"
                while IFS= read -r pe_line || [ -n "${pe_line}" ]; do
                    pe_line="${pe_line%"${_cr}"}"
                    [ -n "${pe_line}" ] || continue
                    pe_def=$((pe_def + 1))
                    if [ "${pe_def}" -le 12 ]; then
                        printf 'deferred=%s\n' "${pe_line}" >> "${pe_tmp}"
                    fi
                done < "${SYS_DIR}/kernel/debug/devices_deferred"
                printf 'deferred_count=%s\n' "${pe_def}" >> "${pe_tmp}"
                pe_summary="count=${pe_def}"
            else
                printf 'deferred_count=UNAVAILABLE\n' >> "${pe_tmp}"
                pe_summary="UNAVAILABLE"
                pe_status="FAILED"; pe_reason="devices_deferred_missing"
            fi
            ;;
        udc)
            pe_udc_found=0
            pe_udc_sum=""
            for pe_udc in "${SYS_DIR}"/class/udc/*; do
                [ -d "${pe_udc}" ] || continue
                pe_udc_found=1
                pe_ust="$(diag_read_sanitized_single_line "${pe_udc}/state")"
                while [ "${pe_ust}" != "${pe_ust% }" ]; do pe_ust="${pe_ust% }"; done
                printf 'udc=%s state=%s\n' "${pe_udc##*/}" "${pe_ust}" >> "${pe_tmp}"
                pe_udc_sum="${pe_udc##*/}:${pe_ust}"
            done
            if [ "${pe_udc_found}" -eq 0 ]; then
                printf 'udc=NONE\n' >> "${pe_tmp}"
                pe_summary="NONE_PRE_BIND"
                pe_status="DONE"; pe_reason="pre_usb_bind"
            else
                pe_summary="${pe_udc_sum}"
                case "${pe_udc_sum}" in
                    *:configured) pe_reason="ok" ;;
                    *) pe_reason="pre_usb_bind" ;;
                esac
            fi
            ;;
        drm)
            pe_drm_found=0
            pe_drm_sum=""
            for pe_drm in "${SYS_DIR}"/class/drm/card*; do
                [ -d "${pe_drm}" ] || continue
                pe_drm_found=1
                pe_dst="$(diag_read_sanitized_single_line "${pe_drm}/status")"
                while [ "${pe_dst}" != "${pe_dst% }" ]; do pe_dst="${pe_dst% }"; done
                printf 'drm=%s status=%s\n' "${pe_drm##*/}" "${pe_dst}" >> "${pe_tmp}"
                if [ -z "${pe_drm_sum}" ]; then
                    pe_drm_sum="${pe_drm##*/}:${pe_dst}"
                fi
            done
            if [ "${pe_drm_found}" -eq 0 ]; then
                printf 'drm=NONE\n' >> "${pe_tmp}"
                pe_summary="NONE"
                pe_status="FAILED"; pe_reason="no_drm"
            else
                pe_summary="${pe_drm_sum}"
            fi
            ;;
        fb)
            pe_fb_found=0
            pe_fb_sum=""
            for pe_fb in "${SYS_DIR}"/class/graphics/fb*; do
                [ -d "${pe_fb}" ] || continue
                pe_fb_found=1
                pe_fbsz="$(diag_read_sanitized_single_line "${pe_fb}/virtual_size")"
                while [ "${pe_fbsz}" != "${pe_fbsz% }" ]; do pe_fbsz="${pe_fbsz% }"; done
                printf 'fb=%s virtual_size=%s\n' "${pe_fb##*/}" "${pe_fbsz}" >> "${pe_tmp}"
                if [ -z "${pe_fb_sum}" ]; then
                    pe_fb_sum="${pe_fb##*/}:${pe_fbsz}"
                fi
            done
            if [ "${pe_fb_found}" -eq 0 ]; then
                printf 'fb=NONE\n' >> "${pe_tmp}"
                pe_summary="NONE"
                pe_status="FAILED"; pe_reason="no_fb"
            else
                pe_summary="${pe_fb_sum}"
            fi
            ;;
        input)
            if [ -r "${PROC_DIR}/bus/input/devices" ]; then
                pe_in=0
                pe_touch=""
                _cr="$(printf '\r')"
                while IFS= read -r pe_in_line || [ -n "${pe_in_line}" ]; do
                    pe_in_line="${pe_in_line%"${_cr}"}"
                    case "${pe_in_line}" in
                        N:\ Name=*)
                            pe_in=$((pe_in + 1))
                            case "${pe_in_line}" in
                                *goodix*|*Goodix*|*touch*|*Touch*|*-ts*|*_ts*)
                                    pe_tsval="${pe_in_line#N: Name=}"
                                    if [ -z "${pe_touch}" ]; then
                                        pe_touch="${pe_tsval}"
                                    else
                                        pe_touch="${pe_touch},${pe_tsval}"
                                    fi
                                    ;;
                            esac
                            ;;
                    esac
                done < "${PROC_DIR}/bus/input/devices"
                printf 'input_count=%s\n' "${pe_in}" >> "${pe_tmp}"
                printf 'touchscreen=%s\n' "${pe_touch:-NONE}" >> "${pe_tmp}"
                pe_summary="count=${pe_in}"
            else
                printf 'input_count=UNAVAILABLE\n' >> "${pe_tmp}"
                pe_summary="UNAVAILABLE"
                pe_status="FAILED"; pe_reason="input_devices_missing"
            fi
            ;;
        *)
            pe_status="FAILED"; pe_reason="unknown_probe"; pe_summary="unknown"
            ;;
    esac
    if diag_find_cmd mv; then
        if [ "${DEV_OK}" -eq 1 ]; then
            mv -f "${pe_tmp}" "${pe_out}" 2>/dev/null || true
        else
            mv -f "${pe_tmp}" "${pe_out}" || true
        fi
    fi
    pe_done_elapsed="$(diag_uptime_seconds)"
    diag_write_tmpfs_atomic "${pe_done}" "status=${pe_status}
reason=${pe_reason}
summary=${pe_summary}
done_time=${pe_done_elapsed}"
    exit 0
}

diag_spawn_probe() {
    sp_name="$1"
    [ "${RUN_OK}" -eq 1 ] || return 0
    if [ ! -d "${PROBE_STATE_DIR}" ]; then
        if [ "${DEV_OK}" -eq 1 ]; then
            mkdir -p "${PROBE_STATE_DIR}" 2>/dev/null || return 0
        else
            mkdir -p "${PROBE_STATE_DIR}" || return 0
        fi
    fi
    if [ -f "${PROBE_STATE_DIR}/${sp_name}.started" ]; then
        diag_emit "probe_${sp_name}=SINGLE_SLOT_ALREADY_STARTED"
        return 0
    fi
    existing_pid="$(diag_probe_get_pid "${sp_name}")"
    existing_alive=0
    if [ -n "${existing_pid}" ]; then
        if [ "${DEV_OK}" -eq 1 ]; then
            kill -0 "${existing_pid}" 2>/dev/null && existing_alive=1
        else
            kill -0 "${existing_pid}" && existing_alive=1
        fi
    fi
    if [ "${existing_alive}" -eq 1 ]; then
        diag_emit "probe_${sp_name}=BUSY_SINGLE_SLOT pid=${existing_pid}"
        return 0
    fi
    sp_start="$(diag_uptime_seconds)"
    if [ "${DEV_OK}" -eq 1 ]; then
        : > "${PROBE_STATE_DIR}/${sp_name}.started" 2>/dev/null || true
        ( diag_probe_emit_isolated "${sp_name}" ) </dev/null &
    else
        : > "${PROBE_STATE_DIR}/${sp_name}.started" || true
        ( diag_probe_emit_isolated "${sp_name}" ) &
    fi
    SP_PID=$!
    diag_probe_set_tracking "${sp_name}" "${SP_PID}" "${sp_start}"
    diag_probe_write_state "${sp_name}" "RUNNING" "spawned" "${sp_start}" "${SP_PID}" "-" "-" "running"
}

diag_refresh_probe_states() {
    [ "${RUN_OK}" -eq 1 ] || return 0
    for rp_name in ${PROBE_NAMES}; do
        rp_pid="$(diag_probe_get_pid "${rp_name}")"
        [ -n "${rp_pid}" ] || continue
        rp_start="$(diag_probe_get_start "${rp_name}")"
        rp_alive=0
        if [ "${DEV_OK}" -eq 1 ]; then
            kill -0 "${rp_pid}" 2>/dev/null && rp_alive=1
        else
            kill -0 "${rp_pid}" && rp_alive=1
        fi
        if [ "${rp_alive}" -eq 1 ]; then
            rp_wchan="$(diag_read_sanitized_single_line "${PROC_DIR}/${rp_pid}/wchan")"
            while [ "${rp_wchan}" != "${rp_wchan% }" ]; do
                rp_wchan="${rp_wchan% }"
            done
            [ -n "${rp_wchan}" ] || rp_wchan="unknown"
            rp_pstate="?"
            if [ -r "${PROC_DIR}/${rp_pid}/stat" ]; then
                if diag_find_cmd sed && diag_find_cmd awk; then
                    if [ "${DEV_OK}" -eq 1 ]; then
                        rp_pstate="$(sed 's/.*) //' "${PROC_DIR}/${rp_pid}/stat" 2>/dev/null | awk '{print $1}' 2>/dev/null || printf '?')"
                    else
                        rp_pstate="$(sed 's/.*) //' "${PROC_DIR}/${rp_pid}/stat" | awk '{print $1}' || printf '?')"
                    fi
                elif diag_find_cmd sed; then
                    if [ "${DEV_OK}" -eq 1 ]; then
                        rp_after="$(sed 's/.*) //' "${PROC_DIR}/${rp_pid}/stat" 2>/dev/null || printf '?')"
                    else
                        rp_after="$(sed 's/.*) //' "${PROC_DIR}/${rp_pid}/stat" || printf '?')"
                    fi
                    rp_pstate="${rp_after%% *}"
                fi
            fi
            [ -n "${rp_pstate}" ] || rp_pstate="?"
            if [ "${rp_pstate}" = "D" ] || [ "${rp_pstate}" = "D+" ]; then
                diag_probe_write_state "${rp_name}" "BLOCKED" "d_state_wchan_${rp_wchan}" "${rp_start}" "${rp_pid}" "${rp_wchan}" "${rp_pstate}" "blocked"
            else
                diag_probe_write_state "${rp_name}" "RUNNING" "active" "${rp_start}" "${rp_pid}" "${rp_wchan}" "${rp_pstate}" "running"
            fi
        else
            # Preserve frozen elapsed_time once a probe has completed.
            rp_prev_file="${PROBE_STATE_DIR}/${rp_name}.state"
            rp_prev_state=""
            rp_prev_elapsed=""
            if [ -r "${rp_prev_file}" ]; then
                _cr="$(printf '\r')"
                while IFS='=' read -r rpp_k rpp_v || [ -n "${rpp_k}" ]; do
                    rpp_k="${rpp_k%"${_cr}"}"
                    rpp_v="${rpp_v%"${_cr}"}"
                    case "${rpp_k}" in
                        state) rp_prev_state="${rpp_v}" ;;
                        elapsed_time) rp_prev_elapsed="${rpp_v}" ;;
                    esac
                done < "${rp_prev_file}"
            fi
            case "${rp_prev_state}" in
                DONE|FAILED|UNAVAILABLE)
                    if [ -n "${rp_prev_elapsed}" ]; then
                        continue
                    fi
                    ;;
            esac
            rp_state="DONE"
            rp_reason="completed"
            rp_summary="ok"
            rp_done_time=""
            rp_done="${PROBE_STATE_DIR}/${rp_name}.done"
            if [ -r "${rp_done}" ]; then
                _cr="$(printf '\r')"
                while IFS='=' read -r rp_k rp_v || [ -n "${rp_k}" ]; do
                    rp_k="${rp_k%"${_cr}"}"
                    rp_v="${rp_v%"${_cr}"}"
                    case "${rp_k}" in
                        status) rp_state="${rp_v:-DONE}" ;;
                        reason) rp_reason="${rp_v:-completed}" ;;
                        summary) rp_summary="${rp_v:-ok}" ;;
                        done_time) rp_done_time="${rp_v:-}" ;;
                    esac
                done < "${rp_done}"
            fi
            rp_fixed_elapsed=""
            if [ -n "${rp_done_time}" ]; then
                rp_fixed_elapsed=$((rp_done_time - rp_start))
                [ "${rp_fixed_elapsed}" -ge 0 ] || rp_fixed_elapsed=0
            fi
            diag_probe_write_state "${rp_name}" "${rp_state}" "${rp_reason}" "${rp_start}" "${rp_pid}" "-" "-" "${rp_summary}" "${rp_fixed_elapsed}"
        fi
    done
}

diag_emit_probe_summary() {
    [ "${RUN_OK}" -eq 1 ] || return 0
    for ep_name in ${PROBE_NAMES}; do
        ep_file="${PROBE_STATE_DIR}/${ep_name}.state"
        [ -r "${ep_file}" ] || continue
        ep_line="probe_state name=${ep_name}"
        _cr="$(printf '\r')"
        while IFS='=' read -r ep_k ep_v || [ -n "${ep_k}" ]; do
            ep_k="${ep_k%"${_cr}"}"
            ep_v="${ep_v%"${_cr}"}"
            case "${ep_k}" in
                start_time|elapsed_time|state|pid|wchan|proc_state|summary|reason)
                    ep_line="${ep_line} ${ep_k}=${ep_v}"
                    ;;
            esac
        done < "${ep_file}"
        diag_emit "${ep_line}"
    done
}

diag_write_serial_beacon_state() {
    diag_write_tmpfs_atomic "${SERIAL_BEACON_STATE_FILE}" "writer_state=${SERIAL_BEACON_WRITER_STATE}
last_ok_uptime=${SERIAL_BEACON_LAST_OK_UPTIME}
bytes_written=${SERIAL_BEACON_BYTES_WRITTEN}
writes_ok=${SERIAL_BEACON_WRITES_OK}
writes_fail=${SERIAL_BEACON_WRITES_FAIL}
partial_writes=${SERIAL_BEACON_PARTIAL_WRITES}
sent_bytes=${SERIAL_BEACON_SENT_BYTES}
tty_present=${SERIAL_BEACON_TTY_PRESENT}
tty_mode=${SERIAL_BEACON_TTY_MODE}
reason=${SERIAL_BEACON_REASON}"
}

diag_read_serial_beacon_state() {
    BEACON_WRITER_STATE="WAIT"
    BEACON_LAST_OK_UPTIME="0"
    BEACON_BYTES_WRITTEN="0"
    BEACON_WRITES_OK="0"
    BEACON_WRITES_FAIL="0"
    BEACON_PARTIAL_WRITES="0"
    BEACON_SENT_BYTES="0"
    BEACON_TTY_PRESENT="0"
    BEACON_TTY_MODE="unavailable"
    BEACON_REASON="not_reported"
    [ -r "${SERIAL_BEACON_STATE_FILE}" ] || return 0
    _cr="$(printf '\r')"
    while IFS='=' read -r bc_k bc_v || [ -n "${bc_k}" ]; do
        bc_k="${bc_k%"${_cr}"}"
        bc_v="${bc_v%"${_cr}"}"
        case "${bc_k}" in
            writer_state) BEACON_WRITER_STATE="${bc_v:-WAIT}" ;;
            last_ok_uptime) BEACON_LAST_OK_UPTIME="${bc_v:-0}" ;;
            bytes_written) BEACON_BYTES_WRITTEN="${bc_v:-0}" ;;
            writes_ok) BEACON_WRITES_OK="${bc_v:-0}" ;;
            writes_fail) BEACON_WRITES_FAIL="${bc_v:-0}" ;;
            partial_writes) BEACON_PARTIAL_WRITES="${bc_v:-0}" ;;
            sent_bytes) BEACON_SENT_BYTES="${bc_v:-0}" ;;
            tty_present) BEACON_TTY_PRESENT="${bc_v:-0}" ;;
            tty_mode) BEACON_TTY_MODE="${bc_v:-unavailable}" ;;
            reason) BEACON_REASON="${bc_v:-unknown}" ;;
        esac
    done < "${SERIAL_BEACON_STATE_FILE}"
}

diag_probe_tty_mode() {
    if ! diag_find_cmd ls; then
        printf '%s' "ls_missing"
        return 0
    fi
    if [ "${DEV_OK}" -eq 1 ]; then
        tm_line="$(ls -ld "${DEV_TTYGS0}" 2>/dev/null || printf '')"
    else
        tm_line="$(ls -ld "${DEV_TTYGS0}" || printf '')"
    fi
    tm_mode="${tm_line%% *}"
    printf '%s' "${tm_mode:-unknown}"
}

diag_serial_close_fd() {
    if [ "${SERIAL_BEACON_FD_OPEN}" -eq 1 ]; then
        if [ "${DEV_OK}" -eq 1 ]; then
            exec 3>&- 2>/dev/null || true
        else
            exec 3>&- || true
        fi
        SERIAL_BEACON_FD_OPEN=0
    fi
}

diag_serial_open_fd_bounded() {
    # Open /dev/ttyGS0 once and keep FD 3 open across writes inside diag_serial_beacon_worker
    # so we do NOT trigger u_serial.c gs_close() 15s drain stall / kfifo_reset() every 5s.
    [ "${SERIAL_BEACON_FD_OPEN}" -eq 1 ] && return 0
    if [ "${DEV_OK}" -eq 1 ]; then
        : > "${SERIAL_BEACON_ERR_FILE}" 2>/dev/null || true
    else
        : > "${SERIAL_BEACON_ERR_FILE}" || true
    fi
    # Verify open succeeds cleanly inside a bounded non-PID-1 child before opening FD 3.
    if diag_find_cmd timeout && diag_find_cmd sh; then
        op_rc=0
        timeout -k 1 2 sh -c ': > "$1"' _ "${DEV_TTYGS0}" </dev/null 2>"${SERIAL_BEACON_ERR_FILE}" || op_rc=$?
        if [ "${op_rc}" -ne 0 ]; then
            return "${op_rc}"
        fi
    fi
    if exec 3>"${DEV_TTYGS0}" 2>"${SERIAL_BEACON_ERR_FILE}"; then
        SERIAL_BEACON_FD_OPEN=1
        return 0
    fi
    return 1
}

diag_serial_read_err_reason() {
    er_rc="$1"
    if [ "${er_rc}" -eq 124 ] || [ "${er_rc}" -eq 137 ] || [ "${er_rc}" -eq 143 ]; then
        printf '%s' "open_or_write_timeout"
        return 0
    fi
    er_msg="rc_${er_rc}"
    if [ -r "${SERIAL_BEACON_ERR_FILE}" ]; then
        er_raw="$(diag_read_sanitized_single_line "${SERIAL_BEACON_ERR_FILE}")"
        while [ "${er_raw}" != "${er_raw% }" ]; do er_raw="${er_raw% }"; done
        while [ "${er_raw}" != "${er_raw# }" ]; do er_raw="${er_raw# }"; done
        if [ -n "${er_raw}" ] && [ "${er_raw}" != "UNAVAILABLE" ] && [ "${er_raw}" != "UNREADABLE" ]; then
            er_msg="${er_raw}"
        fi
    fi
    printf 'write_error:%s' "${er_msg}"
}

diag_serial_build_incremental_chunk() {
    # Bounded incremental chunk (<= 1024 B) from LOG_FILE using only REQUIRED_APPLETS (wc, tail, head).
    # Never blasts the full growing LOG_FILE into u_serial's 8 KiB kfifo.
    ic_out_file="${RUN_DIR}/serial-chunk.tmp"
    [ -r "${LOG_FILE}" ] || return 1
    diag_find_cmd wc || return 1
    diag_find_cmd tail || return 1
    diag_find_cmd head || return 1
    if [ "${DEV_OK}" -eq 1 ]; then
        ic_size="$(wc -c < "${LOG_FILE}" 2>/dev/null || printf '0')"
    else
        ic_size="$(wc -c < "${LOG_FILE}" || printf '0')"
    fi
    case "${ic_size}" in
        ''|*[!0-9]*) ic_size=0 ;;
    esac
    if [ "${ic_size}" -le "${SERIAL_BEACON_SENT_BYTES}" ]; then
        return 1
    fi
    ic_skip=$((SERIAL_BEACON_SENT_BYTES + 1))
    if [ "${DEV_OK}" -eq 1 ]; then
        tail -c +"${ic_skip}" "${LOG_FILE}" 2>/dev/null | head -c 1024 > "${ic_out_file}" 2>/dev/null || return 1
        ic_len="$(wc -c < "${ic_out_file}" 2>/dev/null || printf '0')"
    else
        tail -c +"${ic_skip}" "${LOG_FILE}" | head -c 1024 > "${ic_out_file}" || return 1
        ic_len="$(wc -c < "${ic_out_file}" || printf '0')"
    fi
    case "${ic_len}" in
        ''|*[!0-9]*|0) return 1 ;;
    esac
    SERIAL_CHUNK_FILE="${ic_out_file}"
    SERIAL_CHUNK_LEN="${ic_len}"
    return 0
}

diag_serial_beacon_emit_once() {
    # SOLE serialized writer to /dev/ttyGS0.
    # Uses persistent FD 3 across ticks (reopen only on error/disconnect) so we avoid
    # u_serial.c gs_close() 15s drain stall and kfifo_reset() wiping un-drained bytes.
    # Sends prioritized 3-line CRLF beacon + at most 1024 B incremental log chunk per tick.
    bc_uptime="$(diag_uptime_seconds)"
    if ! diag_is_char_dev "${DEV_TTYGS0}"; then
        diag_serial_close_fd
        SERIAL_BEACON_TTY_PRESENT="0"
        SERIAL_BEACON_TTY_MODE="unavailable"
        SERIAL_BEACON_WRITER_STATE="WAITING_TTY"
        SERIAL_BEACON_REASON="ttygs0_missing"
        diag_write_serial_beacon_state
        return 1
    fi
    SERIAL_BEACON_TTY_PRESENT="1"
    SERIAL_BEACON_TTY_MODE="$(diag_probe_tty_mode)"

    # Verify USB gadget is ACTIVE and UDC state is configured before opening/writing.
    diag_read_usb_state_file
    if [ "${ST_USB_STATE}" != "ACTIVE" ]; then
        diag_serial_close_fd
        SERIAL_BEACON_WRITER_STATE="WAIT_USB"
        SERIAL_BEACON_REASON="usb_not_active_${ST_USB_STATE}"
        diag_write_serial_beacon_state
        return 1
    fi
    if [ "${ST_USB_GADGET_STATE}" != "configured" ]; then
        bc_cfg=0
        if [ -n "${ST_USB_UDC}" ] && [ "${ST_USB_UDC}" != "none" ] && [ -r "${SYS_DIR}/class/udc/${ST_USB_UDC}/state" ]; then
            bc_ust="$(diag_read_sanitized_single_line "${SYS_DIR}/class/udc/${ST_USB_UDC}/state")"
            while [ "${bc_ust}" != "${bc_ust% }" ]; do bc_ust="${bc_ust% }"; done
            [ "${bc_ust}" = "configured" ] && bc_cfg=1
        fi
        if [ "${bc_cfg}" -ne 1 ]; then
            diag_serial_close_fd
            SERIAL_BEACON_WRITER_STATE="WAIT_UDC"
            SERIAL_BEACON_REASON="udc_not_configured"
            diag_write_serial_beacon_state
            return 1
        fi
    fi

    op_err_rc=0
    diag_serial_open_fd_bounded || op_err_rc=$?
    if [ "${op_err_rc}" -ne 0 ]; then
        SERIAL_BEACON_WRITES_FAIL=$((SERIAL_BEACON_WRITES_FAIL + 1))
        SERIAL_BEACON_WRITER_STATE="WRITE_RETRY"
        SERIAL_BEACON_REASON="$(diag_serial_read_err_reason "${op_err_rc}")"
        diag_write_serial_beacon_state
        return 1
    fi

    bc_payload="$(printf 'CYBERDECK_SERIAL_ALIVE\r\nBUILD_ID=%s\r\nUPTIME=%s\r\n' "${BUILD_ID}" "${bc_uptime}")"
    bc_payload_len=$((${#bc_payload} + 2))
    if [ "${DEV_OK}" -eq 1 ]; then
        : > "${SERIAL_BEACON_ERR_FILE}" 2>/dev/null || true
    else
        : > "${SERIAL_BEACON_ERR_FILE}" || true
    fi
    bc_rc=0
    printf '%s\r\n' "${bc_payload}" >&3 2>"${SERIAL_BEACON_ERR_FILE}" || bc_rc=$?
    if [ "${bc_rc}" -eq 0 ]; then
        SERIAL_BEACON_WRITES_OK=$((SERIAL_BEACON_WRITES_OK + 1))
        SERIAL_BEACON_BYTES_WRITTEN=$((SERIAL_BEACON_BYTES_WRITTEN + bc_payload_len))
        SERIAL_BEACON_LAST_OK_UPTIME="${bc_uptime}"
        SERIAL_BEACON_WRITER_STATE="ACTIVE"
        SERIAL_BEACON_REASON="ok"
        # Optional bounded incremental log chunk (<= 1024 B) on the SAME persistent FD 3.
        if diag_serial_build_incremental_chunk && diag_find_cmd cat; then
            ch_rc=0
            cat -- "${SERIAL_CHUNK_FILE}" >&3 2>"${SERIAL_BEACON_ERR_FILE}" || ch_rc=$?
            if [ "${ch_rc}" -eq 0 ]; then
                SERIAL_BEACON_SENT_BYTES=$((SERIAL_BEACON_SENT_BYTES + SERIAL_CHUNK_LEN))
                SERIAL_BEACON_BYTES_WRITTEN=$((SERIAL_BEACON_BYTES_WRITTEN + SERIAL_CHUNK_LEN))
            else
                SERIAL_BEACON_PARTIAL_WRITES=$((SERIAL_BEACON_PARTIAL_WRITES + 1))
                SERIAL_BEACON_REASON="$(diag_serial_read_err_reason "${ch_rc}")"
                diag_serial_close_fd
            fi
        fi
    else
        SERIAL_BEACON_WRITES_FAIL=$((SERIAL_BEACON_WRITES_FAIL + 1))
        SERIAL_BEACON_WRITER_STATE="WRITE_RETRY"
        SERIAL_BEACON_REASON="$(diag_serial_read_err_reason "${bc_rc}")"
        diag_serial_close_fd
    fi
    diag_write_serial_beacon_state
    return 0
}

diag_serial_beacon_worker() {
    bc_stop=0
    trap 'bc_stop=1' TERM INT
    SERIAL_BEACON_WRITER_STATE="WAIT"
    SERIAL_BEACON_REASON="worker_started"
    diag_write_serial_beacon_state
    while [ "${bc_stop}" -eq 0 ] && [ ! -f "${SERIAL_BEACON_STOP_FILE}" ]; do
        diag_serial_beacon_emit_once || true
        if [ "${bc_stop}" -ne 0 ] || [ -f "${SERIAL_BEACON_STOP_FILE}" ]; then
            break
        fi
        if diag_find_cmd sleep; then
            if [ "${DEV_OK}" -eq 1 ]; then
                sleep "${SERIAL_BEACON_INTERVAL}" 2>/dev/null || break
            else
                sleep "${SERIAL_BEACON_INTERVAL}" || break
            fi
        else
            break
        fi
    done
    diag_serial_close_fd
    SERIAL_BEACON_WRITER_STATE="STOPPED"
    SERIAL_BEACON_REASON="worker_stopped"
    diag_write_serial_beacon_state
    exit 0
}

diag_stop_serial_beacon() {
    sb_pid="${SERIAL_BEACON_PID}"
    SERIAL_BEACON_PID=""
    if [ "${RUN_OK}" -eq 1 ]; then
        if [ "${DEV_OK}" -eq 1 ]; then
            : > "${SERIAL_BEACON_STOP_FILE}" 2>/dev/null || true
        else
            : > "${SERIAL_BEACON_STOP_FILE}" || true
        fi
    fi
    if [ -n "${sb_pid}" ]; then
        diag_stop_bg_pid_nowait "serial_beacon_worker" "${sb_pid}" 2
    fi
    if [ "${RUN_OK}" -eq 1 ] && [ -f "${SERIAL_BEACON_STOP_FILE}" ] && diag_find_cmd rm; then
        if [ "${DEV_OK}" -eq 1 ]; then
            rm -f "${SERIAL_BEACON_STOP_FILE}" 2>/dev/null || true
        else
            rm -f "${SERIAL_BEACON_STOP_FILE}" || true
        fi
    fi
}

diag_async_bounded_shutdown() {
    ab_reason="$1"
    diag_emit "SAFE_HALT reason=${ab_reason} pid=$$"
    if ! diag_is_pid1; then
        return 0
    fi
    if diag_find_cmd poweroff; then
        diag_emit "Invoking async bounded poweroff -f"
        if [ "${DEV_OK}" -eq 1 ]; then
            ( poweroff -f ) </dev/null >/dev/null 2>&1 &
        else
            ( poweroff -f ) &
        fi
        ab_pid=$!
        diag_wait_bg_pid_bounded_nowait "shutdown_poweroff" "${ab_pid}" 5
    fi
    if diag_find_cmd halt; then
        diag_emit "Invoking async bounded halt -f"
        if [ "${DEV_OK}" -eq 1 ]; then
            ( halt -f ) </dev/null >/dev/null 2>&1 &
        else
            ( halt -f ) &
        fi
        ab_pid=$!
        diag_wait_bg_pid_bounded_nowait "shutdown_halt" "${ab_pid}" 5
    fi
    if [ -w "${PROC_DIR}/sysrq-trigger" ]; then
        diag_emit "Requesting kernel poweroff via /proc/sysrq-trigger"
        if [ "${DEV_OK}" -eq 1 ]; then
            ( printf 'o\n' > "${PROC_DIR}/sysrq-trigger" 2>/dev/null || true ) </dev/null &
        else
            ( printf 'o\n' > "${PROC_DIR}/sysrq-trigger" || true ) &
        fi
        ab_pid=$!
        diag_wait_bg_pid_bounded_nowait "shutdown_sysrq" "${ab_pid}" 3
    fi
    if diag_find_cmd sleep; then
        if [ "${DEV_OK}" -eq 1 ]; then
            sleep 3 2>/dev/null || true
        else
            sleep 3 || true
        fi
    fi
    diag_emit "FATAL: clean poweroff/halt unavailable for PID 1 (reason=${ab_reason}); returning from PID 1"
    return 0
}

diag_write_usb_state() {
    ws_state="$1"
    ws_reason="$2"
    ws_udc="${3:-none}"
    ws_gstate="${4:-unavailable}"
    ws_stages="${5:-none}"
    ws_attempts="${6:-0}"
    [ "${RUN_OK}" -eq 1 ] || return 0
    tmp_state="${USB_STATE_FILE}.tmp.$$"
    if [ "${DEV_OK}" -eq 1 ]; then
        printf 'state=%s\nreason=%s\nudc=%s\ngadget_state=%s\nstages=%s\nattempts=%s\n' \
            "${ws_state}" "${ws_reason}" "${ws_udc}" "${ws_gstate}" "${ws_stages}" "${ws_attempts}" > "${tmp_state}" 2>/dev/null || return 0
        if diag_find_cmd mv; then
            mv -f "${tmp_state}" "${USB_STATE_FILE}" 2>/dev/null || true
        elif diag_find_cmd rm; then
            rm -f "${tmp_state}" 2>/dev/null || true
        fi
    else
        printf 'state=%s\nreason=%s\nudc=%s\ngadget_state=%s\nstages=%s\nattempts=%s\n' \
            "${ws_state}" "${ws_reason}" "${ws_udc}" "${ws_gstate}" "${ws_stages}" "${ws_attempts}" > "${tmp_state}" || return 0
        if diag_find_cmd mv; then
            mv -f "${tmp_state}" "${USB_STATE_FILE}" || true
        elif diag_find_cmd rm; then
            rm -f "${tmp_state}" || true
        fi
    fi
}

diag_read_usb_state_file() {
    ST_USB_STATE="WAIT"
    ST_USB_REASON="worker_not_reported"
    ST_USB_UDC="none"
    ST_USB_GADGET_STATE="unavailable"
    ST_USB_STAGES="none"
    ST_USB_ATTEMPTS="0"
    [ -r "${USB_STATE_FILE}" ] || return 0
    _cr="$(printf '\r')"
    while IFS='=' read -r st_k st_v || [ -n "${st_k}" ]; do
        st_k="${st_k%"${_cr}"}"
        st_v="${st_v%"${_cr}"}"
        case "${st_k}" in
            state) ST_USB_STATE="${st_v:-WAIT}" ;;
            reason) ST_USB_REASON="${st_v:-unknown}" ;;
            udc) ST_USB_UDC="${st_v:-none}" ;;
            gadget_state) ST_USB_GADGET_STATE="${st_v:-unavailable}" ;;
            stages) ST_USB_STAGES="${st_v:-none}" ;;
            attempts) ST_USB_ATTEMPTS="${st_v:-0}" ;;
        esac
    done < "${USB_STATE_FILE}"
}

diag_usb_append_stage_tag() {
    new_tag="$1"
    case ",${USB_STAGES_LIST}," in
        *,"${new_tag}",*) ;;
        *)
            if [ -z "${USB_STAGES_LIST}" ]; then
                USB_STAGES_LIST="${new_tag}"
            else
                USB_STAGES_LIST="${USB_STAGES_LIST},${new_tag}"
            fi
            ;;
    esac
}

diag_usb_record_stage() {
    st_num="$1"
    st_key="$2"
    st_tag="$3"
    st_msg="$4"
    diag_usb_append_stage_tag "${st_tag}"
    st_prev=""
    case "${st_num}" in
        06) st_prev="${USB_S06_KEY}"; USB_S06_KEY="${st_key}" ;;
        07) st_prev="${USB_S07_KEY}"; USB_S07_KEY="${st_key}" ;;
        08) st_prev="${USB_S08_KEY}"; USB_S08_KEY="${st_key}" ;;
        09) st_prev="${USB_S09_KEY}"; USB_S09_KEY="${st_key}" ;;
    esac
    if [ "${st_prev}" != "${st_key}" ]; then
        diag_emit_stage "${st_msg}"
    fi
}

diag_collect_hw_snapshot_to_file() {
    # Runs potentially blocking sysfs/debugfs/input reads and writes atomically to HW_SNAPSHOT_FILE.
    [ "${RUN_OK}" -eq 1 ] || return 0
    tmp_snap="${HW_SNAPSHOT_FILE}.tmp.$$"
    if [ "${DEV_OK}" -eq 1 ]; then
        : > "${tmp_snap}" 2>/dev/null || return 0
    else
        : > "${tmp_snap}" || return 0
    fi

    # Clock provider summary (debugfs if mounted/readable)
    if [ -r "${SYS_DIR}/kernel/debug/clk/clk_summary" ] && diag_find_cmd wc; then
        if [ "${DEV_OK}" -eq 1 ]; then
            clk_cnt="$(wc -l < "${SYS_DIR}/kernel/debug/clk/clk_summary" 2>/dev/null || printf 'ERR')"
        else
            clk_cnt="$(wc -l < "${SYS_DIR}/kernel/debug/clk/clk_summary" || printf 'ERR')"
        fi
        printf 'line=hb_clk_summary_lines: %s\n' "${clk_cnt}" >> "${tmp_snap}"
    else
        printf 'line=hb_clk_summary_lines: UNAVAILABLE\n' >> "${tmp_snap}"
    fi

    # Deferred devices list (debugfs if readable)
    if [ -r "${SYS_DIR}/kernel/debug/devices_deferred" ]; then
        def_count=0
        _cr="$(printf '\r')"
        while IFS= read -r def_line || [ -n "${def_line}" ]; do
            def_line="${def_line%"${_cr}"}"
            [ -n "${def_line}" ] || continue
            def_count=$((def_count + 1))
            if [ "${def_count}" -le 12 ]; then
                printf 'line=hb_deferred: %s\n' "${def_line}" >> "${tmp_snap}"
            fi
        done < "${SYS_DIR}/kernel/debug/devices_deferred"
        printf 'line=hb_deferred_count: %s\n' "${def_count}" >> "${tmp_snap}"
    else
        printf 'line=hb_deferred_count: UNAVAILABLE\n' >> "${tmp_snap}"
    fi

    # USB UDC enumeration
    hb_udc_found=0
    for hb_udc in "${SYS_DIR}"/class/udc/*; do
        [ -d "${hb_udc}" ] || continue
        hb_udc_found=1
        hb_ust="$(diag_read_sanitized_single_line "${hb_udc}/state")"
        printf 'line=hb_usb_udc: %s state=%s\n' "${hb_udc##*/}" "${hb_ust}" >> "${tmp_snap}"
    done
    [ "${hb_udc_found}" -eq 1 ] || printf 'line=hb_usb_udc: NONE\n' >> "${tmp_snap}"

    # DRM connectors & framebuffers
    hb_drm_found=0
    for hb_drm in "${SYS_DIR}"/class/drm/card*; do
        [ -d "${hb_drm}" ] || continue
        hb_drm_found=1
        hb_dst="$(diag_read_sanitized_single_line "${hb_drm}/status")"
        printf 'line=hb_drm: %s status=%s\n' "${hb_drm##*/}" "${hb_dst}" >> "${tmp_snap}"
    done
    [ "${hb_drm_found}" -eq 1 ] || printf 'line=hb_drm: NONE\n' >> "${tmp_snap}"

    hb_fb_found=0
    for hb_fb in "${SYS_DIR}"/class/graphics/fb*; do
        [ -d "${hb_fb}" ] || continue
        hb_fb_found=1
        hb_fsz="$(diag_read_sanitized_single_line "${hb_fb}/virtual_size")"
        printf 'line=hb_fb: %s virtual_size=%s\n' "${hb_fb##*/}" "${hb_fsz}" >> "${tmp_snap}"
    done
    [ "${hb_fb_found}" -eq 1 ] || printf 'line=hb_fb: NONE\n' >> "${tmp_snap}"

    # Input device count & touchscreen discovery
    if [ -r "${PROC_DIR}/bus/input/devices" ]; then
        hb_in=0
        hb_touch=""
        _cr="$(printf '\r')"
        while IFS= read -r hb_in_line || [ -n "${hb_in_line}" ]; do
            hb_in_line="${hb_in_line%"${_cr}"}"
            case "${hb_in_line}" in
                N:\ Name=*)
                    hb_in=$((hb_in + 1))
                    case "${hb_in_line}" in
                        *goodix*|*Goodix*|*touch*|*Touch*|*-ts*|*_ts*)
                            ts_val="${hb_in_line#N: Name=}"
                            if [ -z "${hb_touch}" ]; then
                                hb_touch="${ts_val}"
                            else
                                hb_touch="${hb_touch},${ts_val}"
                            fi
                            ;;
                    esac
                    ;;
            esac
        done < "${PROC_DIR}/bus/input/devices"
        printf 'line=hb_touchscreen: %s\n' "${hb_touch:-NONE}" >> "${tmp_snap}"
        printf 'line=hb_input_count: %s\n' "${hb_in}" >> "${tmp_snap}"
    else
        printf 'line=hb_touchscreen: UNAVAILABLE\n' >> "${tmp_snap}"
        printf 'line=hb_input_count: UNAVAILABLE\n' >> "${tmp_snap}"
    fi

    if diag_find_cmd mv; then
        if [ "${DEV_OK}" -eq 1 ]; then
            mv -f "${tmp_snap}" "${HW_SNAPSHOT_FILE}" 2>/dev/null || true
        else
            mv -f "${tmp_snap}" "${HW_SNAPSHOT_FILE}" || true
        fi
    elif diag_find_cmd rm; then
        if [ "${DEV_OK}" -eq 1 ]; then
            rm -f "${tmp_snap}" 2>/dev/null || true
        else
            rm -f "${tmp_snap}" || true
        fi
    fi
}

diag_emit_hw_snapshot_from_file() {
    [ -r "${HW_SNAPSHOT_FILE}" ] || return 0
    _cr="$(printf '\r')"
    while IFS='=' read -r sn_k sn_v || [ -n "${sn_k}" ]; do
        sn_k="${sn_k%"${_cr}"}"
        sn_v="${sn_v%"${_cr}"}"
        if [ "${sn_k}" = "line" ] && [ -n "${sn_v}" ]; then
            diag_emit "${sn_v}"
        fi
    done < "${HW_SNAPSHOT_FILE}"
}

diag_spawn_hw_snapshot_worker() {
    if [ -n "${HW_SNAPSHOT_PID}" ]; then
        snap_alive=0
        if [ "${DEV_OK}" -eq 1 ]; then
            kill -0 "${HW_SNAPSHOT_PID}" 2>/dev/null && snap_alive=1
        else
            kill -0 "${HW_SNAPSHOT_PID}" && snap_alive=1
        fi
        if [ "${snap_alive}" -eq 1 ]; then
            diag_emit "hw_snapshot=BUSY_OR_DSTATE pid=${HW_SNAPSHOT_PID}"
            return 0
        fi
        HW_SNAPSHOT_PID=""
    fi
    if [ "${DEV_OK}" -eq 1 ]; then
        ( diag_collect_hw_snapshot_to_file ) </dev/null &
    else
        ( diag_collect_hw_snapshot_to_file ) &
    fi
    HW_SNAPSHOT_PID=$!
}

diag_hw_probes_worker() {
    # Isolated background worker for one-shot hardware discovery probes.
    # A D-state hang in sysfs/debugfs/dmesg/display/input/power/thermal never blocks PID 1.
    [ "${RUN_OK}" -eq 1 ] || exit 0
    tmp_probes="${HW_PROBES_LOG}.tmp.$$"
    if [ "${DEV_OK}" -eq 1 ]; then
        : > "${tmp_probes}" 2>/dev/null || exit 0
    else
        : > "${tmp_probes}" || exit 0
    fi
    orig_log="${LOG_FILE}"
    orig_console="${CONSOLE_OK}"
    LOG_FILE="${tmp_probes}"
    CONSOLE_OK=0

    if [ "${DEV_OK}" -eq 1 ]; then
        diag_emit "kernel_release: $(uname -r 2>/dev/null || printf 'UNAVAILABLE')"
        diag_emit "kernel_arch: $(uname -m 2>/dev/null || printf 'UNAVAILABLE')"
    else
        diag_emit "kernel_release: $(uname -r || printf 'UNAVAILABLE')"
        diag_emit "kernel_arch: $(uname -m || printf 'UNAVAILABLE')"
    fi
    diag_emit "kernel_version: $(diag_read_sanitized_single_line "${PROC_DIR}/version")"
    diag_emit "dt_model: $(diag_read_sanitized_single_line "${PROC_DIR}/device-tree/model")"
    diag_emit "dt_compatible: $(diag_read_sanitized_single_line "${PROC_DIR}/device-tree/compatible")"

    diag_log_cmdline_redacted
    diag_log_meminfo
    diag_log_cpuinfo_safe
    diag_log_consoles
    diag_log_display_and_input
    diag_log_usb_power_thermal
    diag_log_block_devices_readonly
    diag_log_mounts
    diag_log_dmesg_tail

    diag_emit "CYBERDECK_DIAG_COMPLETE"
    diag_emit "No block devices were mounted or modified."

    LOG_FILE="${orig_log}"
    CONSOLE_OK="${orig_console}"
    if diag_find_cmd mv; then
        if [ "${DEV_OK}" -eq 1 ]; then
            mv -f "${tmp_probes}" "${HW_PROBES_LOG}" 2>/dev/null || true
        else
            mv -f "${tmp_probes}" "${HW_PROBES_LOG}" || true
        fi
    fi
    diag_emit "hw_probes: READY file=${HW_PROBES_LOG}"
    exit 0
}

# Pure /proc + tmpfs heartbeat emitter (ZERO sysfs/debugfs/dmesg/USB blocking reads).
diag_log_heartbeat_pure_proc() {
    hb_sec="$1"
    if [ $# -ge 2 ]; then
        hb_cnt="$2"
    else
        HB_COUNT=$((HB_COUNT + 1))
        hb_cnt="${HB_COUNT}"
    fi
    hb_uptime="UNAVAILABLE"
    if [ -r "${PROC_DIR}/uptime" ]; then
        hb_uptime="$(diag_read_sanitized_single_line "${PROC_DIR}/uptime")"
    fi
    diag_emit "HEARTBEAT t=${hb_sec}s hb_count=${hb_cnt} build_id=${BUILD_ID} boot_id=${BOOT_ID} uptime='${hb_uptime}'"

    # RAM summary
    hb_mem_total="UNAVAILABLE"
    hb_mem_avail="UNAVAILABLE"
    hb_mem_free="UNAVAILABLE"
    if [ -r "${PROC_DIR}/meminfo" ]; then
        _cr="$(printf '\r')"
        while IFS= read -r hb_mline || [ -n "${hb_mline}" ]; do
            hb_mline="${hb_mline%"${_cr}"}"
            case "${hb_mline}" in
                MemTotal:*) hb_mem_total="${hb_mline#MemTotal:}" ;;
                MemAvailable:*) hb_mem_avail="${hb_mline#MemAvailable:}" ;;
                MemFree:*) hb_mem_free="${hb_mline#MemFree:}" ;;
            esac
        done < "${PROC_DIR}/meminfo"
        hb_mem_total="${hb_mem_total#"${hb_mem_total%%[![:space:]]*}"}"
        hb_mem_avail="${hb_mem_avail#"${hb_mem_avail%%[![:space:]]*}"}"
        hb_mem_free="${hb_mem_free#"${hb_mem_free%%[![:space:]]*}"}"
    fi
    diag_emit "hb_ram: total='${hb_mem_total}' avail='${hb_mem_avail}' free='${hb_mem_free}'"

    # CPU count
    if [ -r "${PROC_DIR}/cpuinfo" ]; then
        hb_cpus=0
        while IFS= read -r hb_cline || [ -n "${hb_cline}" ]; do
            case "${hb_cline}" in
                processor*:*) hb_cpus=$((hb_cpus + 1)) ;;
            esac
        done < "${PROC_DIR}/cpuinfo"
        diag_emit "hb_cpu_count: ${hb_cpus}"
    else
        diag_emit "hb_cpu_count: UNAVAILABLE"
    fi

    # Background USB worker state (tmpfs only; never blocks on USB)
    diag_read_usb_state_file
    diag_emit "hb_usb_diag: state=${ST_USB_STATE} udc=${ST_USB_UDC} gadget_state=${ST_USB_GADGET_STATE} reason=${ST_USB_REASON} stages=${ST_USB_STAGES} attempts=${ST_USB_ATTEMPTS}"

    # Serial beacon state (optional diagnostic; tmpfs only; never blocks PID 1)
    diag_read_serial_beacon_state
    diag_emit "hb_serial_beacon: writer_state=${BEACON_WRITER_STATE} last_ok_uptime=${BEACON_LAST_OK_UPTIME} bytes_written=${BEACON_BYTES_WRITTEN} sent_bytes=${BEACON_SENT_BYTES} writes_ok=${BEACON_WRITES_OK} writes_fail=${BEACON_WRITES_FAIL} partial_writes=${BEACON_PARTIAL_WRITES} tty_present=${BEACON_TTY_PRESENT} tty_mode=${BEACON_TTY_MODE} reason=${BEACON_REASON}"

    # Per-probe isolation states (tmpfs only; shows which probe is blocked)
    diag_emit_probe_summary

    # Latest background hardware snapshot (tmpfs only; never blocks on sysfs/debugfs)
    diag_emit_hw_snapshot_from_file
}

diag_log_heartbeat_snapshot() {
    hb_sec="$1"
    if [ $# -ge 2 ]; then
        hb_cnt="$2"
    else
        HB_COUNT=$((HB_COUNT + 1))
        hb_cnt="${HB_COUNT}"
    fi
    diag_collect_hw_snapshot_to_file
    diag_log_heartbeat_pure_proc "${hb_sec}" "${hb_cnt}"
}

diag_read_sanitized_single_line() {
    target_path="$1"
    if [ ! -r "${target_path}" ]; then
        printf '%s' "UNAVAILABLE"
        return 0
    fi
    if diag_find_cmd tr; then
        if [ "${DEV_OK}" -eq 1 ]; then
            tr '\000\r\n' '   ' < "${target_path}" 2>/dev/null || printf '%s' "UNREADABLE"
        else
            tr '\000\r\n' '   ' < "${target_path}" || printf '%s' "UNREADABLE"
        fi
    else
        IFS= read -r first_line < "${target_path}" || first_line="UNREADABLE"
        printf '%s' "${first_line}"
    fi
}

# Mount a non-/dev pseudo-filesystem verifying actual mount type in /proc/mounts.
# Never redirects to /dev/null before DEV_OK=1.
diag_mount_pseudo() {
    mp="$1"
    fstype="$2"
    opts="$3"

    if [ ! -d "${mp}" ]; then
        if ! diag_find_cmd mkdir; then
            FATAL_REASON="mkdir_missing_${fstype}"
            return 1
        fi
        if ! mkdir -p "${mp}"; then
            FATAL_REASON="mkdir_failed_${fstype}"
            return 1
        fi
    fi

    if diag_is_mounted_fstype "${mp}" "${fstype}"; then
        return 0
    fi

    if ! diag_find_cmd mount; then
        FATAL_REASON="mount_command_missing_${fstype}"
        return 1
    fi

    if ! mount -t "${fstype}" -o "${opts}" "${fstype}" "${mp}"; then
        FATAL_REASON="mount_failed_${fstype}"
        return 1
    fi

    # Verify /proc/mounts actually reports the expected filesystem type when /proc/mounts is readable.
    if [ -r "${PROC_DIR}/mounts" ] && ! diag_is_mounted_fstype "${mp}" "${fstype}"; then
        FATAL_REASON="mount_type_mismatch_${fstype}"
        return 1
    fi
    return 0
}

# Mount devtmpfs on /dev safely:
#   - NEVER redirects to /dev/null before mount & verification succeed.
#   - NEVER uses `[ -e /dev/null ]` as a mount sentinel (a regular file there must NOT skip mounting).
#   - Verifies actual fstype == devtmpfs in /proc/mounts AND `/dev/null` is a character device.
diag_mount_devtmpfs() {
    DEV_OK=0
    if [ ! -d "${DEV_DIR}" ]; then
        if ! diag_find_cmd mkdir; then
            FATAL_REASON="mkdir_missing_devtmpfs"
            return 1
        fi
        if ! mkdir -p "${DEV_DIR}"; then
            FATAL_REASON="mkdir_failed_devtmpfs"
            return 1
        fi
    fi

    if diag_is_mounted_fstype "${DEV_DIR}" devtmpfs; then
        if ! diag_is_char_dev "${DEV_NULL}"; then
            FATAL_REASON="dev_null_not_char_on_devtmpfs"
            return 1
        fi
        DEV_OK=1
        return 0
    fi

    if ! diag_find_cmd mount; then
        FATAL_REASON="mount_command_missing_devtmpfs"
        return 1
    fi

    # Mount devtmpfs directly over /dev (covers any bogus pre-existing regular file at /dev/null).
    if ! mount -t devtmpfs -o "nosuid,noexec,mode=0755" devtmpfs "${DEV_DIR}"; then
        FATAL_REASON="mount_failed_devtmpfs"
        return 1
    fi

    if ! diag_is_mounted_fstype "${DEV_DIR}" devtmpfs; then
        FATAL_REASON="devtmpfs_fstype_verify_failed"
        return 1
    fi

    if ! diag_is_char_dev "${DEV_NULL}"; then
        FATAL_REASON="dev_null_not_char_device"
        return 1
    fi

    DEV_OK=1
    return 0
}

diag_setup_console() {
    if [ "${DEV_OK}" -eq 1 ] && diag_is_char_dev "${DEV_CONSOLE}"; then
        if exec <"${DEV_CONSOLE}" >"${DEV_CONSOLE}" 2>&1; then
            CONSOLE_OK=1
            return 0
        fi
    fi
    if [ "${DEV_OK}" -eq 1 ]; then
        if printf '' >&1 2>/dev/null; then
            CONSOLE_OK=1
            return 0
        fi
    fi
    CONSOLE_OK=0
    return 1
}

diag_check_required_applets() {
    missing_applets=""
    for applet in ${REQUIRED_APPLETS}; do
        if ! diag_find_cmd "${applet}"; then
            if [ -z "${missing_applets}" ]; then
                missing_applets="${applet}"
            else
                missing_applets="${missing_applets},${applet}"
            fi
        fi
    done
    if [ -z "${missing_applets}" ]; then
        diag_emit "applets_check: PASS (all required applets present)"
    else
        diag_emit "applets_check: MISSING (${missing_applets})"
    fi
}

diag_stop_bg_pid_nowait() {
    bg_label="$1"
    bg_pid="$2"
    bg_max_tries="${3:-2}"
    [ -n "${bg_pid}" ] || return 0
    if [ "${DEV_OK}" -eq 1 ]; then
        kill -TERM "${bg_pid}" 2>/dev/null || true
    else
        kill -TERM "${bg_pid}" || true
    fi
    bg_tries=0
    while [ "${bg_tries}" -lt "${bg_max_tries}" ]; do
        if [ "${DEV_OK}" -eq 1 ]; then
            kill -0 "${bg_pid}" 2>/dev/null || break
        else
            kill -0 "${bg_pid}" || break
        fi
        if diag_find_cmd sleep; then
            if [ "${DEV_OK}" -eq 1 ]; then
                sleep 1 2>/dev/null || break
            else
                sleep 1 || break
            fi
        else
            break
        fi
        bg_tries=$((bg_tries + 1))
    done
    if [ "${DEV_OK}" -eq 1 ]; then
        if kill -0 "${bg_pid}" 2>/dev/null; then
            kill -KILL "${bg_pid}" 2>/dev/null || true
            diag_emit "${bg_label}: KILL_SENT_NO_WAIT pid=${bg_pid}"
        else
            diag_emit "${bg_label}: STOPPED pid=${bg_pid}"
        fi
    else
        if kill -0 "${bg_pid}"; then
            kill -KILL "${bg_pid}" || true
            diag_emit "${bg_label}: KILL_SENT_NO_WAIT pid=${bg_pid}"
        else
            diag_emit "${bg_label}: STOPPED pid=${bg_pid}"
        fi
    fi
}

diag_wait_bg_pid_bounded_nowait() {
    wb_label="$1"
    wb_pid="$2"
    wb_max_tries="${3:-2}"
    [ -n "${wb_pid}" ] || return 0
    wb_tries=0
    while [ "${wb_tries}" -lt "${wb_max_tries}" ]; do
        if [ "${DEV_OK}" -eq 1 ]; then
            kill -0 "${wb_pid}" 2>/dev/null || break
        else
            kill -0 "${wb_pid}" || break
        fi
        if diag_find_cmd sleep; then
            if [ "${DEV_OK}" -eq 1 ]; then
                sleep 1 2>/dev/null || break
            else
                sleep 1 || break
            fi
        else
            break
        fi
        wb_tries=$((wb_tries + 1))
    done
    if [ "${DEV_OK}" -eq 1 ]; then
        if kill -0 "${wb_pid}" 2>/dev/null; then
            kill -KILL "${wb_pid}" 2>/dev/null || true
            diag_emit "${wb_label}: KILL_SENT_NO_WAIT pid=${wb_pid}"
        else
            diag_emit "${wb_label}: COMPLETED pid=${wb_pid}"
        fi
    else
        if kill -0 "${wb_pid}"; then
            kill -KILL "${wb_pid}" || true
            diag_emit "${wb_label}: KILL_SENT_NO_WAIT pid=${wb_pid}"
        else
            diag_emit "${wb_label}: COMPLETED pid=${wb_pid}"
        fi
    fi
}

diag_safe_halt() {
    exit_code="$1"
    reason="$2"

    diag_flush_early_buffers
    if [ -n "${SERIAL_BEACON_PID}" ]; then
        diag_stop_serial_beacon
    fi
    if [ -n "${USB_WORKER_PID}" ]; then
        diag_stop_usb_worker
    fi
    if [ -n "${HW_PROBES_PID}" ]; then
        diag_stop_bg_pid_nowait "hw_probes_worker" "${HW_PROBES_PID}" 2
        HW_PROBES_PID=""
    fi
    if [ -n "${HW_SNAPSHOT_PID}" ]; then
        diag_stop_bg_pid_nowait "hw_snapshot_worker" "${HW_SNAPSHOT_PID}" 2
        HW_SNAPSHOT_PID=""
    fi
    for sh_probe in ${PROBE_NAMES}; do
        sh_ppid="$(diag_probe_get_pid "${sh_probe}")"
        if [ -n "${sh_ppid}" ]; then
            diag_stop_bg_pid_nowait "probe_${sh_probe}" "${sh_ppid}" 1
            diag_probe_set_tracking "${sh_probe}" "" "0"
        fi
    done
    if [ "${SHUTDOWN_EMITTED}" -ne 1 ]; then
        SHUTDOWN_EMITTED=1
        diag_emit "CD_DIAG_SHUTDOWN build_id=${BUILD_ID} boot_id=${BOOT_ID} reason=${reason}"
    fi
    diag_emit "SAFE_HALT reason=${reason} pid=$$"

    if ! diag_is_pid1; then
        exit "${exit_code}"
    fi

    if diag_find_cmd poweroff; then
        diag_emit "Invoking poweroff -f"
        if [ "${DEV_OK}" -eq 1 ]; then
            poweroff -f 2>/dev/null || true
        else
            poweroff -f || true
        fi
    fi
    if diag_find_cmd halt; then
        diag_emit "Invoking halt -f"
        if [ "${DEV_OK}" -eq 1 ]; then
            halt -f 2>/dev/null || true
        else
            halt -f || true
        fi
    fi
    if [ -w "${PROC_DIR}/sysrq-trigger" ]; then
        diag_emit "Requesting kernel poweroff via /proc/sysrq-trigger"
        if [ "${DEV_OK}" -eq 1 ]; then
            printf 'o\n' > "${PROC_DIR}/sysrq-trigger" 2>/dev/null || true
        else
            printf 'o\n' > "${PROC_DIR}/sysrq-trigger" || true
        fi
    fi

    if diag_find_cmd sleep; then
        if [ "${DEV_OK}" -eq 1 ]; then
            sleep 5 2>/dev/null || true
        else
            sleep 5 || true
        fi
    fi
    diag_emit "FATAL: clean poweroff/halt unavailable for PID 1 (reason=${reason}); exiting ${exit_code}"
    exit "${exit_code}"
}

diag_log_cmdline_redacted() {
    if [ ! -r "${PROC_DIR}/cmdline" ]; then
        diag_emit "cmdline: UNAVAILABLE"
        return 0
    fi
    raw_cmdline="$(diag_read_sanitized_single_line "${PROC_DIR}/cmdline")"
    if diag_find_cmd sed; then
        redacted="$(printf '%s\n' "${raw_cmdline}" | sed 's/\([Ss][Ee][Rr][Ii][Aa][Ll][Nn][Oo]=\)[^ ]*/\1REDACTED/g; s/\(macaddr=\)[^ ]*/\1REDACTED/g; s/\(wifi_mac=\)[^ ]*/\1REDACTED/g')"
        diag_emit "cmdline: ${redacted}"
    else
        diag_emit "cmdline: REDACTED_NO_SED_AVAILABLE"
    fi
}

diag_log_meminfo() {
    if [ ! -r "${PROC_DIR}/meminfo" ]; then
        diag_emit "meminfo: UNAVAILABLE"
        return 0
    fi
    while IFS= read -r mem_line || [ -n "${mem_line}" ]; do
        case "${mem_line}" in
            MemTotal:*|MemFree:*|MemAvailable:*|Buffers:*|Cached:*)
                diag_emit "meminfo: ${mem_line}"
                ;;
        esac
    done < "${PROC_DIR}/meminfo"
}

diag_log_cpuinfo_safe() {
    if [ ! -r "${PROC_DIR}/cpuinfo" ]; then
        diag_emit "cpuinfo: UNAVAILABLE"
        return 0
    fi
    cpu_count=0
    while IFS= read -r cpu_line || [ -n "${cpu_line}" ]; do
        case "${cpu_line}" in
            processor*:* )
                cpu_count=$((cpu_count + 1))
                ;;
            Hardware*:*|model\ name*:*|CPU\ architecture*:*|CPU\ part*:*)
                diag_emit "cpuinfo: ${cpu_line}"
                ;;
            Serial*:*)
                ;;
        esac
    done < "${PROC_DIR}/cpuinfo"
    diag_emit "cpuinfo_logical_count: ${cpu_count}"
}

diag_log_block_devices_readonly() {
    diag_emit "storage_policy: INTERNAL_EMMC_AND_ALL_BLOCK_DEVICES_KEPT_UNMOUNTED"
    if [ -r "${PROC_DIR}/partitions" ]; then
        while IFS= read -r part_line || [ -n "${part_line}" ]; do
            [ -n "${part_line}" ] || continue
            diag_emit "proc_partitions: ${part_line}"
        done < "${PROC_DIR}/partitions"
    else
        diag_emit "proc_partitions: UNAVAILABLE"
    fi

    found_blk=0
    for blk_dir in "${SYS_DIR}"/block/*; do
        [ -d "${blk_dir}" ] || continue
        found_blk=1
        blk_name="${blk_dir##*/}"
        blk_size="UNAVAILABLE"
        if [ -r "${blk_dir}/size" ]; then
            blk_size="$(diag_read_sanitized_single_line "${blk_dir}/size")"
        fi
        diag_emit "sys_block: ${blk_name} sectors=${blk_size} (UNMOUNTED)"
    done
    if [ "${found_blk}" -eq 0 ]; then
        diag_emit "sys_block: NONE_DETECTED"
    fi
}

diag_log_consoles() {
    for dev_node in "${DEV_DIR}/console" "${DEV_DIR}/tty0" "${DEV_DIR}/ttyS0" "${DEV_DIR}/ttyMSM0" "${DEV_DIR}/ttyGS0"; do
        if diag_is_char_dev "${dev_node}"; then
            diag_emit "console_node: ${dev_node} PRESENT"
        fi
    done
}

diag_log_display_and_input() {
    for fb_dir in "${SYS_DIR}"/class/graphics/fb*; do
        [ -d "${fb_dir}" ] || continue
        fb_name="${fb_dir##*/}"
        fb_mode="$(diag_read_sanitized_single_line "${fb_dir}/virtual_size")"
        diag_emit "framebuffer: ${fb_name} virtual_size=${fb_mode}"
    done
    for drm_dir in "${SYS_DIR}"/class/drm/card*; do
        [ -d "${drm_dir}" ] || continue
        drm_name="${drm_dir##*/}"
        drm_status="$(diag_read_sanitized_single_line "${drm_dir}/status")"
        diag_emit "drm: ${drm_name} status=${drm_status}"
    done
    if [ -r "${PROC_DIR}/bus/input/devices" ]; then
        while IFS= read -r in_line || [ -n "${in_line}" ]; do
            case "${in_line}" in
                N:\ Name=*|H:\ Handlers=*)
                    diag_emit "input: ${in_line}"
                    ;;
            esac
        done < "${PROC_DIR}/bus/input/devices"
    fi
}

diag_log_usb_power_thermal() {
    found_udc=0
    for udc_dir in "${SYS_DIR}"/class/udc/*; do
        [ -d "${udc_dir}" ] || continue
        found_udc=1
        udc_name="${udc_dir##*/}"
        udc_state="$(diag_read_sanitized_single_line "${udc_dir}/state")"
        diag_emit "usb_udc: ${udc_name} state=${udc_state}"
    done
    if [ "${found_udc}" -eq 0 ]; then
        diag_emit "usb_udc: NONE_DETECTED"
    fi
    for ps_dir in "${SYS_DIR}"/class/power_supply/*; do
        [ -d "${ps_dir}" ] || continue
        ps_name="${ps_dir##*/}"
        ps_type="$(diag_read_sanitized_single_line "${ps_dir}/type")"
        ps_cap="$(diag_read_sanitized_single_line "${ps_dir}/capacity")"
        ps_stat="$(diag_read_sanitized_single_line "${ps_dir}/status")"
        diag_emit "power_supply: ${ps_name} type=${ps_type} capacity=${ps_cap} status=${ps_stat}"
    done
    for th_dir in "${SYS_DIR}"/class/thermal/thermal_zone*; do
        [ -d "${th_dir}" ] || continue
        th_name="${th_dir##*/}"
        th_type="$(diag_read_sanitized_single_line "${th_dir}/type")"
        th_temp="$(diag_read_sanitized_single_line "${th_dir}/temp")"
        diag_emit "thermal: ${th_name} type=${th_type} temp_mc=${th_temp}"
    done
}

diag_log_dmesg_tail() {
    if ! diag_find_cmd dmesg; then
        diag_emit "dmesg: UNAVAILABLE"
        return 0
    fi
    if diag_find_cmd tail && diag_find_cmd sed; then
        dmesg 2>/dev/null | tail -n 40 | sed 's/\([Ss][Ee][Rr][Ii][Aa][Ll][Nn][Oo]=\)[^ ]*/\1REDACTED/g; s/\(macaddr=\)[^ ]*/\1REDACTED/g' | while IFS= read -r dm_line || [ -n "${dm_line}" ]; do
            diag_emit "dmesg: ${dm_line}"
        done
    else
        diag_emit "dmesg: SKIPPED_MISSING_TAIL_OR_SED"
    fi
}

diag_log_mounts() {
    if [ ! -r "${PROC_DIR}/mounts" ]; then
        diag_emit "proc_mounts: UNAVAILABLE"
        return 0
    fi
    while IFS= read -r mnt_line || [ -n "${mnt_line}" ]; do
        [ -n "${mnt_line}" ] || continue
        diag_emit "proc_mounts: ${mnt_line}"
    done < "${PROC_DIR}/mounts"
}

diag_parse_timeout() {
    timeout_val="${DIAG_TIMEOUT_DEFAULT}"
    if [ -r "${PROC_DIR}/cmdline" ]; then
        raw_cmd="$(diag_read_sanitized_single_line "${PROC_DIR}/cmdline")"
        for tok in ${raw_cmd}; do
            case "${tok}" in
                cyberdeck.diag_timeout=*)
                    cand="${tok#cyberdeck.diag_timeout=}"
                    case "${cand}" in
                        ''|*[!0-9]*)
                            diag_emit "diag_timeout: INVALID (${cand}); using default ${DIAG_TIMEOUT_DEFAULT}s"
                            timeout_val="${DIAG_TIMEOUT_DEFAULT}"
                            ;;
                        *)
                            if [ "${cand}" -lt "${DIAG_TIMEOUT_MIN}" ]; then
                                diag_emit "diag_timeout: CLAMPED ${cand}s -> ${DIAG_TIMEOUT_MIN}s"
                                timeout_val="${DIAG_TIMEOUT_MIN}"
                            elif [ "${cand}" -gt "${DIAG_TIMEOUT_MAX}" ]; then
                                diag_emit "diag_timeout: CLAMPED ${cand}s -> ${DIAG_TIMEOUT_MAX}s"
                                timeout_val="${DIAG_TIMEOUT_MAX}"
                            else
                                timeout_val="${cand}"
                            fi
                            ;;
                    esac
                    ;;
            esac
        done
    fi
    DIAG_TIMEOUT="${timeout_val}"
    diag_emit "diag_timeout_seconds: ${DIAG_TIMEOUT}"
}

diag_usb_cdc_setup() {
    # Strictly write-only CDC-ACM log stream (NO getty, NO sh, NO stdin read, NO telnetd/httpd/sshd).
    USB_ATTEMPTS=$((USB_ATTEMPTS + 1))
    USB_STATE="WAIT"
    USB_REASON="checking"

    if [ ! -d "${CONFIGFS_DIR}" ]; then
        USB_STATE="FAILED"
        USB_REASON="configfs_dir_missing"
        diag_usb_record_stage "06" "FAIL:${USB_REASON}" "06_FAIL:${USB_REASON}" "CD_STAGE_06_CONFIGFS_READY_FAIL reason=${USB_REASON}"
        diag_write_usb_state "${USB_STATE}" "${USB_REASON}" "none" "unavailable" "${USB_STAGES_LIST}" "${USB_ATTEMPTS}"
        diag_emit "usb_diag: FAILED (${USB_REASON})"
        return 1
    fi
    if ! diag_is_mounted_fstype "${CONFIGFS_DIR}" configfs; then
        if ! diag_find_cmd mount; then
            USB_STATE="FAILED"
            USB_REASON="mount_command_missing_configfs"
            diag_usb_record_stage "06" "FAIL:${USB_REASON}" "06_FAIL:${USB_REASON}" "CD_STAGE_06_CONFIGFS_READY_FAIL reason=${USB_REASON}"
            diag_write_usb_state "${USB_STATE}" "${USB_REASON}" "none" "unavailable" "${USB_STAGES_LIST}" "${USB_ATTEMPTS}"
            diag_emit "usb_diag: FAILED (${USB_REASON})"
            return 1
        fi
        if [ "${DEV_OK}" -eq 1 ]; then
            mount_ok=0
            mount -t configfs -o nodev,noexec,nosuid configfs "${CONFIGFS_DIR}" 2>/dev/null && mount_ok=1
        else
            mount_ok=0
            mount -t configfs -o nodev,noexec,nosuid configfs "${CONFIGFS_DIR}" && mount_ok=1
        fi
        if [ "${mount_ok}" -ne 1 ]; then
            USB_STATE="FAILED"
            USB_REASON="configfs_mount_failed"
            diag_usb_record_stage "06" "FAIL:${USB_REASON}" "06_FAIL:${USB_REASON}" "CD_STAGE_06_CONFIGFS_READY_FAIL reason=${USB_REASON}"
            diag_write_usb_state "${USB_STATE}" "${USB_REASON}" "none" "unavailable" "${USB_STAGES_LIST}" "${USB_ATTEMPTS}"
            diag_emit "usb_diag: FAILED (${USB_REASON})"
            return 1
        fi
    fi
    if [ ! -d "${CONFIGFS_DIR}/usb_gadget" ]; then
        USB_STATE="FAILED"
        USB_REASON="usb_gadget_subsystem_missing"
        diag_usb_record_stage "06" "FAIL:${USB_REASON}" "06_FAIL:${USB_REASON}" "CD_STAGE_06_CONFIGFS_READY_FAIL reason=${USB_REASON}"
        diag_write_usb_state "${USB_STATE}" "${USB_REASON}" "none" "unavailable" "${USB_STAGES_LIST}" "${USB_ATTEMPTS}"
        diag_emit "usb_diag: FAILED (${USB_REASON})"
        return 1
    fi
    diag_usb_record_stage "06" "OK" "06_OK" "CD_STAGE_06_CONFIGFS_READY"

    udc_found=""
    for udc_entry in "${SYS_DIR}"/class/udc/*; do
        [ -d "${udc_entry}" ] || continue
        udc_found="${udc_entry##*/}"
        break
    done
    if [ -z "${udc_found}" ]; then
        USB_STATE="WAIT"
        USB_REASON="no_udc_controller"
        diag_usb_record_stage "07" "FAIL:${USB_REASON}" "07_FAIL:${USB_REASON}" "CD_STAGE_07_UDC_DISCOVERED_FAIL reason=${USB_REASON}"
        diag_write_usb_state "${USB_STATE}" "${USB_REASON}" "none" "unavailable" "${USB_STAGES_LIST}" "${USB_ATTEMPTS}"
        diag_emit "usb_diag: WAIT (${USB_REASON})"
        return 1
    fi
    diag_usb_record_stage "07" "OK:${udc_found}" "07_OK" "CD_STAGE_07_UDC_DISCOVERED udc=${udc_found}"

    if [ "${DEV_OK}" -eq 1 ]; then
        mkdir -p "${USB_GADGET_DIR}" 2>/dev/null || {
            USB_STATE="FAILED"
            USB_REASON="gadget_mkdir_failed"
            diag_usb_record_stage "08" "FAIL:${USB_REASON}" "08_FAIL:${USB_REASON}" "CD_STAGE_08_GADGET_CONFIGURED_FAIL reason=${USB_REASON}"
            diag_write_usb_state "${USB_STATE}" "${USB_REASON}" "${udc_found}" "unavailable" "${USB_STAGES_LIST}" "${USB_ATTEMPTS}"
            diag_emit "usb_diag: FAILED (${USB_REASON})"
            return 1
        }
        printf '%s\n' "0x1d6b" > "${USB_GADGET_DIR}/idVendor" 2>/dev/null || true
        printf '%s\n' "0x0104" > "${USB_GADGET_DIR}/idProduct" 2>/dev/null || true
        printf '%s\n' "0x0100" > "${USB_GADGET_DIR}/bcdDevice" 2>/dev/null || true
        printf '%s\n' "0x0200" > "${USB_GADGET_DIR}/bcdUSB" 2>/dev/null || true
        mkdir -p "${USB_GADGET_DIR}/strings/0x409" 2>/dev/null || true
        printf '%s\n' "CYBERDECK-DIAG" > "${USB_GADGET_DIR}/strings/0x409/serialnumber" 2>/dev/null || true
        printf '%s\n' "CyberDeck OS" > "${USB_GADGET_DIR}/strings/0x409/manufacturer" 2>/dev/null || true
        printf '%s\n' "TB-X304L Read-Only Diagnostics" > "${USB_GADGET_DIR}/strings/0x409/product" 2>/dev/null || true
        mkdir -p "${USB_GADGET_DIR}/configs/c.1/strings/0x409" 2>/dev/null || true
        printf '%s\n' "CDC-ACM Write-Only Log" > "${USB_GADGET_DIR}/configs/c.1/strings/0x409/configuration" 2>/dev/null || true
        printf '%s\n' "250" > "${USB_GADGET_DIR}/configs/c.1/MaxPower" 2>/dev/null || true

        if ! mkdir -p "${USB_GADGET_DIR}/functions/acm.gs0" 2>/dev/null; then
            USB_STATE="FAILED"
            USB_REASON="acm_function_unavailable"
            diag_usb_record_stage "08" "FAIL:${USB_REASON}" "08_FAIL:${USB_REASON}" "CD_STAGE_08_GADGET_CONFIGURED_FAIL reason=${USB_REASON}"
            diag_write_usb_state "${USB_STATE}" "${USB_REASON}" "${udc_found}" "unavailable" "${USB_STAGES_LIST}" "${USB_ATTEMPTS}"
            diag_emit "usb_diag: FAILED (${USB_REASON})"
            return 1
        fi
        if [ ! -e "${USB_GADGET_DIR}/configs/c.1/acm.gs0" ]; then
            if ! ln -s "${USB_GADGET_DIR}/functions/acm.gs0" "${USB_GADGET_DIR}/configs/c.1/acm.gs0" 2>/dev/null; then
                USB_STATE="FAILED"
                USB_REASON="acm_symlink_failed"
                diag_usb_record_stage "08" "FAIL:${USB_REASON}" "08_FAIL:${USB_REASON}" "CD_STAGE_08_GADGET_CONFIGURED_FAIL reason=${USB_REASON}"
                diag_write_usb_state "${USB_STATE}" "${USB_REASON}" "${udc_found}" "unavailable" "${USB_STAGES_LIST}" "${USB_ATTEMPTS}"
                diag_emit "usb_diag: FAILED (${USB_REASON})"
                return 1
            fi
        fi
    else
        mkdir -p "${USB_GADGET_DIR}" || {
            USB_STATE="FAILED"
            USB_REASON="gadget_mkdir_failed"
            diag_usb_record_stage "08" "FAIL:${USB_REASON}" "08_FAIL:${USB_REASON}" "CD_STAGE_08_GADGET_CONFIGURED_FAIL reason=${USB_REASON}"
            diag_write_usb_state "${USB_STATE}" "${USB_REASON}" "${udc_found}" "unavailable" "${USB_STAGES_LIST}" "${USB_ATTEMPTS}"
            diag_emit "usb_diag: FAILED (${USB_REASON})"
            return 1
        }
        printf '%s\n' "0x1d6b" > "${USB_GADGET_DIR}/idVendor" || true
        printf '%s\n' "0x0104" > "${USB_GADGET_DIR}/idProduct" || true
        printf '%s\n' "0x0100" > "${USB_GADGET_DIR}/bcdDevice" || true
        printf '%s\n' "0x0200" > "${USB_GADGET_DIR}/bcdUSB" || true
        mkdir -p "${USB_GADGET_DIR}/strings/0x409" || true
        printf '%s\n' "CYBERDECK-DIAG" > "${USB_GADGET_DIR}/strings/0x409/serialnumber" || true
        printf '%s\n' "CyberDeck OS" > "${USB_GADGET_DIR}/strings/0x409/manufacturer" || true
        printf '%s\n' "TB-X304L Read-Only Diagnostics" > "${USB_GADGET_DIR}/strings/0x409/product" || true
        mkdir -p "${USB_GADGET_DIR}/configs/c.1/strings/0x409" || true
        printf '%s\n' "CDC-ACM Write-Only Log" > "${USB_GADGET_DIR}/configs/c.1/strings/0x409/configuration" || true
        printf '%s\n' "250" > "${USB_GADGET_DIR}/configs/c.1/MaxPower" || true

        if ! mkdir -p "${USB_GADGET_DIR}/functions/acm.gs0"; then
            USB_STATE="FAILED"
            USB_REASON="acm_function_unavailable"
            diag_usb_record_stage "08" "FAIL:${USB_REASON}" "08_FAIL:${USB_REASON}" "CD_STAGE_08_GADGET_CONFIGURED_FAIL reason=${USB_REASON}"
            diag_write_usb_state "${USB_STATE}" "${USB_REASON}" "${udc_found}" "unavailable" "${USB_STAGES_LIST}" "${USB_ATTEMPTS}"
            diag_emit "usb_diag: FAILED (${USB_REASON})"
            return 1
        fi
        if [ ! -e "${USB_GADGET_DIR}/configs/c.1/acm.gs0" ]; then
            if ! ln -s "${USB_GADGET_DIR}/functions/acm.gs0" "${USB_GADGET_DIR}/configs/c.1/acm.gs0"; then
                USB_STATE="FAILED"
                USB_REASON="acm_symlink_failed"
                diag_usb_record_stage "08" "FAIL:${USB_REASON}" "08_FAIL:${USB_REASON}" "CD_STAGE_08_GADGET_CONFIGURED_FAIL reason=${USB_REASON}"
                diag_write_usb_state "${USB_STATE}" "${USB_REASON}" "${udc_found}" "unavailable" "${USB_STAGES_LIST}" "${USB_ATTEMPTS}"
                diag_emit "usb_diag: FAILED (${USB_REASON})"
                return 1
            fi
        fi
    fi
    diag_usb_record_stage "08" "OK" "08_OK" "CD_STAGE_08_GADGET_CONFIGURED gadget=cyberdeck_diag func=acm.gs0"

    bind_ok=0
    if [ "${DEV_OK}" -eq 1 ] && diag_find_cmd timeout && diag_find_cmd sh; then
        timeout -k 1 2 sh -c 'printf "%s\n" "$1" > "$2"' _ "${udc_found}" "${USB_GADGET_DIR}/UDC" </dev/null >/dev/null 2>&1 && bind_ok=1
    elif [ "${DEV_OK}" -eq 1 ]; then
        printf '%s\n' "${udc_found}" > "${USB_GADGET_DIR}/UDC" 2>/dev/null && bind_ok=1
    else
        printf '%s\n' "${udc_found}" > "${USB_GADGET_DIR}/UDC" && bind_ok=1
    fi
    if [ "${bind_ok}" -ne 1 ]; then
        USB_STATE="WAIT"
        USB_REASON="udc_bind_failed_${udc_found}"
        diag_usb_record_stage "09" "FAIL:${USB_REASON}" "09_FAIL:${USB_REASON}" "CD_STAGE_09_GADGET_BOUND_FAIL reason=${USB_REASON}"
        diag_write_usb_state "${USB_STATE}" "${USB_REASON}" "${udc_found}" "unbound" "${USB_STAGES_LIST}" "${USB_ATTEMPTS}"
        diag_emit "usb_diag: WAIT (${USB_REASON})"
        return 1
    fi

    USB_UDC_NAME="${udc_found}"
    USB_GADGET_ACTIVE=1
    USB_STATE="ACTIVE"
    USB_REASON="active"
    usb_gstate="bound"
    if [ -r "${SYS_DIR}/class/udc/${USB_UDC_NAME}/state" ]; then
        usb_gstate="$(diag_read_sanitized_single_line "${SYS_DIR}/class/udc/${USB_UDC_NAME}/state")"
    fi
    diag_usb_record_stage "09" "OK:${USB_UDC_NAME}" "09_OK" "CD_STAGE_09_GADGET_BOUND udc=${USB_UDC_NAME}"
    diag_write_usb_state "${USB_STATE}" "${USB_REASON}" "${USB_UDC_NAME}" "${usb_gstate}" "${USB_STAGES_LIST}" "${USB_ATTEMPTS}"
    diag_emit "usb_diag: ACTIVE (CDC-ACM write-only log stream on UDC=${USB_UDC_NAME}, zero shell)"
    return 0
}

# Bounded background worker for USB ConfigFS + CDC-ACM setup and write-only replay.
# Never blocks PID 1 heartbeat loop; updates /run/usb-diag.state atomically.
diag_usb_worker() {
    worker_stop=0
    trap 'worker_stop=1' TERM INT
    worker_retry_sleep=1
    worker_max_retries=60
    worker_retry=0
    while [ "${worker_stop}" -eq 0 ] && [ ! -f "${USB_STOP_FILE}" ]; do
        if [ "${USB_GADGET_ACTIVE}" -eq 0 ]; then
            if [ "${worker_retry}" -lt "${worker_max_retries}" ]; then
                worker_retry=$((worker_retry + 1))
                diag_usb_cdc_setup || true
            fi
            # Exit cleanly once a permanent failure state is recorded.
            if [ "${USB_STATE}" = "FAILED" ]; then
                exit 0
            fi
        fi
        if [ "${USB_GADGET_ACTIVE}" -eq 1 ]; then
            w_gstate="bound"
            if [ -r "${SYS_DIR}/class/udc/${USB_UDC_NAME}/state" ]; then
                w_gstate="$(diag_read_sanitized_single_line "${SYS_DIR}/class/udc/${USB_UDC_NAME}/state")"
                while [ "${w_gstate}" != "${w_gstate% }" ]; do w_gstate="${w_gstate% }"; done
            fi
            diag_write_usb_state "ACTIVE" "active" "${USB_UDC_NAME}" "${w_gstate}" "${USB_STAGES_LIST}" "${USB_ATTEMPTS}"
            # Serial writes are serialized solely through diag_serial_beacon_worker.
            worker_retry_sleep=2
        else
            if [ "${worker_retry_sleep}" -lt 5 ]; then
                worker_retry_sleep=$((worker_retry_sleep + 1))
            fi
        fi
        if [ "${worker_stop}" -ne 0 ] || [ -f "${USB_STOP_FILE}" ]; then
            break
        fi
        if diag_find_cmd sleep; then
            if [ "${DEV_OK}" -eq 1 ]; then
                sleep "${worker_retry_sleep}" 2>/dev/null || break
            else
                sleep "${worker_retry_sleep}" || break
            fi
        else
            break
        fi
    done
    exit 0
}

diag_stop_usb_worker() {
    wpid="${USB_WORKER_PID}"
    USB_WORKER_PID=""
    if [ "${RUN_OK}" -eq 1 ]; then
        if [ "${DEV_OK}" -eq 1 ]; then
            : > "${USB_STOP_FILE}" 2>/dev/null || true
        else
            : > "${USB_STOP_FILE}" || true
        fi
    fi
    if [ -n "${wpid}" ]; then
        if [ "${DEV_OK}" -eq 1 ]; then
            kill -TERM "${wpid}" 2>/dev/null || true
        else
            kill -TERM "${wpid}" || true
        fi
        wait_tries=0
        while [ "${wait_tries}" -lt 3 ]; do
            if [ "${DEV_OK}" -eq 1 ]; then
                kill -0 "${wpid}" 2>/dev/null || break
            else
                kill -0 "${wpid}" || break
            fi
            if diag_find_cmd sleep; then
                if [ "${DEV_OK}" -eq 1 ]; then
                    sleep 1 2>/dev/null || break
                else
                    sleep 1 || break
                fi
            else
                break
            fi
            wait_tries=$((wait_tries + 1))
        done
        if [ "${DEV_OK}" -eq 1 ]; then
            if kill -0 "${wpid}" 2>/dev/null; then
                kill -KILL "${wpid}" 2>/dev/null || true
                diag_emit "usb_worker: KILL_SENT pid=${wpid}"
            else
                wait "${wpid}" 2>/dev/null || true
                diag_emit "usb_worker: STOPPED pid=${wpid}"
            fi
        else
            if kill -0 "${wpid}"; then
                kill -KILL "${wpid}" || true
                diag_emit "usb_worker: KILL_SENT pid=${wpid}"
            else
                wait "${wpid}" || true
                diag_emit "usb_worker: STOPPED pid=${wpid}"
            fi
        fi
    fi
    if [ "${RUN_OK}" -eq 1 ] && [ -f "${USB_STOP_FILE}" ] && diag_find_cmd rm; then
        if [ "${DEV_OK}" -eq 1 ]; then
            rm -f "${USB_STOP_FILE}" 2>/dev/null || true
        else
            rm -f "${USB_STOP_FILE}" || true
        fi
    fi
}

# Open() AND write() to /dev/ttyGS0 BOTH execute strictly inside the timeout-controlled child
# process (with stdin closed at /dev/null), so an unopened host COM port cannot block PID 1.
diag_usb_cdc_emit_once() {
    [ "${USB_GADGET_ACTIVE}" -eq 1 ] || return 0
    diag_is_char_dev "${DEV_TTYGS0}" || return 0
    [ -r "${LOG_FILE}" ] || return 0
    if [ -r "${SYS_DIR}/class/udc/${USB_UDC_NAME}/state" ]; then
        udc_st="$(diag_read_sanitized_single_line "${SYS_DIR}/class/udc/${USB_UDC_NAME}/state")"
        if [ -n "${udc_st}" ] && [ "${udc_st}" != "configured" ]; then
            return 0
        fi
    fi
    if [ "${DEV_OK}" -eq 1 ]; then
        diag_emit "usb_worker: no_direct_ttyGS0_writes"
        return 0
    fi
    return 0
}

diag_usb_cdc_teardown() {
    need_unbind=0
    if [ "${USB_GADGET_ACTIVE}" -eq 1 ]; then
        need_unbind=1
    elif [ -r "${USB_STATE_FILE}" ]; then
        diag_read_usb_state_file
        if [ "${ST_USB_STATE}" = "ACTIVE" ]; then
            need_unbind=1
        fi
    fi
    if [ "${need_unbind}" -eq 1 ] && [ -w "${USB_GADGET_DIR}/UDC" ]; then
        # Run UDC unbind asynchronously with a bounded poll (max 2s) and NO blocking wait
        # so a kernel D-state in UDC unbind cannot hang PID 1 shutdown.
        if [ "${DEV_OK}" -eq 1 ]; then
            ( printf '\n' > "${USB_GADGET_DIR}/UDC" 2>/dev/null || true ) </dev/null &
        else
            ( printf '\n' > "${USB_GADGET_DIR}/UDC" || true ) &
        fi
        unbind_pid=$!
        diag_wait_bg_pid_bounded_nowait "usb_unbind" "${unbind_pid}" 2
        USB_GADGET_ACTIVE=0
        USB_STATE="WAIT"
        USB_REASON="unbound"
        diag_write_usb_state "WAIT" "unbound" "${ST_USB_UDC:-${USB_UDC_NAME:-none}}" "unbound" "${ST_USB_STAGES:-${USB_STAGES_LIST:-none}}" "${ST_USB_ATTEMPTS:-${USB_ATTEMPTS:-0}}"
        diag_emit "usb_diag: UNBOUND"
    fi
}

main() {
    EARLY_TRACKING=1
    diag_emit_stage "CD_STAGE_01_INIT_ENTERED build_id=${BUILD_ID}"

    # Phase 1: Mount /proc first (zero /dev/null redirections!) so /proc/mounts is authoritative.
    if diag_mount_pseudo "${PROC_DIR}" proc "nodev,noexec,nosuid"; then
        diag_init_boot_id
        diag_emit_stage "CD_STAGE_02_PROC_MOUNTED boot_id=${BOOT_ID}"
    else
        diag_emit_stage "CD_STAGE_02_PROC_MOUNTED_FAIL reason=${FATAL_REASON}"
        diag_safe_halt 1 "${FATAL_REASON}"
    fi

    # Phase 2: Mount & strictly verify devtmpfs and /dev/null char device before any /dev/null redirect.
    if diag_mount_devtmpfs; then
        diag_emit_stage "CD_STAGE_03_DEVTMPFS_READY"
        diag_flush_early_buffers
    else
        diag_emit_stage "CD_STAGE_03_DEVTMPFS_READY_FAIL reason=${FATAL_REASON}"
        diag_safe_halt 1 "${FATAL_REASON}"
    fi

    # Phase 3: Mount /sys and /run checking actual fstype in /proc/mounts.
    if diag_mount_pseudo "${SYS_DIR}" sysfs "nodev,noexec,nosuid"; then
        diag_emit_stage "CD_STAGE_04_SYSFS_READY"
    else
        diag_setup_console || true
        diag_emit_stage "CD_STAGE_04_SYSFS_READY_FAIL reason=${FATAL_REASON}"
        diag_flush_early_buffers
        diag_safe_halt 1 "${FATAL_REASON}"
    fi
    if diag_mount_pseudo "${RUN_DIR}" tmpfs "nodev,noexec,nosuid,mode=0755,size=16m"; then
        RUN_OK=1
    else
        RUN_OK=0
    fi

    # Phase 4: Set up console if present, but CONTINUE headlessly if RUN_OK=1 so USB CDC-ACM works.
    if diag_setup_console; then
        diag_emit_stage "CD_STAGE_05_CONSOLE_READY"
        diag_flush_early_buffers
        EARLY_TRACKING=0
    elif [ "${RUN_OK}" -ne 1 ]; then
        diag_emit_stage "CD_STAGE_05_CONSOLE_READY_FAIL reason=console_and_run_unavailable"
        diag_flush_early_buffers
        diag_safe_halt 1 "console_and_run_unavailable"
    else
        diag_emit_stage "CD_STAGE_05_CONSOLE_READY_FAIL reason=console_unavailable_headless"
        diag_flush_early_buffers
        EARLY_TRACKING=0
    fi

    if [ "${RUN_OK}" -ne 1 ]; then
        diag_emit "ERROR: failed to mount /run tmpfs (${FATAL_REASON})"
        diag_safe_halt 1 "${FATAL_REASON}"
    fi

    diag_emit "CyberDeck OS TB-X304L RAM diagnostic init starting (read-only)"
    diag_emit "build_id: ${BUILD_ID}"
    diag_emit "boot_id: ${BOOT_ID}"
    diag_emit "devtmpfs_verified: YES (/dev/null is char device)"
    if [ "${CONSOLE_OK}" -eq 0 ]; then
        diag_emit "console_mode: HEADLESS (no display/console; continuing via /run log + USB CDC-ACM)"
    fi
    diag_check_required_applets
    diag_parse_timeout
    diag_parse_runtime_hold

    # Emit CD_STAGE_10_RUNTIME_READY and initial pure-/proc heartbeat BEFORE any potentially
    # blocking hardware probes (sysfs/debugfs/dmesg/display/input/power/thermal/block) or USB.
    diag_write_usb_state "WAIT" "worker_not_started" "none" "unavailable" "none" "0"
    diag_emit_stage "CD_STAGE_10_RUNTIME_READY build_id=${BUILD_ID} boot_id=${BOOT_ID} timeout_s=${DIAG_TIMEOUT}"
    HB_COUNT=0
    diag_log_heartbeat_pure_proc 0 0

    # Launch isolated one-shot hardware probe worker (atomic /run/hw-probes.log).
    ( diag_hw_probes_worker ) </dev/null &
    HW_PROBES_PID=$!

    # Launch per-probe isolated workers (single-slot each) so a blocked hardware probe is identified.
    # (Replaces the retired monolithic diag_spawn_hw_snapshot_worker in main().)
    for probe_name in ${PROBE_NAMES}; do
        diag_spawn_probe "${probe_name}"
    done

    # Launch sole serialized USB serial beacon worker (write-only, bounded, never blocks PID 1).
    if diag_find_cmd rm && [ -f "${SERIAL_BEACON_STOP_FILE}" ]; then
        if [ "${DEV_OK}" -eq 1 ]; then
            rm -f "${SERIAL_BEACON_STOP_FILE}" 2>/dev/null || true
        else
            rm -f "${SERIAL_BEACON_STOP_FILE}" || true
        fi
    fi
    if [ "${DEV_OK}" -eq 1 ]; then
        ( diag_serial_beacon_worker ) </dev/null &
    else
        ( diag_serial_beacon_worker ) &
    fi
    SERIAL_BEACON_PID=$!

    # Launch USB ConfigFS + CDC-ACM setup/bind/state worker (no direct /dev/ttyGS0 writes).
    # Main heartbeat loop NEVER blocks on USB open/write/bind.
    diag_write_usb_state "WAIT" "worker_starting" "none" "unavailable" "none" "0"
    if diag_find_cmd rm && [ -f "${USB_STOP_FILE}" ]; then
        rm -f "${USB_STOP_FILE}" 2>/dev/null || true
    fi
    ( diag_usb_worker ) </dev/null &
    USB_WORKER_PID=$!

    elapsed=0
    diag_emit "Waiting up to ${DIAG_TIMEOUT}s (monotonic heartbeats at ${HEARTBEAT_MARKS}s; hw_probes pid=${HW_PROBES_PID}; serial_beacon pid=${SERIAL_BEACON_PID}; usb_worker pid=${USB_WORKER_PID}; no shell exposed)..."
    while [ "${elapsed}" -lt "${DIAG_TIMEOUT}" ]; do
        # Pick next monotonic heartbeat mark strictly greater than elapsed, capped at DIAG_TIMEOUT
        next_target="${DIAG_TIMEOUT}"
        for mark in ${HEARTBEAT_MARKS}; do
            if [ "${mark}" -gt "${elapsed}" ] && [ "${mark}" -lt "${next_target}" ]; then
                next_target="${mark}"
                break
            fi
        done
        step=$((next_target - elapsed))
        if diag_find_cmd sleep; then
            sleep "${step}" 2>/dev/null || break
        else
            break
        fi
        elapsed="${next_target}"
        HB_COUNT=$((HB_COUNT + 1))
        diag_refresh_probe_states
        diag_log_heartbeat_pure_proc "${elapsed}" "${HB_COUNT}"
    done

    diag_refresh_probe_states
    diag_stop_serial_beacon
    diag_stop_usb_worker
    diag_stop_bg_pid_nowait "hw_probes_worker" "${HW_PROBES_PID}" 2
    HW_PROBES_PID=""
    diag_stop_bg_pid_nowait "hw_snapshot_worker" "${HW_SNAPSHOT_PID}" 2
    HW_SNAPSHOT_PID=""
    for probe_name in ${PROBE_NAMES}; do
        probe_pid="$(diag_probe_get_pid "${probe_name}")"
        if [ -n "${probe_pid}" ]; then
            diag_stop_bg_pid_nowait "probe_${probe_name}" "${probe_pid}" 1
        fi
    done
    diag_usb_cdc_teardown
    diag_read_usb_state_file
    diag_emit "FINAL_SUMMARY build_id=${BUILD_ID} boot_id=${BOOT_ID} timeout_s=${DIAG_TIMEOUT} elapsed_s=${elapsed} hb_count=${HB_COUNT} usb_state=${ST_USB_STATE} usb_udc=${ST_USB_UDC} usb_reason=${ST_USB_REASON} usb_stages=${ST_USB_STAGES}"
    if [ "${elapsed}" -ge "${DIAG_TIMEOUT}" ]; then
        if [ "${DIAG_TIMEOUT}" -ge 300 ]; then
            diag_emit "CD_RUNTIME_300S_PASS build_id=${BUILD_ID} boot_id=${BOOT_ID} elapsed_s=${elapsed}"
        else
            diag_emit "CD_RUNTIME_PASS build_id=${BUILD_ID} boot_id=${BOOT_ID} elapsed_s=${elapsed} timeout_s=${DIAG_TIMEOUT}"
        fi
    else
        diag_emit "CD_RUNTIME_FAIL build_id=${BUILD_ID} boot_id=${BOOT_ID} elapsed_s=${elapsed} timeout_s=${DIAG_TIMEOUT} reason=runtime_loop_broke_early"
    fi
    diag_emit "CD_RUNTIME_HOLD_BEGIN hold_s=${RUNTIME_HOLD_SECONDS} build_id=${BUILD_ID}"
    if [ "${RUNTIME_HOLD_SECONDS}" -gt 0 ] && diag_find_cmd sleep; then
        if [ "${DEV_OK}" -eq 1 ]; then
            sleep "${RUNTIME_HOLD_SECONDS}" 2>/dev/null || true
        else
            sleep "${RUNTIME_HOLD_SECONDS}" || true
        fi
    fi
    diag_emit "CD_RUNTIME_HOLD_END build_id=${BUILD_ID}"
    SHUTDOWN_EMITTED=1
    diag_emit "CD_DIAG_SHUTDOWN build_id=${BUILD_ID} boot_id=${BOOT_ID} elapsed_s=${elapsed} reason=diagnostic_complete"
    diag_emit "CD_SHUTDOWN_REQUESTED build_id=${BUILD_ID} boot_id=${BOOT_ID} elapsed_s=${elapsed} reason=diagnostic_complete"
    diag_emit "Diagnostic window complete (${DIAG_TIMEOUT}s). Initiating safe halt."
    diag_async_bounded_shutdown "diagnostic_complete"
}

if [ "${CYBERDECK_DIAG_SOURCE_ONLY:-0}" != "1" ]; then
    main "$@"
fi
