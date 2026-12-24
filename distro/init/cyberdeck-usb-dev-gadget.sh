#!/bin/sh
# CyberDeck OS Phase 14C.1: Transition USB gadget to authenticated DEV CDC-ACM channel
# after switch_root into Debian. Disabled automatically if /etc/cyberdeck-production exists.
set -eu

if [ -e /etc/cyberdeck-production ]; then
    echo "cyberdeck-usb-dev-gadget: production mode active; dev gadget disabled." >&2
    exit 0
fi

CONFIGFS_DIR="/sys/kernel/config"
GADGET_DIR="${CONFIGFS_DIR}/usb_gadget/cyberdeck_dev"
KEY_DIR="/run/cyberdeck-dev"
KEY_FILE="${KEY_DIR}/dev.key"

mkdir -p "${KEY_DIR}"
chmod 0700 "${KEY_DIR}"

# Generate a fresh 256-bit ephemeral key if none was staged during boot.
# Zero hardcoded keys or default passwords.
if [ ! -f "${KEY_FILE}" ]; then
    head -c 32 /dev/urandom | od -An -tx1 | tr -d ' \n' > "${KEY_FILE}"
    chmod 0600 "${KEY_FILE}"
fi

if ! grep -q " ${CONFIGFS_DIR} configfs " /proc/mounts 2>/dev/null; then
    mkdir -p "${CONFIGFS_DIR}"
    mount -t configfs configfs "${CONFIGFS_DIR}" || exit 0
fi

# Tear down prior ramboot gadget binding cleanly if still present.
if [ -f "${CONFIGFS_DIR}/usb_gadget/cyberdeck_ramboot/UDC" ]; then
    printf '\n' > "${CONFIGFS_DIR}/usb_gadget/cyberdeck_ramboot/UDC" 2>/dev/null || true
fi

UDC_NAME=""
for i in 1 2 3 4 5 6 7 8 9 10; do
    for cand in /sys/class/udc/*; do
        if [ -d "${cand}" ]; then
            UDC_NAME="${cand##*/}"
            break
        fi
    done
    [ -n "${UDC_NAME}" ] && break
    sleep 1
done

if [ -z "${UDC_NAME}" ]; then
    echo "cyberdeck-usb-dev-gadget: no UDC found; continuing without USB dev channel." >&2
    exit 0
fi

mkdir -p "${GADGET_DIR}/strings/0x409" "${GADGET_DIR}/configs/c.1/strings/0x409"
printf '%s\n' "0x1d6b" > "${GADGET_DIR}/idVendor"
printf '%s\n' "0x0104" > "${GADGET_DIR}/idProduct"
printf '%s\n' "0x0100" > "${GADGET_DIR}/bcdDevice"
printf '%s\n' "0x0200" > "${GADGET_DIR}/bcdUSB"
printf '%s\n' "CYBERDECK-DEV" > "${GADGET_DIR}/strings/0x409/serialnumber"
printf '%s\n' "CyberDeck OS" > "${GADGET_DIR}/strings/0x409/manufacturer"
printf '%s\n' "TB-X304L Authenticated Dev Channel" > "${GADGET_DIR}/strings/0x409/product"
printf '%s\n' "CDDV v1 Authenticated Maintenance" > "${GADGET_DIR}/configs/c.1/strings/0x409/configuration"
printf '%s\n' "250" > "${GADGET_DIR}/configs/c.1/MaxPower"

mkdir -p "${GADGET_DIR}/functions/acm.gs0"
if [ ! -e "${GADGET_DIR}/configs/c.1/acm.gs0" ]; then
    ln -s "${GADGET_DIR}/functions/acm.gs0" "${GADGET_DIR}/configs/c.1/acm.gs0"
fi

# Best-effort CDC-NCM USB Ethernet coexistence alongside ACM (Windows 11 inbox WINNCM).
# If the kernel/UDC rejects composite binding, fall back cleanly to ACM-only.
NCM_BOUND=0
if mkdir -p "${GADGET_DIR}/functions/ncm.usb0" 2>/dev/null; then
    mkdir -p "${GADGET_DIR}/os_desc"
    printf '%s\n' "1" > "${GADGET_DIR}/os_desc/use" 2>/dev/null || true
    printf '%s\n' "0xcd" > "${GADGET_DIR}/os_desc/b_vendor_code" 2>/dev/null || true
    printf '%s\n' "MSFT100" > "${GADGET_DIR}/os_desc/qw_sign" 2>/dev/null || true
    mkdir -p "${GADGET_DIR}/functions/ncm.usb0/os_desc/interface.ncm"
    printf '%s\n' "WINNCM" > "${GADGET_DIR}/functions/ncm.usb0/os_desc/interface.ncm/compatible_id" 2>/dev/null || true
    if [ ! -e "${GADGET_DIR}/configs/c.1/ncm.usb0" ]; then
        ln -s "${GADGET_DIR}/functions/ncm.usb0" "${GADGET_DIR}/configs/c.1/ncm.usb0" 2>/dev/null || true
    fi
    if [ ! -e "${GADGET_DIR}/os_desc/c.1" ]; then
        ln -s "${GADGET_DIR}/configs/c.1" "${GADGET_DIR}/os_desc/c.1" 2>/dev/null || true
    fi
    NCM_BOUND=1
fi

if ! printf '%s\n' "${UDC_NAME}" > "${GADGET_DIR}/UDC" 2>/dev/null; then
    # Fall back to ACM-only if composite NCM+ACM bind failed.
    rm -f "${GADGET_DIR}/os_desc/c.1" "${GADGET_DIR}/configs/c.1/ncm.usb0" 2>/dev/null || true
    printf '%s\n' "0" > "${GADGET_DIR}/os_desc/use" 2>/dev/null || true
    NCM_BOUND=0
    printf '%s\n' "${UDC_NAME}" > "${GADGET_DIR}/UDC"
fi

# Bring up private link-local interface only if NCM bound cleanly.
if [ "${NCM_BOUND}" -eq 1 ] && [ -d /sys/class/net/usb0 ] && command -v ip >/dev/null 2>&1; then
    ip addr replace 10.77.0.2/30 dev usb0 2>/dev/null || true
    ip link set usb0 up 2>/dev/null || true
fi

for i in 1 2 3 4 5 6 7 8 9 10; do
    [ -c /dev/ttyGS0 ] && break
    sleep 1
done
echo "CYBERDECK_USB_DEV_GADGET=ACTIVE udc=${UDC_NAME} serial=CYBERDECK-DEV ncm=${NCM_BOUND}"
