#!/bin/sh
# CyberDeck OS Phase 14B: MicroSD-Free USB-Assisted RAM-Resident Debian 13 /init
#
# Target: Lenovo TB-X304L (ARM64 / MSM8917, 2 GiB DDR)
# Safety contract:
#   - Mounts ONLY virtual/RAM pseudo-filesystems: /proc, /sys, /dev, /run,
#     /sys/kernel/config (configfs), and RAM-backed tmpfs /newroot.
#   - NEVER redirects to /dev/null before devtmpfs is mounted and verified.
#   - NEVER mounts, formats, partitions, or writes internal eMMC (/dev/mmcblk0*).
#   - Uses framed binary CDFT v1 receiver (/bin/cyberdeck-usb-rx) with zero
#     shell command execution, CRC-32 per chunk, exact byte count, and SHA-256.
#   - Validates live /proc/meminfo budget before accepting or extracting rootfs.
#   - Deletes rootfs-tablet-arm64.tar.xz immediately after verified extraction
#     to reclaim ~137 MiB RAM before switching root into Debian systemd.
#   - Keeps root account locked, sets zero hardcoded passwords, and enforces
#     interactive first-boot password provisioning for unprivileged user 'cyber'.
#   - Drops cleanly to safe recovery halt (never an unauthenticated root shell)
#     on any fatal error.

set -eu
umask 077

PATH=/bin:/sbin:/usr/bin:/usr/sbin
export PATH

ROOT_PREFIX="${CYBERDECK_RAMBOOT_ROOT_PREFIX:-}"
PROC_DIR="${ROOT_PREFIX}/proc"
SYS_DIR="${ROOT_PREFIX}/sys"
DEV_DIR="${ROOT_PREFIX}/dev"
RUN_DIR="${ROOT_PREFIX}/run"
NEWROOT_DIR="${ROOT_PREFIX}/newroot"
CONFIGFS_DIR="${SYS_DIR}/kernel/config"
USB_GADGET_DIR="${CONFIGFS_DIR}/usb_gadget/cyberdeck_ramboot"
DEV_NULL="${DEV_DIR}/null"
DEV_KMSG="${DEV_DIR}/kmsg"
DEV_TTYGS0="${DEV_DIR}/ttyGS0"
RX_BIN="${CYBERDECK_USB_RX_BIN:-/bin/cyberdeck-usb-rx}"
RX_STATE_FILE="${RUN_DIR}/usb-rx.state"
BOOT_LOG="${RUN_DIR}/ramboot.log"
ROOTFS_TAR="${RUN_DIR}/rootfs-tablet-arm64.tar.xz"
STAGE_TMP_DIR="${RUN_DIR}/rx-stage"
USB_PROV_HASH_FILE="${RUN_DIR}/cyberdeck-usb-provision.hash"
STAGES_ORDER="${CYBERDECK_RAMBOOT_STAGES:-1K 1M 16M ROOTFS}"
OVERLAY_DIR="${CYBERDECK_OVERLAY_DIR:-/etc/cyberdeck-overlay}"
FIRSTBOOT_SH_SRC="${CYBERDECK_FIRSTBOOT_SH_SRC:-/etc/cyberdeck-firstboot/firstboot-password.sh}"
FIRSTBOOT_SVC_SRC="${CYBERDECK_FIRSTBOOT_SVC_SRC:-/etc/cyberdeck-firstboot/cyberdeck-firstboot-password.service}"
EXPECTED_ROOTFS_SHA256="${CYBERDECK_EXPECTED_ROOTFS_SHA256:-410266f9c9320b6cedab1b189d8f99ff3cdf259789dae16f8b7db3d5b97320bb}"
BUILD_ID="${CYBERDECK_BUILD_ID:-p14-final-b03}"

# Worst-case RAM budget constants (KiB) derived from Phase 14A artifact metrics:
#   tar.xz archive:      136.59 MiB  (139,868 KiB) -> rounded up 144 MiB (147,456 KiB)
#   XZ dict overhead:     64.00 MiB  ( 65,536 KiB)
#   Extracted rootfs:    638.29 MiB  (653,609 KiB) -> rounded up 672 MiB (688,128 KiB)
#   systemd + Wayland:   256.00 MiB  (262,144 KiB)
#   Safety margin:       192.00 MiB  (196,608 KiB)
#   Minimum peak needed: 1,328 MiB   (1,359,872 KiB)
ARCHIVE_BUDGET_KIB=147456
XZ_DICT_BUDGET_KIB=65536
EXTRACTED_BUDGET_KIB=688128
RUNTIME_BUDGET_KIB=262144
SAFETY_MARGIN_KIB=196608
MIN_MEM_AVAIL_KIB=$((ARCHIVE_BUDGET_KIB + XZ_DICT_BUDGET_KIB + EXTRACTED_BUDGET_KIB + RUNTIME_BUDGET_KIB + SAFETY_MARGIN_KIB))
MAX_ROOTFS_BYTES_HARD=$((220 * 1024 * 1024))

