#!/bin/bash
# Builds davidjo's snd_hda_macbookpro CS8409 driver (https://github.com/davidjo/snd_hda_macbookpro, GPL)
# for Revive Display's newer kernel. It switches on the speaker amplifiers that Linux's own cs8409 driver
# leaves off on Intel iMacs 2017+ (TAS5764L on the 27" 5K 2017: I2C 0x6C-0x6F, TDM slots 0-3, as in
# Apple's AppleHDA layout 14-16). Used by revive-sound on tested models only.
# Output: kernel/out/snd-hda-codec-cs8409-<kernel>.ko.xz
# Note: needs build-essential in the container; without it gcc fails silently (no error line).
set -euo pipefail
cd "$(dirname "$0")"
KVER=${KVER:-7.3.4+deb13-amd64}
REV=${REV:-1931615d723899f64b352e9e7ed2368c21c49728}   # davidjo HEAD on 2026-12-14
mkdir -p out
docker run --rm --platform linux/amd64 -v "$PWD/out":/o -e KVER="$KVER" -e REV="$REV" debian:trixie bash -c '
set -euo pipefail
echo "deb http://deb.debian.org/debian trixie-backports main" > /etc/apt/sources.list.d/backports.list
apt-get update -qq
DEBIAN_FRONTEND=noninteractive apt-get install -y -qq -t trixie-backports "linux-headers-$KVER" build-essential bc git \
    ca-certificates wget xz-utils patch kmod >/dev/null
mkdir -p "/lib/modules/$KVER" && ln -sf "/usr/src/linux-headers-$KVER" "/lib/modules/$KVER/build"
git clone -q https://github.com/davidjo/snd_hda_macbookpro /w && cd /w && git checkout -q "$REV"
# its last step (depmod) runs for the container'"'"'s own kernel and fails after the driver is built: not an error here
bash install.cirrus.driver.sh -k "$KVER" > /o/cs8409-build.log 2>&1 || true
f=$(find /lib/modules/$KVER /w/build -name "snd-hda-codec-cs8409.ko*" 2>/dev/null | head -1)
[ -n "$f" ] || { echo "no driver built (see out/cs8409-build.log)"; exit 1; }
case "$f" in *.xz) cp "$f" "/o/snd-hda-codec-cs8409-$KVER.ko.xz" ;; *) xz -c "$f" > "/o/snd-hda-codec-cs8409-$KVER.ko.xz" ;; esac
ls -la /o/snd-hda-codec-cs8409-*
'
