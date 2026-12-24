#!/usr/bin/env bash
# CyberDeck OS Phase 15A — Tablet ARM64 RootFS v2 Builder (Debian 13 Trixie)
# Adds Labwc, NetworkManager, BlueZ, PipeWire, WirePlumber, pamtester, lightweight
# native apps, optional verified non-free-firmware, and matching /lib/modules/<krel>.
# Zero eMMC writes, zero permanent flashing, root remains locked.
set -euo pipefail

OUT_DIR="${1:-out-rootfs-v2}"
BIN_DIR="${2:-/tmp/p15-arm64-bins}"
MODULES_TAR="${3:-}"
SNAPSHOT_MAIN="https://snapshot.debian.org/archive/debian/20261220T204557Z/"
SNAPSHOT_SEC="https://snapshot.debian.org/archive/debian-security/20261220T231429Z/"
KEYRING_SHA256="9ea7778e443144ca490668737a8ab22dd3e748bb99e805e22ec055abeb3c7fac"
INCLUDE_NONFREE_FW="${CYBERDECK_INCLUDE_NONFREE_FW:-0}"

mkdir -p "${OUT_DIR}"
ROOTFS="/tmp/p15-rootfs-v2"
KEYRING_DEB="/tmp/debian-archive-keyring_2025.1_all.deb"
KEYRING_DIR="/tmp/p15-keyring"
KEYRING_GPG="${KEYRING_DIR}/usr/share/keyrings/debian-archive-keyring.gpg"

if [ ! -f "${KEYRING_DEB}" ]; then
    curl -fsSL "${SNAPSHOT_MAIN}pool/main/d/debian-archive-keyring/debian-archive-keyring_2025.1_all.deb" -o "${KEYRING_DEB}"
fi
echo "${KEYRING_SHA256}  ${KEYRING_DEB}" | sha256sum -c -
rm -rf "${KEYRING_DIR}" && mkdir -p "${KEYRING_DIR}"
dpkg-deb -x "${KEYRING_DEB}" "${KEYRING_DIR}"
chmod 0644 "${KEYRING_GPG}"

COMPONENTS="main"
if [ "${INCLUDE_NONFREE_FW}" = "1" ]; then
    COMPONENTS="main,non-free-firmware"
fi

# Strictly excluded: linux-image-*, grub-*, systemd-boot, gnome-*, kde-*, electron*
BASE_PKGS="systemd,systemd-sysv,dbus,libpam-systemd,udev,pamtester,ca-certificates,iproute2,kmod,procps,sudo,locales"
GUI_PKGS="labwc,waybar,mako-notifier,libnotify-bin,wayland-protocols,libwayland-client0,libxkbcommon0,libfontconfig1,libdrm2,libinput10,libpixman-1-0,mesa-libgallium,libegl-mesa0,libgles2,foot,grim,fonts-dejavu-core,fonts-liberation2"
NET_AUDIO_PKGS="network-manager,wpasupplicant,bluez,pipewire,wireplumber,alsa-utils,libspa-0.2-bluetooth"
APP_PKGS="nano,imv,zathura,zathura-pdf-poppler,netsurf-gtk,galculator,htop"
OPTIONAL_PKGS="wvkbd"
if [ "${INCLUDE_NONFREE_FW}" = "1" ]; then
    OPTIONAL_PKGS="${OPTIONAL_PKGS},firmware-qcom-soc"
fi

sudo rm -rf "${ROOTFS}"
sudo mmdebstrap \
    --variant=minbase \
    --architectures=arm64 \
    --components="${COMPONENTS}" \
    --include="${BASE_PKGS},${GUI_PKGS},${NET_AUDIO_PKGS},${APP_PKGS}" \
    --keyring="${KEYRING_GPG}" \
    --aptopt='Acquire::Check-Valid-Until "false"' \
    --setup-hook='mkdir -p "$1/usr/sbin" && printf "#!/bin/sh\nexit 101\n" > "$1/usr/sbin/policy-rc.d" && chmod 0755 "$1/usr/sbin/policy-rc.d"' \
    trixie "${ROOTFS}" "${SNAPSHOT_MAIN}"

cleanup_mounts() {
    for mp in "${ROOTFS}/dev/pts" "${ROOTFS}/dev" "${ROOTFS}/sys" "${ROOTFS}/proc"; do
        mountpoint -q "${mp}" 2>/dev/null && sudo umount "${mp}" || true
    done
}
trap cleanup_mounts EXIT

