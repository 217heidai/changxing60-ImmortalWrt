#!/bin/bash
# pack-dev: merge kernel artifact + rootfs artifact into flashable package
set -euo pipefail
KERNEL_DIR="${1:?kernel artifact dir}"
ROOTFS_TAR="${2:?rootfs tar.gz}"
OUT="${3:-changxing60-dev.tar.gz}"
WORK=$(mktemp -d)
tar xzf "$ROOTFS_TAR" -C "$WORK"
rm -rf "$WORK/lib/modules/6."*
mkdir -p "$WORK/lib/modules/5.4.254"
find "$KERNEL_DIR" -name '*.ko' -exec cp {} "$WORK/lib/modules/5.4.254/" \;
cp "$KERNEL_DIR"/arch/arm64/boot/Image "$WORK/boot-Image" 2>/dev/null || cp "$KERNEL_DIR/Image" "$WORK/boot-Image"
tar czf "$OUT" -C "$WORK" .
echo "packed $OUT"
