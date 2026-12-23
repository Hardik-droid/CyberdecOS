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
HEARTBEAT_MARKS="1 5 10 15 30 60 120"

CONSOLE_OK=0
RUN_OK=0
DEV_OK=0
FATAL_REASON=""
USB_UDC_NAME=""
USB_GADGET_ACTIVE=0
DIAG_TIMEOUT_DEFAULT=120
DIAG_TIMEOUT_MIN=15
DIAG_TIMEOUT_MAX=600
DIAG_TIMEOUT="${DIAG_TIMEOUT_DEFAULT}"

REQUIRED_APPLETS="sh mount umount ls cat cp mkdir chmod ln echo tr grep head tail dmesg uname sleep timeout poweroff halt reboot sync find readlink awk sed printf basename dirname wc sort cut"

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

diag_log_heartbeat_snapshot() {
    hb_sec="$1"
    hb_uptime="UNAVAILABLE"
    if [ -r "${PROC_DIR}/uptime" ]; then
        hb_uptime="$(diag_read_sanitized_single_line "${PROC_DIR}/uptime")"
    fi
    diag_emit "HEARTBEAT t=${hb_sec}s uptime='${hb_uptime}'"

    # Clock provider summary (debugfs if mounted/readable)
    if [ -r "${SYS_DIR}/kernel/debug/clk/clk_summary" ] && diag_find_cmd wc; then
        clk_cnt="$(wc -l < "${SYS_DIR}/kernel/debug/clk/clk_summary" 2>/dev/null || printf 'ERR')"
        diag_emit "hb_clk_summary_lines: ${clk_cnt}"
    else
        diag_emit "hb_clk_summary_lines: UNAVAILABLE"
    fi

    # Deferred devices list (debugfs if readable)
    if [ -r "${SYS_DIR}/kernel/debug/devices_deferred" ]; then
        def_count=0
        while IFS= read -r def_line || [ -n "${def_line}" ]; do
            [ -n "${def_line}" ] || continue
            def_count=$((def_count + 1))
            if [ "${def_count}" -le 12 ]; then
                diag_emit "hb_deferred: ${def_line}"
            fi
        done < "${SYS_DIR}/kernel/debug/devices_deferred"
        diag_emit "hb_deferred_count: ${def_count}"
    else
        diag_emit "hb_deferred_count: UNAVAILABLE"
    fi

    # USB UDC enumeration
    hb_udc_found=0
    for hb_udc in "${SYS_DIR}"/class/udc/*; do
        [ -d "${hb_udc}" ] || continue
        hb_udc_found=1
        hb_ust="$(diag_read_sanitized_single_line "${hb_udc}/state")"
        diag_emit "hb_usb_udc: ${hb_udc##*/} state=${hb_ust}"
    done
    [ "${hb_udc_found}" -eq 1 ] || diag_emit "hb_usb_udc: NONE"

    # DRM connectors & framebuffers
    hb_drm_found=0
    for hb_drm in "${SYS_DIR}"/class/drm/card*; do
        [ -d "${hb_drm}" ] || continue
        hb_drm_found=1
        hb_dst="$(diag_read_sanitized_single_line "${hb_drm}/status")"
        diag_emit "hb_drm: ${hb_drm##*/} status=${hb_dst}"
    done
    [ "${hb_drm_found}" -eq 1 ] || diag_emit "hb_drm: NONE"

    hb_fb_found=0
    for hb_fb in "${SYS_DIR}"/class/graphics/fb*; do
        [ -d "${hb_fb}" ] || continue
        hb_fb_found=1
        hb_fsz="$(diag_read_sanitized_single_line "${hb_fb}/virtual_size")"
        diag_emit "hb_fb: ${hb_fb##*/} virtual_size=${hb_fsz}"
    done
    [ "${hb_fb_found}" -eq 1 ] || diag_emit "hb_fb: NONE"

    # Input device count
    if [ -r "${PROC_DIR}/bus/input/devices" ]; then
        hb_in=0
        while IFS= read -r hb_in_line || [ -n "${hb_in_line}" ]; do
            case "${hb_in_line}" in
                N:\ Name=*) hb_in=$((hb_in + 1)) ;;
            esac
        done < "${PROC_DIR}/bus/input/devices"
        diag_emit "hb_input_count: ${hb_in}"
    else
        diag_emit "hb_input_count: UNAVAILABLE"
    fi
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

