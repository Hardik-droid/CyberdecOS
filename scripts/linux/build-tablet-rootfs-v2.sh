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
INCLUDE_WAYDROID="${CYBERSPACE_INCLUDE_WAYDROID:-0}"
case "$INCLUDE_WAYDROID" in 0|1) ;; *) echo "Invalid Waydroid opt-in" >&2; exit 2;; esac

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
BASE_PKGS="systemd,systemd-sysv,dbus,dbus-user-session,libpam-systemd,udev,pamtester,ca-certificates,iproute2,kmod,procps,sudo,locales,seatd"
GUI_PKGS="labwc,cage,xwayland,wl-clipboard,waybar,wlrctl,wlr-randr,wvkbd,mako-notifier,libnotify-bin,wayland-protocols,libwayland-client0,libxkbcommon0,libfontconfig1,libdrm2,libinput10,libpixman-1-0,mesa-libgallium,libegl-mesa0,libgles2,foot,grim,fonts-dejavu-core,fonts-liberation2"
NET_AUDIO_PKGS="network-manager,polkitd,wpasupplicant,bluez,pipewire,wireplumber,alsa-utils,libspa-0.2-bluetooth"
APP_PKGS="nano,imv,zathura,zathura-pdf-poppler,netsurf-gtk,galculator,htop"
OPTIONAL_PKGS=""
if [ "${INCLUDE_NONFREE_FW}" = "1" ]; then
    OPTIONAL_PKGS="firmware-qcom-soc"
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
# EXPERIMENTAL Android runtime only. Default rootfs stays unchanged. Never
# download Android system/vendor or GApps in the build, never start a container.
if [ "$INCLUDE_WAYDROID" = "1" ]; then
    WAYDROID_VERSION='1.6.3+ds-3~bpo13+1'
    WAYDROID_SHA='6557766c91acd5d22d8949da4828a8369b997a53ec08f145189b756595c0056f'
    sudo mkdir -p "$ROOTFS/etc/apt/sources.list.d" "$ROOTFS/etc/systemd/system/waydroid-container.service.d" "$ROOTFS/usr/local/sbin"
    # Authenticated official backports index; pin the audited package exact version and bytes.
    printf '%s\n' 'deb [signed-by=/usr/share/keyrings/debian-archive-keyring.gpg] https://deb.debian.org/debian trixie-backports main' | sudo tee "$ROOTFS/etc/apt/sources.list.d/cyberspace-waydroid.list" >/dev/null
    sudo install -m 0644 distro/waydroid/10-cyberspace-guard.conf "$ROOTFS/etc/systemd/system/waydroid-container.service.d/10-cyberspace-guard.conf"
    sudo install -m 0755 scripts/linux/cyberspace-waydroid.py "$ROOTFS/usr/local/sbin/cyberspace-waydroid"
    sudo chroot "$ROOTFS" apt-get -o Acquire::Check-Valid-Until=false update
    sudo chroot "$ROOTFS" env DEBIAN_FRONTEND=noninteractive apt-get -y --no-install-recommends --download-only install "waydroid=$WAYDROID_VERSION" dnsmasq-base iproute2
    printf '%s  %s\n' "$WAYDROID_SHA" "$ROOTFS/var/cache/apt/archives/waydroid_${WAYDROID_VERSION}_all.deb" | sudo sha256sum -c -
    sudo chroot "$ROOTFS" env DEBIAN_FRONTEND=noninteractive apt-get -y --no-install-recommends --no-download install "waydroid=$WAYDROID_VERSION" dnsmasq-base iproute2
    sudo systemctl --root="$ROOTFS" disable waydroid-container.service
    # The package ships desktop init/market actions; hide these so no GUI
    # auto-initializer can fetch an unapproved image. Only guarded admin CLI.
    for entry in Waydroid.desktop waydroid.app.install.desktop waydroid.market.desktop; do
        if [ -f "$ROOTFS/usr/share/applications/$entry" ]; then
            sudo sed -i '/^\[Desktop Entry\]$/a NoDisplay=true' "$ROOTFS/usr/share/applications/$entry"
        fi
    done
    sudo chroot "$ROOTFS" sh -c 'command -v waydroid && command -v lxc-start && command -v dnsmasq && command -v nft && command -v unshare && /usr/bin/python3 -c "import gbinder"' >/dev/null
    test "$(sudo chroot "$ROOTFS" dpkg-query -W -f='${Version}' waydroid)" = "$WAYDROID_VERSION"
    # No image staging or emulated Android data inside compressed rootfs.
    for p in /var/lib/waydroid/images/system.img /var/lib/waydroid/images/vendor.img /etc/waydroid-extra/images/system.img /etc/waydroid-extra/images/vendor.img; do
        test ! -e "$ROOTFS$p"
    done