sudo mkdir -p "${ROOTFS}/etc/apt" "${ROOTFS}/usr/share/keyrings" "${ROOTFS}/proc" "${ROOTFS}/sys" "${ROOTFS}/dev/pts"
sudo install -m 0644 "${KEYRING_GPG}" "${ROOTFS}/usr/share/keyrings/debian-archive-keyring.gpg"
sudo tee "${ROOTFS}/etc/apt/sources.list" >/dev/null <<APT
deb [signed-by=/usr/share/keyrings/debian-archive-keyring.gpg] ${SNAPSHOT_MAIN} trixie ${COMPONENTS//,/ }
deb [signed-by=/usr/share/keyrings/debian-archive-keyring.gpg] ${SNAPSHOT_SEC} trixie-security ${COMPONENTS//,/ }
APT
sudo rm -f "${ROOTFS}/etc/resolv.conf"
sudo cp -L /etc/resolv.conf "${ROOTFS}/etc/resolv.conf"
sudo mount -t proc proc "${ROOTFS}/proc"
sudo mount -t sysfs sysfs "${ROOTFS}/sys"
sudo mount --bind /dev "${ROOTFS}/dev"
sudo mount --bind /dev/pts "${ROOTFS}/dev/pts"

# Best-effort optional packages (recorded honestly if unavailable in snapshot)
MISSING_OPTIONAL=""
for pkg in ${OPTIONAL_PKGS//,/ }; do
    if ! sudo chroot "${ROOTFS}" env DEBIAN_FRONTEND=noninteractive \
        apt-get -o Acquire::Check-Valid-Until=false install -y --no-install-recommends "${pkg}" >/dev/null 2>&1; then
        MISSING_OPTIONAL="${MISSING_OPTIONAL} ${pkg}"
    fi
done
cleanup_mounts
trap - EXIT

# Create unprivileged accounts & keep root locked (no default passwords!)
sudo chroot "${ROOTFS}" passwd -l root
sudo chroot "${ROOTFS}" useradd -m -s /bin/bash -G video,render,input,audio,netdev,bluetooth cyber || true
sudo chroot "${ROOTFS}" passwd -l cyber
sudo chroot "${ROOTFS}" groupadd -r cyberdeck || true
sudo chroot "${ROOTFS}" usermod -aG cyberdeck cyber || true

# Install Phase 15 custom Rust/Slint + Labwc + Phase 14 helper payloads
sudo mkdir -p "${ROOTFS}/usr/bin" "${ROOTFS}/usr/local/bin" "${ROOTFS}/usr/local/libexec" "${ROOTFS}/etc/cyberdeck/labwc" "${ROOTFS}/etc/udev/rules.d" "${ROOTFS}/etc/systemd/journald.conf.d"
for bin in cyberdeckd cyberdeckctl cyberdeck-shell cyberdeck-firstboot cyberdeck-desktop; do
    [ -f "${BIN_DIR}/${bin}" ] && sudo install -m 0755 "${BIN_DIR}/${bin}" "${ROOTFS}/usr/bin/${bin}"
done
for helper in cyberdeck-usb-dev-gadget.sh cyberdeck-diag-collect.sh cyberdeck-zram-setup.sh cyberdeck-power-helper.sh; do
    src="scripts/linux/${helper}"
    [ -f "distro/init/${helper}" ] && src="distro/init/${helper}"
    [ -f "${src}" ] && sudo install -m 0755 "${src}" "${ROOTFS}/usr/local/bin/${helper%.sh}"
done
sudo install -m 0644 distro/labwc/rc.xml "${ROOTFS}/etc/cyberdeck/labwc/rc.xml"
sudo install -m 0644 distro/labwc/menu.xml "${ROOTFS}/etc/cyberdeck/labwc/menu.xml"
sudo install -m 0755 distro/labwc/autostart "${ROOTFS}/etc/cyberdeck/labwc/autostart"
sudo install -m 0755 distro/labwc/cyberdeck-labwc-session.sh "${ROOTFS}/usr/local/bin/cyberdeck-labwc-session"
sudo mkdir -p "${ROOTFS}/usr/share/themes/CyberDeck/labwc" "${ROOTFS}/etc/xdg/waybar" "${ROOTFS}/etc/cyberdeck/mako" "${ROOTFS}/etc/gtk-3.0"
sudo install -m 0644 distro/labwc/themerc "${ROOTFS}/usr/share/themes/CyberDeck/labwc/themerc"
sudo install -m 0644 distro/waybar/config.jsonc "${ROOTFS}/etc/xdg/waybar/config.jsonc"
sudo install -m 0644 distro/waybar/style.css "${ROOTFS}/etc/xdg/waybar/style.css"
sudo install -m 0644 distro/mako/config "${ROOTFS}/etc/cyberdeck/mako/config"
sudo install -m 0644 distro/labwc/gtk-settings.ini "${ROOTFS}/etc/gtk-3.0/settings.ini"

# Trim apt caches, manpages, and docs to save RAM on 2 GiB tablet
sudo rm -rf "${ROOTFS}/var/cache/apt/archives/"*.deb "${ROOTFS}/var/lib/apt/lists/"* \
            "${ROOTFS}/usr/share/doc/"* "${ROOTFS}/usr/share/man/"* "${ROOTFS}/usr/share/info/"* 2>/dev/null || true

# Audit required runtime binaries inside rootfs v2
MISSING_BINS=""
for b in labwc waybar mako foot pamtester nmcli bluetoothctl wpctl imv zathura netsurf-gtk nano galculator htop; do
    if ! sudo chroot "${ROOTFS}" sh -c "command -v ${b} >/dev/null 2>&1"; then
        MISSING_BINS="${MISSING_BINS} ${b}"
    fi
done
if [ -n "${MISSING_BINS}" ]; then
    echo "ERROR: Missing required runtime binaries in rootfs v2:${MISSING_BINS}" >&2
    exit 1
fi
UNCOMPRESSED_BYTES="$(sudo du -sb "${ROOTFS}" | awk '{print $1}')"
sudo install -m 0644 distro/overlay/etc/udev/rules.d/99-cyberdeck-uinput.rules "${ROOTFS}/etc/udev/rules.d/99-cyberdeck-uinput.rules"
sudo install -m 0644 distro/overlay/etc/systemd/journald.conf.d/10-cyberdeck-bounded.conf "${ROOTFS}/etc/systemd/journald.conf.d/10-cyberdeck-bounded.conf"

# Unpack matching ARM64 kernel modules if provided
KREL_INSTALLED="none"
if [ -n "${MODULES_TAR}" ] && [ -f "${MODULES_TAR}" ]; then
    sudo tar -xJf "${MODULES_TAR}" -C "${ROOTFS}"
    KREL_INSTALLED="$(ls "${ROOTFS}/lib/modules" | head -n 1 || echo none)"
fi

sudo chroot "${ROOTFS}" dpkg-query -W -f='${Package}=${Version}\n' | sort > "${OUT_DIR}/packages-v2.txt"
PKG_COUNT="$(wc -l < "${OUT_DIR}/packages-v2.txt")"
sudo tar --numeric-owner -C "${ROOTFS}" -cJf "${OUT_DIR}/rootfs-tablet-arm64-v2.tar.xz" .
TAR_BYTES="$(wc -c < "${OUT_DIR}/rootfs-tablet-arm64-v2.tar.xz")"
TAR_SHA="$(sha256sum "${OUT_DIR}/rootfs-tablet-arm64-v2.tar.xz" | awk '{print $1}')"

cat > "${OUT_DIR}/manifest-v2.json" <<EOF
{
  "schema_version": 1,
  "phase": "15A",
  "rootfs": "rootfs-tablet-arm64-v2.tar.xz",
  "sha256": "${TAR_SHA}",
  "size_bytes": ${TAR_BYTES},
  "uncompressed_bytes": ${UNCOMPRESSED_BYTES},
  "packages_installed": ${PKG_COUNT},
  "primary_taskbar": "waybar",
  "notification_daemon": "mako",
  "nonfree_firmware_enabled": ${INCLUDE_NONFREE_FW},
  "missing_optional_packages": "$(echo "${MISSING_OPTIONAL}" | xargs)",
  "kernel_modules_release": "${KREL_INSTALLED}",
  "default_compositor": "labwc",
  "default_desktop": "cyberdeck-desktop",
  "allow_flash": false,
  "emmc_writes_allowed": false
}
EOF
(cd "${OUT_DIR}" && sha256sum rootfs-tablet-arm64-v2.tar.xz packages-v2.txt manifest-v2.json > SHA256SUMS && sha256sum -c SHA256SUMS)
cat "${OUT_DIR}/manifest-v2.json"