diag_safe_halt() {
    exit_code="$1"
    reason="$2"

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
    if [ ! -d "${CONFIGFS_DIR}" ]; then
        diag_emit "usb_diag: WAIT (/sys/kernel/config missing)"
        return 1
    fi
    if ! diag_is_mounted_fstype "${CONFIGFS_DIR}" configfs; then
        if ! diag_find_cmd mount || ! mount -t configfs -o nodev,noexec,nosuid configfs "${CONFIGFS_DIR}" 2>/dev/null; then
            diag_emit "usb_diag: WAIT (configfs mount failed)"
            return 1
        fi
    fi
    if [ ! -d "${CONFIGFS_DIR}/usb_gadget" ]; then
        diag_emit "usb_diag: WAIT (usb_gadget subsystem missing)"
        return 1
    fi

    udc_found=""
    for udc_entry in "${SYS_DIR}"/class/udc/*; do
        [ -d "${udc_entry}" ] || continue
        udc_found="${udc_entry##*/}"
        break
    done
    if [ -z "${udc_found}" ]; then
        diag_emit "usb_diag: WAIT (no UDC controller yet)"
        return 1
    fi

    mkdir -p "${USB_GADGET_DIR}" 2>/dev/null || {
        diag_emit "usb_diag: FAILED (mkdir gadget)"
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
        diag_emit "usb_diag: UNAVAILABLE (functions/acm.gs0 unavailable; check CONFIG_USB_CONFIGFS_ACM)"
        return 1
    fi
    if [ ! -e "${USB_GADGET_DIR}/configs/c.1/acm.gs0" ]; then
        if ! ln -s "${USB_GADGET_DIR}/functions/acm.gs0" "${USB_GADGET_DIR}/configs/c.1/acm.gs0" 2>/dev/null; then
            diag_emit "usb_diag: FAILED (symlink acm.gs0)"
            return 1
        fi
    fi
    if ! printf '%s\n' "${udc_found}" > "${USB_GADGET_DIR}/UDC" 2>/dev/null; then
        diag_emit "usb_diag: WAIT (bind UDC ${udc_found} failed)"
        return 1
    fi
    USB_UDC_NAME="${udc_found}"
    USB_GADGET_ACTIVE=1
    diag_emit "usb_diag: ACTIVE (CDC-ACM write-only log stream on UDC=${USB_UDC_NAME}, zero shell)"
    return 0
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
    if diag_find_cmd timeout && diag_find_cmd sh && diag_find_cmd cat; then
        timeout -k 1 2 sh -c 'exec cat -- "$1" > "$2"' _ "${LOG_FILE}" "${DEV_TTYGS0}" </dev/null >/dev/null 2>&1 || true
    else
        # Without timeout, skip blocking open/write so PID 1 never hangs.
        return 0
    fi
}

diag_usb_cdc_teardown() {
    if [ "${USB_GADGET_ACTIVE}" -eq 1 ] && [ -w "${USB_GADGET_DIR}/UDC" ]; then
        printf '\n' > "${USB_GADGET_DIR}/UDC" 2>/dev/null || true
        USB_GADGET_ACTIVE=0
        diag_emit "usb_diag: UNBOUND"
    fi
}

main() {
    # Phase 1: Mount /proc first (zero /dev/null redirections!) so /proc/mounts is authoritative.
    diag_mount_pseudo "${PROC_DIR}" proc "nodev,noexec,nosuid" || {
        diag_safe_halt 1 "${FATAL_REASON}"
    }

    # Phase 2: Mount & strictly verify devtmpfs and /dev/null char device before any /dev/null redirect.
    diag_mount_devtmpfs || {
        diag_safe_halt 1 "${FATAL_REASON}"
    }

    # Phase 3: Mount /sys and /run checking actual fstype in /proc/mounts.
    diag_mount_pseudo "${SYS_DIR}" sysfs "nodev,noexec,nosuid" || {
        diag_setup_console || true
        diag_safe_halt 1 "${FATAL_REASON}"
    }
    if diag_mount_pseudo "${RUN_DIR}" tmpfs "nodev,noexec,nosuid,mode=0755,size=16m"; then
        RUN_OK=1
    else
        RUN_OK=0
    fi

    # Phase 4: Set up console if present, but CONTINUE headlessly if RUN_OK=1 so USB CDC-ACM works.
    if ! diag_setup_console && [ "${RUN_OK}" -ne 1 ]; then
        diag_safe_halt 1 "console_and_run_unavailable"
    fi

    if [ "${RUN_OK}" -ne 1 ]; then
        diag_emit "ERROR: failed to mount /run tmpfs (${FATAL_REASON})"
        diag_safe_halt 1 "${FATAL_REASON}"
    fi

    diag_emit "CyberDeck OS TB-X304L RAM diagnostic init starting (read-only)"
    diag_emit "devtmpfs_verified: YES (/dev/null is char device)"
    if [ "${CONSOLE_OK}" -eq 0 ]; then
        diag_emit "console_mode: HEADLESS (no display/console; continuing via /run log + USB CDC-ACM)"
    fi
    diag_check_required_applets

    diag_emit "kernel_release: $(uname -r 2>/dev/null || printf 'UNAVAILABLE')"
    diag_emit "kernel_arch: $(uname -m 2>/dev/null || printf 'UNAVAILABLE')"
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

    diag_parse_timeout
    diag_usb_cdc_setup || true

    elapsed=0
    diag_emit "Waiting up to ${DIAG_TIMEOUT}s (monotonic heartbeats at ${HEARTBEAT_MARKS}s; write-only USB CDC-ACM; no shell exposed)..."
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
        if [ "${USB_GADGET_ACTIVE}" -eq 0 ]; then
            diag_usb_cdc_setup || true
        fi
        diag_log_heartbeat_snapshot "${elapsed}"
        if [ "${USB_GADGET_ACTIVE}" -eq 1 ]; then
            diag_usb_cdc_emit_once
        fi
    done
    if [ "${USB_GADGET_ACTIVE}" -eq 1 ]; then
        diag_usb_cdc_emit_once
    fi
    diag_usb_cdc_teardown
    diag_emit "Diagnostic window complete (${DIAG_TIMEOUT}s). Initiating safe halt."
    diag_safe_halt 0 "diagnostic_complete"
}

if [ "${CYBERDECK_DIAG_SOURCE_ONLY:-0}" != "1" ]; then
    main "$@"
fi
