#!/bin/bash
# Builds the amdgpu driver for Revive Display's newer kernel with Richard Lane's patch series
# "drm/amd: Enable 2x1 tiled display support on Apple Intel Retina iMacs" (v5, 30 Nov 2026, amd-gfx;
# https://patchwork.freedesktop.org/project/amd-xorg-ddx/ , patches 774489 774488 774485), which lets
# Linux drive the 5K iMac panel at its full 5120 × 2880 (both tiles) instead of 4K.
#
# Output: kernel/out/amdgpu-<kernel>.ko  (goes to /lib/modules/<kernel>/updates/ on the iMac)
# Runs in an amd64 Debian container (Docker), using Debian's own source and headers for that kernel.
set -euo pipefail
cd "$(dirname "$0")"
KVER=${KVER:-7.3.4+deb13-amd64}
mkdir -p out

docker run --rm --platform linux/amd64 -v "$PWD":/k -e KVER="$KVER" debian:trixie bash -c '
set -euo pipefail
SERIES=$(echo "$KVER" | cut -d. -f1-2)          # 7.3
echo "== packages (linux-source-$SERIES, headers $KVER)"
echo "deb http://deb.debian.org/debian trixie-backports main" > /etc/apt/sources.list.d/backports.list
apt-get update -qq
DEBIAN_FRONTEND=noninteractive apt-get install -y -qq -t trixie-backports \
    "linux-headers-$KVER" "linux-source-$SERIES" make xz-utils patch bc >/dev/null
echo "== source"
mkdir -p /w && cd /w
tar -xf /usr/src/linux-source-$SERIES.tar.xz "linux-source-$SERIES/drivers/gpu/drm" "linux-source-$SERIES/include"
cd "linux-source-$SERIES"
echo "== patches"
for p in /k/imac-5k-patches/000*.patch; do
    echo "-- $(basename "$p")"
    patch -p1 --forward --no-backup-if-mismatch < "$p"
done
# Trace headers are included relative to the kernel tree (include/trace/../../drivers/...): make the
# patched driver source visible at that place inside the headers.
COMMON="/usr/src/linux-headers-${KVER%-amd64}-common"
mkdir -p "$COMMON/drivers/gpu"
rm -rf "$COMMON/drivers/gpu/drm" && ln -s "$PWD/drivers/gpu/drm" "$COMMON/drivers/gpu/drm"
echo "== build (this is the long part)"
make -s -C "/usr/src/linux-headers-$KVER" M="$PWD/drivers/gpu/drm/amd/amdgpu" -j"$(nproc)" modules
strip --strip-debug drivers/gpu/drm/amd/amdgpu/amdgpu.ko
cp drivers/gpu/drm/amd/amdgpu/amdgpu.ko "/k/out/amdgpu-$KVER.ko"
modinfo "/k/out/amdgpu-$KVER.ko" | grep -E "^(vermagic|filename)"
ls -la /k/out
echo "== done"
'
