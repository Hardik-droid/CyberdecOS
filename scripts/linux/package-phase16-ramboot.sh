#!/usr/bin/env bash
# Package a matched temporary-only boot image and rootfs. No connected hardware is used.
set -euo pipefail
[ "$#" -eq 4 ] || { echo "Usage: $0 OUT KERNEL_ARTIFACT_DIR P14_BOOT_ARTIFACT_DIR BUILD_ID" >&2; exit 2; }
OUT="$(realpath "$1")"; KERNEL="$(realpath "$2")"; BASE="$(realpath "$3")"; BUILD_ID="$4"
mkdir -p "$OUT/reports"
(cd "$KERNEL" && sha256sum -c SHA256SUMS)
(cd "$BASE" && sha256sum -c SHA256SUMS)
cp "$KERNEL/Image.gz-dtb" "$OUT/Image.gz-dtb"
STAGE="$(mktemp -d)"
trap 'rm -rf "$STAGE"' EXIT
# Reuse the verified baseline's BusyBox, C receiver, provisioning and signed-off overlays.
gzip -t "$BASE/ramboot-initramfs.cpio.gz"
(cd "$STAGE" && gzip -dc "$BASE/ramboot-initramfs.cpio.gz" | cpio --quiet -id --no-absolute-filenames)
test -x "$STAGE/bin/cyberdeck-usb-rx"
test -x "$STAGE/etc/cyberdeck-overlay/cyberdeck-provision"
python3 scripts/linux/prepare-phase16-init.py --source distro/init/tablet-ramboot-init.sh --manifest "$OUT/manifest-v2.json" \
    --rootfs "$OUT/rootfs-tablet-arm64-v2.tar.xz" --out "$STAGE/init" --report "$OUT/reports/ram-budget.json" --build-id "$BUILD_ID"
chmod 0755 "$STAGE/init"
sh -n "$STAGE/init"
# Leave new runtime Rust binaries in the rootfs, rather than replacing them with the old overlay.
rm -f "$STAGE/etc/cyberdeck-overlay/cyberdeckd" "$STAGE/etc/cyberdeck-overlay/cyberdeckctl" "$STAGE/etc/cyberdeck-overlay/cyberdeck-shell"
# The baseline init overwrites the rootfs firstboot binary. Use the exact current rootfs
# build to ensure the new branding and current firstboot UI reach the tablet.
tar -xJOf "$OUT/rootfs-tablet-arm64-v2.tar.xz" ./usr/bin/cyberdeck-firstboot > "$STAGE/etc/cyberdeck-overlay/cyberdeck-firstboot"
chmod 0755 "$STAGE/etc/cyberdeck-overlay/cyberdeck-firstboot"
test -s "$STAGE/etc/cyberdeck-overlay/cyberdeck-firstboot"
(cd "$STAGE" && find . -print0 | sort -z | cpio --quiet --null -o -H newc --owner=0:0 | gzip -9) > "$OUT/ramboot-initramfs.cpio.gz"
gzip -t "$OUT/ramboot-initramfs.cpio.gz"
python3 scripts/linux/android_bootimg.py pack --kernel "$OUT/Image.gz-dtb" --ramdisk "$OUT/ramboot-initramfs.cpio.gz" \
    --out "$OUT/cyberspace-p17-tbx304l.img" --base 0x80000000 --pagesize 2048 --kernel-offset 0x00000000 \
    --tags-offset 0x03400000 --ramdisk-offset 0x03600000 \
    --cmdline "console=ttyMSM1,115200n8 console=tty0 earlycon=msm_serial_dm,0x78b0000 loglevel=7 clk_ignore_unused pd_ignore_unused cyberdeck.ramboot=1" \
    --verify-json "$OUT/reports/bootimg-verify.json"
python3 - "$OUT" "$BUILD_ID" <<'PACK_PY'
import hashlib, json, sys
from pathlib import Path
out = Path(sys.argv[1])
v = json.loads((out / "reports/bootimg-verify.json").read_text())
ram = json.loads((out / "reports/ram-budget.json").read_text())
assert v["ramdisk_size_bytes"] <= 37 * 1024 * 1024
assert v["memory_layout"]["reserved_memory_conflicts"] == 0
assert v["within_64mib_limit"] is True
manifest = {
 "schema_version": 1, "phase": "17", "display_name": "CyberspaceOS", "target": "tablet-tbx304l", "arch": "arm64",
 "build_id": sys.argv[2], "rootfs": "rootfs-tablet-arm64-v2.tar.xz",
 "sha256": ram["rootfs_sha256"], "boot_image": "cyberspace-p17-tbx304l.img",
 "boot_image_sha256": v["image_sha256"], "allow_flash": False, "emmc_writes_allowed": False,
 "physical_boot": "NOT_TESTED", "rollback_tag": "p14b-b07", "receiver_source_run": 51611701615, "kernel_release": "7.1.3-cyberdeck-tbx304l-gapps-exp",
 "peak_required_kib": ram["peak_required_kib"],
}
(out / "manifest.json").write_text(json.dumps(manifest, indent=2) + "\n")
PACK_PY
cp scripts/windows/Phase15Final.py "$OUT/Phase15Final.py"
cp docs/P17-RAM.md "$OUT/README-PHASE17.md"
(cd "$OUT" && sha256sum cyberspace-p17-tbx304l.img rootfs-tablet-arm64-v2.tar.xz Image.gz-dtb ramboot-initramfs.cpio.gz manifest.json manifest-v2.json Phase15Final.py packages-v2.txt README-PHASE17.md reports/ram-budget.json reports/bootimg-verify.json > SHA256SUMS && sha256sum -c SHA256SUMS)
