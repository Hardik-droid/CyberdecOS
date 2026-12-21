#!/bin/sh
# CyberDeck OS: Minimal Read-Only RAM Diagnostic /init for tablet-tbx304l
#
# Target: Lenovo TB-X304L (ARM64 / MSM8917) Phase 12/13 RAM initramfs ONLY.
# Safety contract:
#   - Mounts ONLY virtual/RAM pseudo-filesystems: /proc, /sys, /dev, /run.
#   - Intentionally leaves eMMC and ALL block devices UNMOUNTED (read-only listing only).
#   - Performs ZERO formatting, partitioning, raw block writes, or firmware writes.
#   - PID-1 aware: attempts clean halt/poweroff on completion or failure,
#     including when no console is available; never enters a silent spin loop.
#   - Redacts serial fields if present in /proc/cmdline or /proc/cpuinfo.
#   - Separate from final Debian 13 arm64 systemd root filesystem (Phase 14).

set -eu
umask 077

PATH=/bin:/sbin:/usr/bin:/usr/sbin
export PATH

LOG_FILE="/run/cyberdeck-diag.log"
CONSOLE_OK=0
RUN_OK=0
FATAL_REASON=""

diag_is_pid1() {
    if [ "$$" -eq 1 ]; then
        return 0
    fi
    return 1
}

diag_emit() {
    line="[cyberdeck-diag] $1"
    if [ "${CONSOLE_OK}" -eq 1 ]; then
        printf '%s\n' "${line}" 2>/dev/null || CONSOLE_OK=0
    fi
    if [ "${RUN_OK}" -eq 1 ]; then
        printf '%s\n' "${line}" >> "${LOG_FILE}" 2>/dev/null || true
    fi
}

diag_read_sanitized_single_line() {
    target_path="$1"
    if [ ! -r "${target_path}" ]; then
        printf '%s' "UNAVAILABLE"
        return 0
    fi
    if command -v tr >/dev/null 2>&1; then
        tr '\000\r\n' '   ' < "${target_path}" 2>/dev/null || printf '%s' "UNREADABLE"
    else
        IFS= read -r first_line < "${target_path}" 2>/dev/null || first_line="UNREADABLE"
        printf '%s' "${first_line}"
    fi
}

diag_setup_console() {
    if [ -c /dev/console ]; then
        if exec </dev/console >/dev/console 2>&1; then
            CONSOLE_OK=1
            return 0
        fi
    fi
    # Test if stdout is already usable (e.g. kernel-opened console or non-PID1 test).
    if printf '' >&1 2>/dev/null; then
        CONSOLE_OK=1
        return 0
    fi
    CONSOLE_OK=0
    return 1
}

diag_mount_pseudo() {
    mp="$1"
    fstype="$2"
    opts="$3"
    sentinel="$4"

    if [ ! -d "${mp}" ]; then
        mkdir -p "${mp}" 2>/dev/null || {
            FATAL_REASON="mkdir_failed_${mp}"
            return 1
        }
    fi

    # Skip remounting if the expected pseudo-filesystem sentinel is already present.
    if [ -n "${sentinel}" ] && [ -e "${sentinel}" ]; then
        return 0
    fi

    if ! command -v mount >/dev/null 2>&1; then
        FATAL_REASON="mount_command_missing_${mp}"
        return 1
    fi

    if ! mount -t "${fstype}" -o "${opts}" "${fstype}" "${mp}" 2>/dev/null; then
        FATAL_REASON="mount_failed_${mp}"
        return 1
    fi
    return 0
}

diag_safe_halt() {
    exit_code="$1"
    reason="$2"

    diag_emit "SAFE_HALT reason=${reason} pid=$$"

    if ! diag_is_pid1; then
        exit "${exit_code}"
    fi

    if command -v poweroff >/dev/null 2>&1; then
        diag_emit "Invoking poweroff -f"
        poweroff -f 2>/dev/null || true
    fi
    if command -v halt >/dev/null 2>&1; then
        diag_emit "Invoking halt -f"
        halt -f 2>/dev/null || true
    fi
    if [ -w /proc/sysrq-trigger ]; then
        diag_emit "Requesting kernel poweroff via /proc/sysrq-trigger"
        printf 'o\n' > /proc/sysrq-trigger 2>/dev/null || true
    fi

    # Wait briefly in case firmware poweroff completes asynchronously, then exit
    # with an explicit diagnostic status instead of looping silently forever.
    if command -v sleep >/dev/null 2>&1; then
        sleep 5 2>/dev/null || true
    fi
    diag_emit "FATAL: clean poweroff/halt unavailable for PID 1 (reason=${reason}); exiting ${exit_code}"
    exit "${exit_code}"
}