DEV_OK=0
RUN_OK=0
USB_BOUND=0
USB_UDC=""

rb_is_char_dev() {
    [ -c "$1" ]
}

rb_is_mounted_fstype() {
    check_mp="$1"
    check_fs="$2"
    mounts_file="${PROC_DIR}/mounts"
    [ -r "${mounts_file}" ] || return 1
    found=1
    while read -r _src mp fstype _rest; do
        if [ "${mp}" = "${check_mp}" ] && [ "${fstype}" = "${check_fs}" ]; then
            found=0
            break
        fi
    done < "${mounts_file}"
    return "${found}"
}

rb_emit() {
    msg="[cyberdeck-ramboot] $1"
    printf '%s\n' "${msg}" || true
    if [ "${RUN_OK}" -eq 1 ]; then
        if [ "${DEV_OK}" -eq 1 ]; then
            printf '%s\n' "${msg}" >> "${BOOT_LOG}" 2>/dev/null || true
        else
            printf '%s\n' "${msg}" >> "${BOOT_LOG}" || true
        fi
    fi
    if [ "${DEV_OK}" -eq 1 ] && [ -w "${DEV_KMSG}" ] && rb_is_char_dev "${DEV_KMSG}"; then
        printf '%s\n' "<6>${msg}" >> "${DEV_KMSG}" 2>/dev/null || true
    fi
}

rb_read_meminfo_kib() {
    key="$1"
    memfile="${PROC_DIR}/meminfo"
    [ -r "${memfile}" ] || { printf '0\n'; return 1; }
    val="$(awk -v k="${key}:" '$1 == k { print $2; exit }' "${memfile}")"
    case "${val}" in
        ''|*[!0-9]*) printf '0\n'; return 1 ;;
        *) printf '%s\n' "${val}"; return 0 ;;
    esac
}

rb_check_memory_budget() {
    mem_total_kib="$(rb_read_meminfo_kib MemTotal)"
    mem_avail_kib="$(rb_read_meminfo_kib MemAvailable)"
    if [ "${mem_avail_kib}" -eq 0 ]; then
        mem_avail_kib="$(rb_read_meminfo_kib MemFree)"
    fi
    rb_emit "meminfo: MemTotal=${mem_total_kib}KiB MemAvailable=${mem_avail_kib}KiB RequiredPeak=${MIN_MEM_AVAIL_KIB}KiB"
    if [ "${mem_avail_kib}" -lt "${MIN_MEM_AVAIL_KIB}" ]; then
        rb_emit "RB_STAGE_04_MEM_FAIL avail_kib=${mem_avail_kib} required_kib=${MIN_MEM_AVAIL_KIB}"
        return 1
    fi
    # Cap allowed archive size dynamically so extraction + runtime keep margin.
    dynamic_cap_kib=$((mem_avail_kib - XZ_DICT_BUDGET_KIB - EXTRACTED_BUDGET_KIB - RUNTIME_BUDGET_KIB - SAFETY_MARGIN_KIB))
    dynamic_cap_bytes=$((dynamic_cap_kib * 1024))
    if [ "${dynamic_cap_bytes}" -gt "${MAX_ROOTFS_BYTES_HARD}" ]; then
        ALLOWED_ROOTFS_BYTES="${MAX_ROOTFS_BYTES_HARD}"
    else
        ALLOWED_ROOTFS_BYTES="${dynamic_cap_bytes}"
    fi
    if [ "${ALLOWED_ROOTFS_BYTES}" -lt $((128 * 1024 * 1024)) ]; then
        rb_emit "RB_STAGE_04_MEM_FAIL allowed_archive_bytes=${ALLOWED_ROOTFS_BYTES}"
        return 1
    fi
    rb_emit "RB_STAGE_04_MEM_OK allowed_archive_bytes=${ALLOWED_ROOTFS_BYTES}"
    return 0
}

rb_unbind_usb_gadget() {
    if [ "${USB_BOUND}" -eq 1 ] && [ -e "${USB_GADGET_DIR}/UDC" ]; then
        if [ "${DEV_OK}" -eq 1 ]; then
            printf '\n' > "${USB_GADGET_DIR}/UDC" 2>/dev/null || true
        else
            printf '\n' > "${USB_GADGET_DIR}/UDC" || true
        fi
        USB_BOUND=0
    fi
}

