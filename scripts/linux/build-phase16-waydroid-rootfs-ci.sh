#!/usr/bin/env bash
# Experimental rootfs-only CI entrypoint, not a flashing/boot script.
set -euo pipefail
[ "$#" -eq 4 ] || { echo 'Usage: OUT_DIR ARM64_BIN_DIR EXACT_KERNEL_DIR BUILD_ID' >&2; exit 2; }
[ "${CYBERSPACE_DISPOSABLE_CI:-0}" = 1 ] || { echo 'Refusing outside explicitly approved disposable Linux build runner/VM' >&2; exit 2; }
[ "${CI:-false}" = true ] || { echo 'Disposable CI execution only' >&2; exit 2; }
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT="$(git rev-parse --show-toplevel)"
cd "$PROJECT"
[ -z "$(git status --porcelain --untracked-files=no)" ] || { echo 'Commit the exact source including reviewed guard changes before build' >&2; exit 2; }
COMMIT="$(git rev-parse HEAD)"
OUT="$(realpath -m "$1")"; BIN="$(realpath "$2")"; KERNEL="$(realpath "$3")"; BUILD_ID="$4"
[[ "$BUILD_ID" =~ ^[A-Za-z0-9._-]{1,80}$ ]]
[ ! -e "$OUT" ] || { echo 'Use a new output directory, never overwrite existing build' >&2; exit 2; }
[ ! -e /tmp/p15-rootfs-v2 ] || { echo 'Refusing to touch pre-existing legacy build staging path' >&2; exit 2; }
command -v mmdebstrap >/dev/null; command -v arch-test >/dev/null; command -v qemu-aarch64-static >/dev/null
sudo -n true
arch-test arm64
[ "$(uname -m)" = x86_64 ] || { echo 'Wrapper currently validated against Phase16 x86_64 CI runner expectations' >&2; exit 2; }
VERIFIER="$SCRIPT_DIR/verify_combined_rootfs.py"
mkdir -p "$OUT/reports"
python3 "$VERIFIER" --kernel "$KERNEL" --bins "$BIN" --source-commit "$COMMIT" > "$OUT/reports/input-validation.json"
git ls-files --error-unmatch scripts/linux/cyberspace-waydroid.py distro/waydroid/10-cyberspace-guard.conf >/dev/null
# Existing Phase16 project rootfs workflow, requiring exact experimental modules.
CYBERDECK_INCLUDE_NONFREE_FW=0 CYBERSPACE_INCLUDE_WAYDROID=1 bash scripts/linux/build-tablet-rootfs-v2.sh "$OUT" "$BIN" "$KERNEL/modules-7.1.3-cyberdeck-tbx304l-gapps-exp.tar.xz"
ROOTFS=/tmp/p15-rootfs-v2
# Actual package configuration and harmless ARM64 CLI/import checks, not Android boot.
sudo chroot "$ROOTFS" dpkg --audit > "$OUT/reports/dpkg-audit.txt"
[ ! -s "$OUT/reports/dpkg-audit.txt" ]
sudo chroot "$ROOTFS" /bin/sh -ec 'command -v waydroid; waydroid --version; command -v lxc-start; lxc-start --version; command -v dnsmasq; dnsmasq --version; command -v nft; dpkg-query -W nftables; /usr/bin/python3 -c "import gbinder, dbus, gi; print(\"GBINDER_DBUS_GI_IMPORT_PASS\")"' > "$OUT/reports/runtime-cli.txt"
# QEMU-user Netlink not supported; nft installation/CLI path only, no functional firewall claim.
[ "$(sudo systemctl --root="$ROOTFS" is-enabled waydroid-container.service 2>/dev/null || true)" = disabled ]
if sudo chroot "$ROOTFS" /usr/local/sbin/cyberspace-waydroid preflight > "$OUT/reports/guard-blocked.txt" 2>&1; then
    echo 'Unexpectedly permitted container start on a CI host' >&2; exit 1
fi
grep -q '^BLOCKED:' "$OUT/reports/guard-blocked.txt"
python3 "$VERIFIER" --kernel "$KERNEL" --bins "$BIN" --source-commit "$COMMIT" --rootfs "$OUT" --project "$PROJECT" > "$OUT/reports/combined-rootfs-validation.json"
# Reuse the existing Phase16 RAM-budget and exact rootfs hash guard, but never produce a boot image.
# Generation of a diagnostic init file is temporary only; a RAM-budget failure is a hard CI failure.
INIT="$(mktemp)"; trap 'rm -f "$INIT"' EXIT
python3 scripts/linux/prepare-phase16-init.py --source distro/init/tablet-ramboot-init.sh --manifest "$OUT/manifest-v2.json" --rootfs "$OUT/rootfs-tablet-arm64-v2.tar.xz" --out "$INIT" --report "$OUT/reports/ram-budget.json" --build-id "$BUILD_ID"
sh -n "$INIT"
rm -f "$INIT"; trap - EXIT
python3 - "$OUT" "$BUILD_ID" "$COMMIT" <<'PY'
import json,sys
from pathlib import Path
out=Path(sys.argv[1]); verify=json.loads((out/'reports/combined-rootfs-validation.json').read_text()); ram=json.loads((out/'reports/ram-budget.json').read_text())
result={**verify,'schema_version':1,'build_id':sys.argv[2],'source_commit':sys.argv[3],'artifact_kind':'EXPERIMENTAL_ROOTFS_ONLY','peak_required_kib':ram['peak_required_kib'],'legacy_boot_packager_used':False,'boot_image_bundled':False,'physical_boot':'NOT_TESTED','android_boot':'NOT_TESTED','gapps_bundled':False,'allow_flash':False,'emmc_writes_allowed':False,'rollback_tag':'p14b-b07'}
(out/'experimental-rootfs-manifest.json').write_text(json.dumps(result,indent=2)+'\n')
PY
(cd "$OUT" && sha256sum rootfs-tablet-arm64-v2.tar.xz manifest-v2.json packages-v2.txt experimental-rootfs-manifest.json reports/* > SHA256SUMS && sha256sum -c SHA256SUMS)
echo 'ROOTFS-ONLY artifact validated. NO BOOT IMAGE. NO ANDROID IMAGE. PHYSICAL BOOT NOT TESTED.'