diag_log_cmdline_redacted() {
    if [ ! -r /proc/cmdline ]; then
        diag_emit "cmdline: UNAVAILABLE"
        return 0
    fi
    raw_cmdline="$(diag_read_sanitized_single_line /proc/cmdline)"
    if command -v sed >/dev/null 2>&1; then
        redacted="$(printf '%s\n' "${raw_cmdline}" | sed 's/\([Ss][Ee][Rr][Ii][Aa][Ll][Nn][Oo]=\)[^ ]*/\1REDACTED/g; s/\(macaddr=\)[^ ]*/\1REDACTED/g; s/\(wifi_mac=\)[^ ]*/\1REDACTED/g')"
        diag_emit "cmdline: ${redacted}"
    else
        diag_emit "cmdline: REDACTED_NO_SED_AVAILABLE"
    fi
}

diag_log_meminfo() {
    if [ ! -r /proc/meminfo ]; then
        diag_emit "meminfo: UNAVAILABLE"
        return 0
    fi
    while IFS= read -r mem_line || [ -n "${mem_line}" ]; do
        case "${mem_line}" in
            MemTotal:*|MemFree:*|MemAvailable:*|Buffers:*|Cached:*)
                diag_emit "meminfo: ${mem_line}"
                ;;
        esac
    done < /proc/meminfo
}

diag_log_cpuinfo_safe() {
    if [ ! -r /proc/cpuinfo ]; then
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
                # Explicitly omit hardware serial lines from logs.
                ;;
        esac
    done < /proc/cpuinfo
    diag_emit "cpuinfo_logical_count: ${cpu_count}"
}

diag_log_block_devices_readonly() {
    diag_emit "storage_policy: INTERNAL_EMMC_AND_ALL_BLOCK_DEVICES_KEPT_UNMOUNTED"
    if [ -r /proc/partitions ]; then
        while IFS= read -r part_line || [ -n "${part_line}" ]; do
            [ -n "${part_line}" ] || continue
            diag_emit "proc_partitions: ${part_line}"
        done < /proc/partitions
    else
        diag_emit "proc_partitions: UNAVAILABLE"
    fi

    found_blk=0
    for blk_dir in /sys/block/*; do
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
    for dev_node in /dev/console /dev/tty0 /dev/ttyS0 /dev/ttyMSM0 /dev/ttyGS0; do
        if [ -c "${dev_node}" ]; then
            diag_emit "console_node: ${dev_node} PRESENT"
        fi
    done
}

diag_log_mounts() {
    if [ ! -r /proc/mounts ]; then
        diag_emit "proc_mounts: UNAVAILABLE"
        return 0
    fi
    while IFS= read -r mnt_line || [ -n "${mnt_line}" ]; do
        [ -n "${mnt_line}" ] || continue
        diag_emit "proc_mounts: ${mnt_line}"
    done < /proc/mounts
}

main() {
    # Mount ONLY virtual/RAM filesystems: /proc, /sys, /dev, /run.
    diag_mount_pseudo /proc proc "nodev,noexec,nosuid" /proc/self/stat || {
        diag_setup_console || true
        diag_safe_halt 1 "${FATAL_REASON}"
    }
    diag_mount_pseudo /sys sysfs "nodev,noexec,nosuid" /sys/kernel || {
        diag_setup_console || true
        diag_safe_halt 1 "${FATAL_REASON}"
    }
    diag_mount_pseudo /dev devtmpfs "nosuid,noexec,mode=0755" /dev/null || {
        diag_setup_console || true
        diag_safe_halt 1 "${FATAL_REASON}"
    }
    if diag_mount_pseudo /run tmpfs "nodev,noexec,nosuid,mode=0755,size=16m" ""; then
        RUN_OK=1
    else
        RUN_OK=0
    fi

    if ! diag_setup_console; then
        # Console unavailable: do not spin silently; attempt clean halt/poweroff.
        diag_safe_halt 1 "console_unavailable"
    fi

    if [ "${RUN_OK}" -ne 1 ]; then
        diag_emit "ERROR: failed to mount /run tmpfs (${FATAL_REASON})"
        diag_safe_halt 1 "${FATAL_REASON}"
    fi

    diag_emit "CyberDeck OS TB-X304L RAM diagnostic init starting (read-only)"
    diag_emit "kernel_release: $(uname -r 2>/dev/null || printf 'UNAVAILABLE')"
    diag_emit "kernel_arch: $(uname -m 2>/dev/null || printf 'UNAVAILABLE')"
    diag_emit "kernel_version: $(diag_read_sanitized_single_line /proc/version)"
    diag_emit "dt_model: $(diag_read_sanitized_single_line /proc/device-tree/model)"
    diag_emit "dt_compatible: $(diag_read_sanitized_single_line /proc/device-tree/compatible)"

    diag_log_cmdline_redacted
    diag_log_meminfo
    diag_log_cpuinfo_safe
    diag_log_consoles
    diag_log_block_devices_readonly
    diag_log_mounts

    diag_emit "CYBERDECK_DIAG_COMPLETE"
    diag_emit "No block devices were mounted or modified. Initiating safe halt."

    if command -v sleep >/dev/null 2>&1; then
        sleep 10 2>/dev/null || true
    fi
    diag_safe_halt 0 "diagnostic_complete"
}

main "$@"
