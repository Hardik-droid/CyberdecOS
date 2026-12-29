#!/usr/bin/env bash
# Isolated ARM64 kernel/DTB/module build, NO hardware device commands.
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
PROJECT="$(cd "$HERE/../.." && pwd -P)"
BOARD="$PROJECT/device/lenovo-tbx304l"
if [ "$#" != 1 ]; then echo "Usage: $0 NEW_BUILD_DIRECTORY"; exit 2; fi
if [ -e "$1" ]; then echo "Refuse existing output directory"; exit 2; fi
mkdir -p "$1"; D="$(cd "$1" && pwd -P)"
K="$D/linux"; B="$D/kbuild"; O="$D/out-kernel"; M="$D/mod-stage"; mkdir -p "$B" "$O/reports" "$M"
export ARCH=arm64 CROSS_COMPILE=aarch64-linux-gnu- LOCALVERSION=
export KBUILD_BUILD_USER=cyberspace KBUILD_BUILD_HOST=arm64-candidate KBUILD_BUILD_TIMESTAMP='2026-12-29 00:00:00 UTC'
PIN=ff52314fba7f37c54a1d859572ead3784be6e241
git init "$K"; git -C "$K" remote add origin https://github.com/msm89x7-mainline/linux.git
git -C "$K" fetch --depth 1 origin "$PIN"; git -C "$K" checkout --detach FETCH_HEAD
test "$(git -C "$K" rev-parse HEAD)" = "$PIN"
cp "$BOARD/dts/msm8917-lenovo-tbx304l-cyberdeck.dts" "$K/arch/arm64/boot/dts/qcom/"
if ! grep -q msm8917-lenovo-tbx304l-cyberdeck.dtb "$K/arch/arm64/boot/dts/qcom/Makefile"; then
  printf '\ndtb-$(CONFIG_ARCH_QCOM) += msm8917-lenovo-tbx304l-cyberdeck.dtb\n' >> "$K/arch/arm64/boot/dts/qcom/Makefile"
fi
make -C "$K" O="$B" msm8916_defconfig
KCONFIG_CONFIG="$B/.config" "$K/scripts/kconfig/merge_config.sh" -m -O "$B" "$B/.config" \
 "$BOARD/kernel/cyberdeck-diag.fragment.conf" "$BOARD/kernel/cyberdeck-p14-final.fragment.conf" | tee "$O/reports/base-merge.log"
make -C "$K" O="$B" olddefconfig
cp "$B/.config" "$O/reports/baseline-kernel.config"
python3 "$HERE/kconfig_audit.py" --config "$B/.config" --report-out "$O/reports/baseline-config-audit.txt"
KCONFIG_CONFIG="$B/.config" "$K/scripts/kconfig/merge_config.sh" -m -O "$B" "$B/.config" \
 "$BOARD/kernel/cyberdeck-gapps-experimental.fragment.conf" | tee "$O/reports/gapps-merge.log"
make -C "$K" O="$B" olddefconfig
cp "$B/.config" "$O/reports/kernel.config"
"$K/scripts/diffconfig" "$O/reports/baseline-kernel.config" "$O/reports/kernel.config" > "$O/reports/config-delta.txt"
python3 "$HERE/kconfig_audit.py" --config "$B/.config" --report-out "$O/reports/config-audit.txt"
python3 "$HERE/android-kconfig-audit.py" "$B/.config" | tee "$O/reports/gapps-config-audit.txt"
make -C "$K" O="$B" qcom/msm8917-lenovo-tbx304l-cyberdeck.dtb
cp "$B/arch/arm64/boot/dts/qcom/msm8917-lenovo-tbx304l-cyberdeck.dtb" "$O/"
python3 "$HERE/tbx304l_dtb_verify.py" --dtb "$O/msm8917-lenovo-tbx304l-cyberdeck.dtb" --dts-out "$O/reports/msm8917-lenovo-tbx304l-cyberdeck.dts" --json-out "$O/reports/dtb-verify.json"
(cd "$O"; printf '%s  %s\n' fa4fb63df73f8827cd8752b009abee99bd5e47eab8b224d5000a0912877e5536 msm8917-lenovo-tbx304l-cyberdeck.dtb | sha256sum -c -)
KREL="$(make -s -C "$K" O="$B" kernelrelease)"; printf '%s\n' "$KREL" > "$O/reports/kernel-release.txt"
test "$KREL" = '7.1.3-cyberdeck-tbx304l-gapps-exp'
make -C "$K" O="$B" -j"${JOBS:-$(nproc)}" Image.gz modules | tee "$O/reports/kernel-build.log"
cp "$B/arch/arm64/boot/Image.gz" "$O/Image.gz"
cat "$O/Image.gz" "$O/msm8917-lenovo-tbx304l-cyberdeck.dtb" > "$O/Image.gz-dtb"
make -C "$K" O="$B" INSTALL_MOD_PATH="$M" INSTALL_MOD_STRIP=1 modules_install
depmod -b "$M" "$KREL"
# Remove host-only symlinks from runtime module artifact.
if [ -L "$M/lib/modules/$KREL/build" ]; then rm "$M/lib/modules/$KREL/build"; fi
if [ -L "$M/lib/modules/$KREL/source" ]; then rm "$M/lib/modules/$KREL/source"; fi
find "$M/lib/modules/$KREL" -name '*.ko*' | sort > "$O/reports/modules-list.txt"
FIRST_KO="$(head -n 1 "$O/reports/modules-list.txt")"
modinfo -F vermagic "$FIRST_KO" | tee "$O/reports/module-vermagic.txt"
grep -qF "$KREL" "$O/reports/module-vermagic.txt"
(cd "$M" && XZ_OPT=-3 tar -cJf "$O/modules-$KREL.tar.xz" lib/modules)
(cd "$O" && sha256sum Image.gz msm8917-lenovo-tbx304l-cyberdeck.dtb Image.gz-dtb "modules-$KREL.tar.xz" > SHA256SUMS && sha256sum -c SHA256SUMS)
python3 "$HERE/verify-gapps-kernel-output.py" "$O" "$B/vmlinux" | tee "$O/reports/compiled-kernel-verify.json"
echo "Kernel artifact only; no matched rootfs/boot image and no tablet acceptance."