rb_safe_halt() {
    reason="$1"
    rb_emit "RB_FAIL reason=${reason}"
    rb_emit "Safety recovery: internal eMMC untouched; no root shell exposed."
    rb_emit "Power-cycle or hold Power+VolDown to return to bootloader."
    rb_unbind_usb_gadget
    rm -f "${ROOTFS_TAR}"
    rm -rf "${STAGE_TMP_DIR}"
    sleep 15 || true
    if [ "$$" -eq 1 ]; then
        sync || true
        poweroff -f || halt -f || true
        while true; do
            sleep 60 || true
        done
    fi
    exit 1
}

rb_mount_virtual_fs() {
    mkdir -p "${PROC_DIR}" "${SYS_DIR}" "${DEV_DIR}" "${RUN_DIR}" "${NEWROOT_DIR}"

    if ! rb_is_mounted_fstype "${PROC_DIR}" "proc"; then
        mount -t proc proc "${PROC_DIR}"
    fi
    rb_emit "RB_STAGE_02_PROC_OK"

    # Mount devtmpfs BEFORE any /dev/null redirection or character-device check.
    if ! rb_is_mounted_fstype "${DEV_DIR}" "devtmpfs"; then
        if [ -e "${DEV_NULL}" ] && ! rb_is_char_dev "${DEV_NULL}"; then
            rm -f "${DEV_NULL}"
        fi
        mount -t devtmpfs devtmpfs "${DEV_DIR}"
    fi
    if ! rb_is_char_dev "${DEV_NULL}"; then
        rb_emit "RB_STAGE_03_DEV_FAIL dev_null_not_char_dev"
        return 1
    fi
    DEV_OK=1
    mkdir -p "${DEV_DIR}/pts" "${DEV_DIR}/shm"
    if ! rb_is_mounted_fstype "${DEV_DIR}/pts" "devpts"; then
        mount -t devpts devpts "${DEV_DIR}/pts" 2>/dev/null || true
    fi

    if ! rb_is_mounted_fstype "${SYS_DIR}" "sysfs"; then
        mount -t sysfs sysfs "${SYS_DIR}"
    fi
    if ! rb_is_mounted_fstype "${RUN_DIR}" "tmpfs"; then
        mount -t tmpfs -o mode=0755,nosuid,nodev tmpfs "${RUN_DIR}"
    fi
    RUN_OK=1
    mkdir -p "${STAGE_TMP_DIR}"
    rb_emit "RB_STAGE_03_DEV_SYS_RUN_OK build_id=${BUILD_ID}"
    return 0
}

rb_setup_usb_gadget() {
    if ! rb_is_mounted_fstype "${CONFIGFS_DIR}" "configfs"; then
        mkdir -p "${CONFIGFS_DIR}"
        mount -t configfs configfs "${CONFIGFS_DIR}" || {
            rb_emit "RB_STAGE_05_USB_FAIL configfs_mount_failed"
            return 1
        }
    fi

    # Wait up to 30s for ChipIdea UDC registration (e.g. ci_hdrc.0).
    attempt=0
    USB_UDC=""
    while [ "${attempt}" -lt 30 ]; do
        for cand in "${SYS_DIR}"/class/udc/*; do
            if [ -d "${cand}" ]; then
                USB_UDC="${cand##*/}"
                break
            fi
        done
        [ -n "${USB_UDC}" ] && break
        attempt=$((attempt + 1))
        sleep 1
    done
    if [ -z "${USB_UDC}" ]; then
        rb_emit "RB_STAGE_05_USB_FAIL udc_timeout"
        return 1
    fi

    mkdir -p "${USB_GADGET_DIR}/strings/0x409"
    mkdir -p "${USB_GADGET_DIR}/configs/c.1/strings/0x409"
    printf '%s\n' "0x1d6b" > "${USB_GADGET_DIR}/idVendor"
    printf '%s\n' "0x0104" > "${USB_GADGET_DIR}/idProduct"
    printf '%s\n' "0x0100" > "${USB_GADGET_DIR}/bcdDevice"
    printf '%s\n' "0x0200" > "${USB_GADGET_DIR}/bcdUSB"
    printf '%s\n' "CYBERDECK-RAMBOOT" > "${USB_GADGET_DIR}/strings/0x409/serialnumber"
    printf '%s\n' "CyberspaceOS" > "${USB_GADGET_DIR}/strings/0x409/manufacturer"
    printf '%s\n' "TB-X304L RAMBoot Receiver" > "${USB_GADGET_DIR}/strings/0x409/product"
    printf '%s\n' "CDC-ACM Binary Rootfs Transfer" > "${USB_GADGET_DIR}/configs/c.1/strings/0x409/configuration"
    printf '%s\n' "250" > "${USB_GADGET_DIR}/configs/c.1/MaxPower"

    mkdir -p "${USB_GADGET_DIR}/functions/acm.gs0"
    if [ ! -e "${USB_GADGET_DIR}/configs/c.1/acm.gs0" ]; then
        ln -s "${USB_GADGET_DIR}/functions/acm.gs0" "${USB_GADGET_DIR}/configs/c.1/acm.gs0"
    fi

    printf '%s\n' "${USB_UDC}" > "${USB_GADGET_DIR}/UDC"
    USB_BOUND=1

    # Wait up to 15s for /dev/ttyGS0 character device node.
    wait_i=0
    while [ "${wait_i}" -lt 30 ]; do
        if rb_is_char_dev "${DEV_TTYGS0}"; then
            break
        fi
        wait_i=$((wait_i + 1))
        sleep 1
    done
    if ! rb_is_char_dev "${DEV_TTYGS0}"; then
        rb_emit "RB_STAGE_05_USB_FAIL ttyGS0_missing"
        return 1
    fi

    rb_emit "RB_STAGE_05_USB_READY udc=${USB_UDC} serial=CYBERDECK-RAMBOOT dev=${DEV_TTYGS0}"
    return 0
}