fi
cleanup_mounts
trap - EXIT

# Create unprivileged accounts & keep root locked (no default passwords!)
sudo chroot "${ROOTFS}" passwd -l root
sudo chroot "${ROOTFS}" useradd -m -s /bin/bash -G video,render,input,audio,netdev,bluetooth cyber || true
sudo chroot "${ROOTFS}" passwd -l cyber
sudo chroot "${ROOTFS}" groupadd -r cyberdeck || true
sudo chroot "${ROOTFS}" useradd -r -g cyberdeck -s /usr/sbin/nologin cyberdeck || true
sudo chroot "${ROOTFS}" usermod -aG cyberdeck cyber || true

# Install Phase 15 custom Rust/Slint + Labwc + Phase 14 helper payloads
sudo mkdir -p "${ROOTFS}/usr/bin" "${ROOTFS}/usr/local/bin" "${ROOTFS}/usr/local/libexec" "${ROOTFS}/etc/cyberdeck/labwc" "${ROOTFS}/etc/udev/rules.d" "${ROOTFS}/etc/systemd/journald.conf.d"
for bin in cyberdeckd cyberdeckctl cyberdeck-shell cyberdeck-firstboot cyberdeck-desktop; do
    test -f "${BIN_DIR}/${bin}"
    sudo install -m 0755 "${BIN_DIR}/${bin}" "${ROOTFS}/usr/bin/${bin}"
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
sudo install -m 0755 distro/overlay/usr/local/bin/cyberdeck-session "${ROOTFS}/usr/local/bin/cyberdeck-cage-session"
sudo install -m 0755 distro/labwc/cyberdeck-touch-session.sh "${ROOTFS}/usr/local/bin/cyberdeck-session"
sudo install -m 0755 distro/labwc/cyberdeck-home-action.sh "${ROOTFS}/usr/local/bin/cyberdeck-home-action"
sudo mkdir -p "${ROOTFS}/etc/systemd/system"
sudo install -m 0644 distro/packages/cyberdeck-daemon.service "${ROOTFS}/etc/systemd/system/cyberdeck-daemon.service"
sudo mkdir -p "${ROOTFS}/usr/share/cyberdeck/apps"
for app in config/apps/*.toml; do
    sudo install -m 0644 "${app}" "${ROOTFS}/usr/share/cyberdeck/apps/"
done
printf 'cyberdeck-tbx304l\n' | sudo tee "${ROOTFS}/etc/hostname" >/dev/null
# Display branding only. Preserve Debian ID/version, package metadata, legacy host/device identifiers.
sudo sed -i -e 's/^NAME=.*/NAME="CyberspaceOS"/' -e 's/^PRETTY_NAME=.*/PRETTY_NAME="CyberspaceOS (Debian GNU\/Linux 13)"/' "${ROOTFS}/usr/lib/os-release"
printf '%s\n' 'CyberspaceOS — Debian Linux, RAM session' | sudo tee "${ROOTFS}/etc/issue" >/dev/null
sudo mkdir -p "${ROOTFS}/usr/share/icons/hicolor/scalable/apps" "${ROOTFS}/usr/share/icons/hicolor/64x64/apps" "${ROOTFS}/usr/share/cyberspaceos"
sudo install -m 0644 crates/shell/ui/assets/cyberspaceos-01-drift-black.svg "${ROOTFS}/usr/share/icons/hicolor/scalable/apps/cyberspaceos.svg"
sudo install -m 0644 crates/shell/ui/assets/cyberspaceos-01-drift-black-64.png "${ROOTFS}/usr/share/icons/hicolor/64x64/apps/cyberspaceos.png"
sudo install -m 0644 crates/shell/ui/assets/cyberspaceos-01-drift-black-256.png "${ROOTFS}/usr/share/cyberspaceos/logo.png"
# Dedicated white mark for the fixed dark Waybar / accent Start surface.
sudo install -m 0644 crates/shell/ui/assets/cyberspaceos-01-drift-white-64.png "${ROOTFS}/usr/share/cyberspaceos/logo-white-64.png"
sudo install -m 0644 crates/shell/ui/assets/cyberspaceos-01-drift-white-256.png "${ROOTFS}/usr/share/cyberspaceos/logo-white.png"
sudo truncate -s 0 "${ROOTFS}/etc/machine-id"
sudo rm -f "${ROOTFS}/var/lib/dbus/machine-id"
# Upstream imv desktop files can call 'imv'; retain a fixed-argv compatibility shim.
printf '#!/bin/sh\nexec /usr/bin/imv-wayland "$@"\n' | sudo tee "${ROOTFS}/usr/local/bin/imv" >/dev/null
sudo chmod 0755 "${ROOTFS}/usr/local/bin/imv"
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
for b in labwc cage Xwayland wl-copy wl-paste waybar wlrctl wlr-randr wvkbd-mobintl mako makoctl foot pamtester nmcli nmtui-connect bluetoothctl wpctl imv-wayland zathura netsurf-gtk nano galculator htop cyberdeck-session cyberdeck-desktop cyberdeck-home-action; do
    if ! sudo chroot "${ROOTFS}" sh -c "command -v ${b} >/dev/null 2>&1"; then
        MISSING_BINS="${MISSING_BINS} ${b}"
    fi
