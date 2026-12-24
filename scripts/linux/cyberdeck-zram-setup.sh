#!/bin/sh
# CyberDeck OS Phase 14G safe ZRAM LZ4 swap setup (2 GiB RAM-resident tablet).
# Configures 512 MiB LZ4 compressed swap ONLY when /sys/block/zram0 exists.
# Graceful no-op on kernels without CONFIG_ZRAM=y. Zero eMMC/storage writes.
set -eu

if [ ! -e /sys/block/zram0 ]; then
    echo "cyberdeck-zram: /sys/block/zram0 unavailable (CONFIG_ZRAM not active); skipping."
    exit 0
fi

# Skip if already active.
if grep -q '^/dev/zram0 ' /proc/swaps 2>/dev/null; then
    echo "cyberdeck-zram: zram0 already active."
    exit 0
fi

if [ -w /sys/block/zram0/comp_algorithm ] && grep -q 'lz4' /sys/block/zram0/comp_algorithm 2>/dev/null; then
    printf 'lz4\n' > /sys/block/zram0/comp_algorithm || true
fi

SIZE_BYTES=$((512 * 1024 * 1024))
printf '%s\n' "${SIZE_BYTES}" > /sys/block/zram0/disksize
mkswap /dev/zram0 >/dev/null
swapon -p 100 /dev/zram0
echo "CYBERDECK_ZRAM=ACTIVE size_mib=512 priority=100"