rb_receive_staged() {
    if [ ! -x "${RX_BIN}" ]; then
        rb_emit "RB_STAGE_06_RX_FAIL receiver_missing"
        return 1
    fi
    for stage in ${STAGES_ORDER}; do
        case "${stage}" in
            1K)     out_file="${STAGE_TMP_DIR}/stage-1k.bin"; cap_bytes=1024; timeout_ms=60000 ;;
            1M)     out_file="${STAGE_TMP_DIR}/stage-1m.bin"; cap_bytes=1048576; timeout_ms=120000 ;;
            16M)    out_file="${STAGE_TMP_DIR}/stage-16m.bin"; cap_bytes=16777216; timeout_ms=240000 ;;
            ROOTFS) out_file="${ROOTFS_TAR}"; cap_bytes="${ALLOWED_ROOTFS_BYTES}"; timeout_ms=300000 ;;
            *)      rb_emit "RB_STAGE_06_RX_FAIL unknown_stage=${stage}"; return 1 ;;
        esac

        rb_emit "RB_STAGE_06_WAIT stage=${stage} max_bytes=${cap_bytes}"
        retries=0
        stage_ok=0
        while [ "${retries}" -lt 5 ]; do
            retries=$((retries + 1))
            if "${RX_BIN}" \
                --device "${DEV_TTYGS0}" \
                --out "${out_file}" \
                --max-bytes "${cap_bytes}" \
                --stage "${stage}" \
                --status-file "${RX_STATE_FILE}" \
                --timeout-ms "${timeout_ms}"; then
                stage_ok=1
                break
            fi
            rm -f "${out_file}"
            rb_emit "RB_STAGE_06_RETRY stage=${stage} attempt=${retries}"
            sleep 1
        done
        if [ "${stage_ok}" -ne 1 ]; then
            rb_emit "RB_STAGE_06_FAIL stage=${stage}"
            return 1
        fi

        if [ "${stage}" != "ROOTFS" ]; then
            rm -f "${out_file}"
            rb_emit "RB_STAGE_06_STAGE_PASS stage=${stage}"
        else
            actual_sha="$(sha256sum "${ROOTFS_TAR}" | awk '{print $1}')"
            if [ -n "${EXPECTED_ROOTFS_SHA256}" ] && [ "${actual_sha}" != "${EXPECTED_ROOTFS_SHA256}" ]; then
                rm -f "${ROOTFS_TAR}"
                rb_emit "RB_STAGE_06_SHA256_MISMATCH expected=${EXPECTED_ROOTFS_SHA256} actual=${actual_sha}"
                return 1
            fi
            rb_emit "RB_STAGE_06_ROOTFS_VERIFIED sha256=${actual_sha}"
            # Optional zero-delay USB provisioning handshake: wait for PROVISION
            # ONLY when the host explicitly set HELLO flag 0x01 in ROOTFS HELLO.
            if [ -r "${RX_STATE_FILE}" ] && grep -qx "provision_expected=1" "${RX_STATE_FILE}"; then
                rb_emit "RB_STAGE_06_PROVISION_WAIT"
                rm -f "${USB_PROV_HASH_FILE}"
                if "${RX_BIN}" \
                    --device "${DEV_TTYGS0}" \
                    --out "${USB_PROV_HASH_FILE}" \
                    --max-bytes 512 \
                    --stage PROVISION \
                    --status-file "${RX_STATE_FILE}" \
                    --timeout-ms 30000; then
                    chmod 0600 "${USB_PROV_HASH_FILE}"
                    rb_emit "RB_STAGE_06_PROVISION_RECEIVED"
                else
                    rm -f "${USB_PROV_HASH_FILE}"
                    rb_emit "RB_STAGE_06_PROVISION_SKIPPED_FALLBACK_GUI"
                fi
            fi
        fi
    done
    rm -rf "${STAGE_TMP_DIR}"
    return 0
}