done
if [ -n "${MISSING_BINS}" ]; then
    echo "ERROR: Missing required runtime binaries in rootfs v2:${MISSING_BINS}" >&2
    exit 1
fi
sudo install -m 0644 distro/overlay/etc/udev/rules.d/99-cyberdeck-uinput.rules "${ROOTFS}/etc/udev/rules.d/99-cyberdeck-uinput.rules"
sudo install -m 0644 distro/overlay/etc/systemd/journald.conf.d/10-cyberdeck-bounded.conf "${ROOTFS}/etc/systemd/journald.conf.d/10-cyberdeck-bounded.conf"

# Unpack matching ARM64 kernel modules if provided
KREL_INSTALLED="none"
if [ -n "${MODULES_TAR}" ] && [ -f "${MODULES_TAR}" ]; then
    sudo mkdir -p "${ROOTFS}/usr/lib/modules"
    sudo tar -xJf "${MODULES_TAR}" --strip-components=2 -C "${ROOTFS}/usr/lib/modules"
    KREL_INSTALLED="$(ls "${ROOTFS}/lib/modules" | head -n 1 || echo none)"
fi

UNCOMPRESSED_BYTES="$(sudo du -sb "${ROOTFS}" | awk '{print $1}')"
ROOTFS_ENTRIES="$(sudo find "${ROOTFS}" -xdev -print | wc -l)"
sudo chroot "${ROOTFS}" dpkg-query -W -f='${Package}=${Version}\n' | sort > "${OUT_DIR}/packages-v2.txt"
PKG_COUNT="$(wc -l < "${OUT_DIR}/packages-v2.txt")"
sudo env XZ_OPT="-6 -T2" tar --numeric-owner -C "${ROOTFS}" -cJf "${OUT_DIR}/rootfs-tablet-arm64-v2.tar.xz" .
TAR_BYTES="$(wc -c < "${OUT_DIR}/rootfs-tablet-arm64-v2.tar.xz")"
TAR_SHA="$(sha256sum "${OUT_DIR}/rootfs-tablet-arm64-v2.tar.xz" | awk '{print $1}')"

cat > "${OUT_DIR}/manifest-v2.json" <<EOF
{
  "schema_version": 1,
  "phase": "17",
  "display_name": "CyberspaceOS",
  "rootfs": "rootfs-tablet-arm64-v2.tar.xz",
  "sha256": "${TAR_SHA}",
  "size_bytes": ${TAR_BYTES},
  "uncompressed_bytes": ${UNCOMPRESSED_BYTES},
  "filesystem_entries": ${ROOTFS_ENTRIES},
  "packages_installed": ${PKG_COUNT},
  "primary_taskbar": "waybar",
  "notification_daemon": "mako",
  "nonfree_firmware_enabled": ${INCLUDE_NONFREE_FW},
  "waydroid_runtime_opt_in": ${INCLUDE_WAYDROID},
  "android_image_bundled": false,
  "gapps_bundled": false,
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
