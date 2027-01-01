#!/bin/bash
# Builds the Broadcom Wi-Fi driver (brcmfmac) for Revive Display's kernel with our patches (brcmfmac-patches/), so the
# iMac's BCM43602 can join WPA2 networks that require PMF (PSK-SHA256 key type), e.g. Wi-Fi 6 routers set to
# "PMF required" on 5 GHz. The 2015 firmware doesn't know that key type; see the patch for the trick.
#
# Output: kernel/out/brcmfmac-<kernel>.ko  (goes to /lib/modules/<kernel>/updates/ on the iMac)
# Runs in an amd64 Debian container (Docker), using Debian's own source and headers for that kernel.
set -euo pipefail
cd "$(dirname "$0")"
KVER=${KVER:-7.3.4+deb13-amd64}
mkdir -p out

docker run --rm --platform linux/amd64 -v "$PWD":/k -e KVER="$KVER" debian:trixie bash -c '
set -euo pipefail
SERIES=$(echo "$KVER" | cut -d. -f1-2)
echo "== packages (linux-source-$SERIES, headers $KVER)"
echo "deb http://deb.debian.org/debian trixie-backports main" > /etc/apt/sources.list.d/backports.list
apt-get update -qq
DEBIAN_FRONTEND=noninteractive apt-get install -y -qq -t trixie-backports \
    "linux-headers-$KVER" "linux-source-$SERIES" make xz-utils patch bc >/dev/null
echo "== source"
mkdir -p /w && cd /w
tar -xf /usr/src/linux-source-$SERIES.tar.xz "linux-source-$SERIES/drivers/net/wireless/broadcom/brcm80211" "linux-source-$SERIES/include"
cd "linux-source-$SERIES"
echo "== patches"
for p in /k/brcmfmac-patches/000*.patch; do
    echo "-- $(basename "$p")"
    patch -p1 --forward --no-backup-if-mismatch < "$p"
done
COMMON="/usr/src/linux-headers-${KVER%-amd64}-common"
mkdir -p "$COMMON/drivers/net/wireless/broadcom"
rm -rf "$COMMON/drivers/net/wireless/broadcom/brcm80211" && ln -s "$PWD/drivers/net/wireless/broadcom/brcm80211" "$COMMON/drivers/net/wireless/broadcom/brcm80211"
echo "== build"
make -s -C "/usr/src/linux-headers-$KVER" M="$PWD/drivers/net/wireless/broadcom/brcm80211/brcmfmac" -j"$(nproc)" \
     CONFIG_BRCMFMAC=m CONFIG_BRCMFMAC_PCIE=y CONFIG_BRCMFMAC_PROTO_MSGBUF=y CONFIG_BRCMFMAC_PROTO_BCDC=y modules
strip --strip-debug drivers/net/wireless/broadcom/brcm80211/brcmfmac/brcmfmac.ko
cp drivers/net/wireless/broadcom/brcm80211/brcmfmac/brcmfmac.ko "/k/out/brcmfmac-$KVER.ko"
modinfo "/k/out/brcmfmac-$KVER.ko" | grep -E "^(vermagic|parm:.*psk)"
echo "== done"
'