rb_extract_and_validate_newroot() {
    # Size /newroot dynamically inside RAM while keeping headroom for systemd/Wayland.
    newroot_mb=$(( (EXTRACTED_BUDGET_KIB + RUNTIME_BUDGET_KIB) / 1024 ))
    rb_emit "RB_STAGE_07_EXTRACT_START tmpfs_size=${newroot_mb}M"
    if ! mount -t tmpfs -o "mode=0755,size=${newroot_mb}M" tmpfs "${NEWROOT_DIR}"; then
        rb_emit "RB_STAGE_07_EXTRACT_FAIL tmpfs_mount_failed"
        return 1
    fi

    # Explicitly capture both unxz and tar exit codes so a corrupt/failing unxz
    # stream fails closed even if BusyBox ash lacks CONFIG_ASH_PIPEFAIL.
    unxz_rc_file="${RUN_DIR}/unxz.rc"
    rm -f "${unxz_rc_file}"
    if ( unxz -c "${ROOTFS_TAR}"; echo "$?" > "${unxz_rc_file}" ) | tar -xpf - -C "${NEWROOT_DIR}"; then
        tar_rc=0
    else
        tar_rc=$?
    fi
    if [ -r "${unxz_rc_file}" ]; then
        unxz_rc="$(cat "${unxz_rc_file}")"
    else
        unxz_rc="1"
    fi
    rm -f "${unxz_rc_file}"
    if [ "${unxz_rc}" != "0" ] || [ "${tar_rc}" -ne 0 ]; then
        rb_emit "RB_STAGE_07_EXTRACT_FAIL unxz_rc=${unxz_rc} tar_rc=${tar_rc}"
        return 1
    fi
    # Immediately release ~137 MiB compressed archive RAM before starting systemd.
    rm -f "${ROOTFS_TAR}"

    for req in \
        "${NEWROOT_DIR}/sbin/init" \
        "${NEWROOT_DIR}/lib/ld-linux-aarch64.so.1" \
        "${NEWROOT_DIR}/usr/bin/cyberdeckd" \
        "${NEWROOT_DIR}/usr/bin/cyberdeckctl" \
        "${NEWROOT_DIR}/usr/bin/cyberdeck-shell" \
        "${NEWROOT_DIR}/usr/local/bin/cyberdeck-session"; do
        if [ ! -e "${req}" ]; then
            rb_emit "RB_STAGE_08_VALIDATE_FAIL missing=${req}"
            return 1
        fi
    done
    rb_emit "RB_STAGE_08_VALIDATE_OK"
    return 0
}

