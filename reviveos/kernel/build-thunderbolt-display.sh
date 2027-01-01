#!/bin/bash
# Builds what "display only" needs on the iMac (the iMac as a Mac's plain Thunderbolt screen, 1920 x 1080, no app):
#   kernel/out/tb-screen-<kernel>.ko   Linux' thunderbolt driver with the five patches of
#                                      software/revive-thunderbolt-display/test-driver (the last one adds screen.c)
#   kernel/out/tb-show                 puts the Mac's picture on the panel (software/revive-thunderbolt-display/decoder)
# inside.sh puts both into the image when they are there (like the 5K amdgpu driver). Without them the image has no
# Thunderbolt display and revive-tb-option answers "none".
#
# Runs in an amd64 Debian container (Docker), using Debian's own source and headers for that kernel. About 3 minutes.
# The driver fits one kernel only: build again when the image's newer kernel changes (KVER=...).
# Same steps as test-driver/get-source.sh + build.sh and decoder/show-test.sh (the test set-up of iMac3).
set -euo pipefail
cd "$(dirname "$0")/../.."                       # the repository
KVER=${KVER:-7.3.4+deb13-amd64}
T=software/revive-thunderbolt-display
mkdir -p reviveos/kernel/out

docker run --rm --platform linux/amd64 -v "$PWD":/r -w /r -e KVER="$KVER" -e T="$T" debian:trixie bash -c '
set -euo pipefail
SERIES=$(echo "$KVER" | cut -d. -f1-2)          # 7.3
echo "== packages (linux-source-$SERIES, headers $KVER)"
echo "deb http://deb.debian.org/debian trixie-backports main" > /etc/apt/sources.list.d/backports.list
apt-get update -qq
DEBIAN_FRONTEND=noninteractive apt-get install -y -qq --no-install-recommends \
    "linux-headers-$KVER" make gcc libc6-dev kmod xz-utils python3-minimal libdrm-dev pkg-config >/dev/null
cd /tmp && apt-get download -qq "linux-source-$SERIES" && dpkg-deb -x linux-source-$SERIES*.deb s
echo "== source (drivers/thunderbolt) and the five patches"
mkdir -p /tmp/b
tar -xf s/usr/src/linux-source-$SERIES.tar.xz -C /tmp/b --strip-components=3 --wildcards "*/drivers/thunderbolt/*"
cp /r/$T/test-driver/screen.c /tmp/                        # 5-patch-screen.py reads screen.c from its own folder
for p in 1-patch 2-patch-answer 3-patch-flood 4-patch-fast 5-patch-screen; do
    cp "/r/$T/test-driver/$p.py" "/tmp/$p.py"
    python3 -I "/tmp/$p.py" /tmp/b
done
echo "== driver"
make -s -j"$(nproc)" -C "/lib/modules/$KVER/build" M=/tmp/b CONFIG_USB4=m CONFIG_USB4_NET= modules 2>&1 | { grep -vE "^  (CC|LD)" || true; } | tail -30
strip --strip-debug /tmp/b/thunderbolt.ko
cp /tmp/b/thunderbolt.ko "/r/reviveos/kernel/out/tb-screen-$KVER.ko"
modinfo "/r/reviveos/kernel/out/tb-screen-$KVER.ko" | grep -E "^(vermagic|parm: +revive)" | head -5
echo "== tb-show"
D=/r/$T/decoder
gcc -O2 -Wall -Wextra -o /r/reviveos/kernel/out/tb-show $D/tb-show.c $D/tb-show-kms.c $D/sst.c $(pkg-config --cflags --libs libdrm) -lpthread
'
ls -la "reviveos/kernel/out/tb-screen-$KVER.ko" reviveos/kernel/out/tb-show
echo "built. inside.sh picks both up at the next image build."