rb_configure_ram_debian() {
    # Prevent automatic internal eMMC mounting; RAM-only fstab + udev guard.
    mkdir -p "${NEWROOT_DIR}/etc/udev/rules.d"
    cat > "${NEWROOT_DIR}/etc/fstab" <<'EOF'
# CyberDeck OS Phase 14B RAM-resident rootfs — internal eMMC intentionally excluded.
tmpfs / tmpfs mode=0755 0 0
tmpfs /tmp tmpfs mode=1777,nosuid,nodev 0 0
EOF

    cat > "${NEWROOT_DIR}/etc/udev/rules.d/99-cyberdeck-no-automount-emmc.rules" <<'EOF'
# CyberDeck OS Phase 14B safety guard: never automount internal eMMC partitions.
KERNEL=="mmcblk0*", ENV{UDISKS_IGNORE}="1", ENV{SYSTEMD_READY}="0"
EOF

    # Install interactive first-boot password setup script and systemd unit
    # bundled in initramfs (p14a-b01 rootfs did not include them; keep root locked).
    fb_sh_dst="${NEWROOT_DIR}/usr/local/lib/cyberdeck/firstboot-password.sh"
    fb_svc_dst="${NEWROOT_DIR}/etc/systemd/system/cyberdeck-firstboot-password.service"
    mkdir -p "${NEWROOT_DIR}/usr/local/lib/cyberdeck" "${NEWROOT_DIR}/etc/systemd/system/multi-user.target.wants"
    # Keep legacy tty firstboot script available as fallback (disabled when GUI setup is present).
    if [ ! -x "${fb_sh_dst}" ] && [ -f "${FIRSTBOOT_SH_SRC}" ]; then
        cp "${FIRSTBOOT_SH_SRC}" "${fb_sh_dst}"
        chmod 0755 "${fb_sh_dst}"
    fi
    if [ ! -f "${fb_svc_dst}" ] && [ -f "${FIRSTBOOT_SVC_SRC}" ]; then
        cp "${FIRSTBOOT_SVC_SRC}" "${fb_svc_dst}"
        chmod 0644 "${fb_svc_dst}"
    fi
    if [ ! -x "${fb_sh_dst}" ] || [ ! -f "${fb_svc_dst}" ]; then
        rb_emit "RB_STAGE_09_FAIL firstboot_missing"
        return 1
    fi

    # Install Phase 14B-b05 / 14C touch-first graphical first-boot overlay if bundled.
    gui_installed=0
    if [ -f "${OVERLAY_DIR}/cyberdeck-firstboot" ] && [ -f "${OVERLAY_DIR}/cyberdeck-provision" ] && [ -f "${OVERLAY_DIR}/cyberdeck-firstboot-launch.sh" ]; then
        mkdir -p "${NEWROOT_DIR}/usr/bin" "${NEWROOT_DIR}/usr/local/bin" "${NEWROOT_DIR}/usr/local/libexec"
        cp "${OVERLAY_DIR}/cyberdeck-firstboot" "${NEWROOT_DIR}/usr/bin/cyberdeck-firstboot"
        chmod 0755 "${NEWROOT_DIR}/usr/bin/cyberdeck-firstboot"
        cp "${OVERLAY_DIR}/cyberdeck-provision" "${NEWROOT_DIR}/usr/local/libexec/cyberdeck-provision"
        chmod 0755 "${NEWROOT_DIR}/usr/local/libexec/cyberdeck-provision"
        cp "${OVERLAY_DIR}/cyberdeck-firstboot-launch.sh" "${NEWROOT_DIR}/usr/local/bin/cyberdeck-firstboot-launch"
        chmod 0755 "${NEWROOT_DIR}/usr/local/bin/cyberdeck-firstboot-launch"
        for unit in cyberdeck-provision.service cyberdeck-firstboot-gui.service cyberdeck-desktop-autostart.service cyberdeck-devd.service cyberdeck-diag.service cyberdeck-diag.timer cyberdeck-zram.service; do
            if [ -f "${OVERLAY_DIR}/${unit}" ]; then
                cp "${OVERLAY_DIR}/${unit}" "${NEWROOT_DIR}/etc/systemd/system/${unit}"
                chmod 0644 "${NEWROOT_DIR}/etc/systemd/system/${unit}"
            fi
        done

        # Install Phase 14C/14G updated binaries + helpers if bundled.
        if [ -f "${OVERLAY_DIR}/cyberdeck-shell" ]; then
            cp "${OVERLAY_DIR}/cyberdeck-shell" "${NEWROOT_DIR}/usr/bin/cyberdeck-shell"
            chmod 0755 "${NEWROOT_DIR}/usr/bin/cyberdeck-shell"
        fi
        if [ -f "${OVERLAY_DIR}/cyberdeckd" ]; then
            cp "${OVERLAY_DIR}/cyberdeckd" "${NEWROOT_DIR}/usr/bin/cyberdeckd"
            chmod 0755 "${NEWROOT_DIR}/usr/bin/cyberdeckd"
        fi
        if [ -f "${OVERLAY_DIR}/cyberdeckctl" ]; then
            cp "${OVERLAY_DIR}/cyberdeckctl" "${NEWROOT_DIR}/usr/bin/cyberdeckctl"
            chmod 0755 "${NEWROOT_DIR}/usr/bin/cyberdeckctl"
        fi
        if [ -f "${OVERLAY_DIR}/cyberdeck-zram-setup.sh" ]; then
            cp "${OVERLAY_DIR}/cyberdeck-zram-setup.sh" "${NEWROOT_DIR}/usr/local/bin/cyberdeck-zram-setup"
            chmod 0755 "${NEWROOT_DIR}/usr/local/bin/cyberdeck-zram-setup"
        fi
        if [ -f "${OVERLAY_DIR}/cyberdeck-power-helper.sh" ]; then
            cp "${OVERLAY_DIR}/cyberdeck-power-helper.sh" "${NEWROOT_DIR}/usr/local/bin/cyberdeck-power-helper"
            chmod 0755 "${NEWROOT_DIR}/usr/local/bin/cyberdeck-power-helper"
        fi
        if [ -f "${OVERLAY_DIR}/cyberdeck-devd" ]; then
            cp "${OVERLAY_DIR}/cyberdeck-devd" "${NEWROOT_DIR}/usr/local/libexec/cyberdeck-devd"
            chmod 0755 "${NEWROOT_DIR}/usr/local/libexec/cyberdeck-devd"
        fi
        if [ -f "${OVERLAY_DIR}/cyberdeck-usb-dev-gadget.sh" ]; then
            cp "${OVERLAY_DIR}/cyberdeck-usb-dev-gadget.sh" "${NEWROOT_DIR}/usr/local/bin/cyberdeck-usb-dev-gadget"
            chmod 0755 "${NEWROOT_DIR}/usr/local/bin/cyberdeck-usb-dev-gadget"
        fi
        if [ -f "${OVERLAY_DIR}/cyberdeck-diag-collect.sh" ]; then
            cp "${OVERLAY_DIR}/cyberdeck-diag-collect.sh" "${NEWROOT_DIR}/usr/local/bin/cyberdeck-diag-collect"
            chmod 0755 "${NEWROOT_DIR}/usr/local/bin/cyberdeck-diag-collect"
        fi

        # Create restricted unprivileged setup user 'cyberdeck-setup' (locked, nologin, no sudo).
        if [ -f "${NEWROOT_DIR}/etc/passwd" ] && ! grep -q "^cyberdeck-setup:" "${NEWROOT_DIR}/etc/passwd"; then
            setup_id=987
            if [ -f "${NEWROOT_DIR}/etc/group" ] && ! grep -q "^cyberdeck-setup:" "${NEWROOT_DIR}/etc/group"; then
                printf 'cyberdeck-setup:x:%s:\n' "${setup_id}" >> "${NEWROOT_DIR}/etc/group"
            fi
            printf 'cyberdeck-setup:x:%s:%s:CyberDeck First-Boot Setup:/run/cyberdeck-setup-xdg:/usr/sbin/nologin\n' \
                "${setup_id}" "${setup_id}" >> "${NEWROOT_DIR}/etc/passwd"
            if [ -f "${NEWROOT_DIR}/etc/shadow" ] && ! grep -q "^cyberdeck-setup:" "${NEWROOT_DIR}/etc/shadow"; then
                printf 'cyberdeck-setup:!:19000:0:99999:7:::\n' >> "${NEWROOT_DIR}/etc/shadow"
            fi
            for grp in video render input; do
                if [ -f "${NEWROOT_DIR}/etc/group" ] && grep -q "^${grp}:" "${NEWROOT_DIR}/etc/group"; then
                    if ! grep -qE "^${grp}:.*[:,]cyberdeck-setup(,|$)" "${NEWROOT_DIR}/etc/group"; then
                        sed -i "s/^\(${grp}:[^:]*:[^:]*:.*\)$/\1,cyberdeck-setup/; s/:,/:/" "${NEWROOT_DIR}/etc/group" || true
                    fi
                fi
            done
        fi
        gui_installed=1
        rb_emit "RB_STAGE_09_GUI_FIRSTBOOT_INSTALLED"
    fi

    # Ensure root remains locked and enable daemon + appropriate first-boot flow.
    if [ -f "${NEWROOT_DIR}/etc/systemd/system/cyberdeck-daemon.service" ]; then
        ln -sfn /etc/systemd/system/cyberdeck-daemon.service \
            "${NEWROOT_DIR}/etc/systemd/system/multi-user.target.wants/cyberdeck-daemon.service"
    fi
    if [ "${gui_installed}" -eq 1 ]; then
        rm -f "${NEWROOT_DIR}/etc/systemd/system/multi-user.target.wants/cyberdeck-firstboot-password.service"
        ln -sfn /etc/systemd/system/cyberdeck-provision.service \
            "${NEWROOT_DIR}/etc/systemd/system/multi-user.target.wants/cyberdeck-provision.service"
        ln -sfn /etc/systemd/system/cyberdeck-firstboot-gui.service \
            "${NEWROOT_DIR}/etc/systemd/system/multi-user.target.wants/cyberdeck-firstboot-gui.service"
        ln -sfn /etc/systemd/system/cyberdeck-desktop-autostart.service \
            "${NEWROOT_DIR}/etc/systemd/system/multi-user.target.wants/cyberdeck-desktop-autostart.service"
        if [ -f "${NEWROOT_DIR}/etc/systemd/system/cyberdeck-diag.service" ]; then
            ln -sfn /etc/systemd/system/cyberdeck-diag.service \
                "${NEWROOT_DIR}/etc/systemd/system/multi-user.target.wants/cyberdeck-diag.service"
        fi
        if [ -f "${NEWROOT_DIR}/etc/systemd/system/cyberdeck-diag.timer" ]; then
            mkdir -p "${NEWROOT_DIR}/etc/systemd/system/timers.target.wants"
            ln -sfn /etc/systemd/system/cyberdeck-diag.timer \
                "${NEWROOT_DIR}/etc/systemd/system/timers.target.wants/cyberdeck-diag.timer"
        fi
        if false; then # No developer-channel activation for this test
            ln -sfn /etc/systemd/system/cyberdeck-devd.service \
                "${NEWROOT_DIR}/etc/systemd/system/multi-user.target.wants/cyberdeck-devd.service"
        fi
        if [ -f "${NEWROOT_DIR}/etc/systemd/system/cyberdeck-zram.service" ]; then
            ln -sfn /etc/systemd/system/cyberdeck-zram.service \
                "${NEWROOT_DIR}/etc/systemd/system/multi-user.target.wants/cyberdeck-zram.service"
        fi
    else
        ln -sfn /etc/systemd/system/cyberdeck-firstboot-password.service \
            "${NEWROOT_DIR}/etc/systemd/system/multi-user.target.wants/cyberdeck-firstboot-password.service"
    fi

    # Install non-root Wayland/Cage/Slint auto-launch after interactive tty1 login.
    cyber_home="${NEWROOT_DIR}/home/cyber"
    if [ -d "${cyber_home}" ]; then
        profile_path="${cyber_home}/.profile"
        if [ ! -f "${profile_path}" ] || ! grep -q "cyberdeck-session" "${profile_path}"; then
            cat >> "${profile_path}" <<'EOF'
# CyberDeck OS: launch Cage + Slint shell on tty1 after interactive login.
if [ "$(id -u)" -ne 0 ] && [ "$(tty 2>/dev/null || true)" = "/dev/tty1" ] && [ ! -f "${HOME}/.cyberdeck-no-gui" ]; then
    export WLR_RENDERER="${WLR_RENDERER:-pixman}"
    export SLINT_BACKEND="${SLINT_BACKEND:-winit-software}"
    exec /usr/local/bin/cyberdeck-session
fi
EOF
            chmod 0644 "${profile_path}"
        fi
    fi

    # Preserve build provenance for runtime inspection.
    mkdir -p "${NEWROOT_DIR}/run"
    cat > "${NEWROOT_DIR}/run/cyberdeck-ramboot-info" <<EOF
BUILD_ID=${BUILD_ID}
MODE=RAM_RESIDENT_USB_CDC_ACM
EMMC_MOUNT=BLOCKED
DISPLAY_NAME=CyberspaceOS
EOF
    # /run is moved during switch_root; retain the same info there too.
    mkdir -p "${RUN_DIR}"
    cp "${NEWROOT_DIR}/run/cyberdeck-ramboot-info" "${RUN_DIR}/cyberdeck-ramboot-info"
    rb_emit "RB_STAGE_09_CONFIGURED"
    return 0
}

rb_main() {
    rb_emit "RB_STAGE_01_INIT_ENTERED build_id=${BUILD_ID}"
    rb_mount_virtual_fs || rb_safe_halt "virtual_fs_mount_failed"
    rb_check_memory_budget || rb_safe_halt "insufficient_ram"
    rb_setup_usb_gadget || rb_safe_halt "usb_gadget_failed"
    rb_receive_staged || rb_safe_halt "usb_transfer_failed"
    rb_unbind_usb_gadget
    rb_extract_and_validate_newroot || rb_safe_halt "extract_or_validate_failed"
    rb_configure_ram_debian || rb_safe_halt "debian_config_failed"

    rb_emit "RB_STAGE_10_SWITCH_ROOT target=/sbin/init"
    mkdir -p "${NEWROOT_DIR}/proc" "${NEWROOT_DIR}/sys" "${NEWROOT_DIR}/dev" "${NEWROOT_DIR}/run"
    mount --move "${PROC_DIR}" "${NEWROOT_DIR}/proc"
    mount --move "${SYS_DIR}" "${NEWROOT_DIR}/sys"
    mount --move "${DEV_DIR}" "${NEWROOT_DIR}/dev"
    mount --move "${RUN_DIR}" "${NEWROOT_DIR}/run"

    exec switch_root "${NEWROOT_DIR}" /sbin/init
    rb_safe_halt "switch_root_returned"
}

if [ "${CYBERDECK_RAMBOOT_SOURCE_ONLY:-0}" != "1" ]; then
    rb_main "$@"
fi
