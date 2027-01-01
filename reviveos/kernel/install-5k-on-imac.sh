#!/bin/bash
# Puts the patched 5K amdgpu driver (build-amdgpu-5k.sh) on a running Revive Display iMac over SSH and adds a
# boot entry "Revive Display (5K test: newer kernel + Retina iMac patch)". The next boot goes there once only
# (bootctl set-oneshot); if the screen stays black, a power cycle brings back the normal entry.
#   ./install-5k-on-imac.sh [host]      (default reviveos.local)
set -euo pipefail
cd "$(dirname "$0")"
HOST=${1:-reviveos.local}
KVER=7.3.4+deb13-amd64
KO="out/amdgpu-$KVER.ko"
KEYS=../keys
SSH_OPTS=(-i "$KEYS/reviveos-test" -o UserKnownHostsFile="$KEYS/known_hosts" -o StrictHostKeyChecking=accept-new -o ConnectTimeout=10)
ssh-keygen -R "$HOST" -f "$KEYS/known_hosts" >/dev/null 2>&1 || true   # every new image has a new host key

[ -f "$KO" ] || { echo "missing $KO: run build-amdgpu-5k.sh first"; exit 1; }
echo "== copying the driver to $HOST"
scp "${SSH_OPTS[@]}" "$KO" "root@$HOST:/root/amdgpu-5k.ko"

echo "== installing"
ssh "${SSH_OPTS[@]}" "root@$HOST" KVER="$KVER" bash -s <<'REMOTE'
set -euo pipefail
echo "running kernel: $(uname -r)"
dmesg | grep -m3 -i -E "eDP|panel" || true
for f in /sys/class/drm/card*-eDP-1/edid; do
    [ -s "$f" ] && echo "panel EDID id: $(od -An -tx1 -j8 -N4 "$f" | tr -d ' ')"   # APP + product (expect ...ae05/ae06 on iMac17,1)
done
mkdir -p "/lib/modules/$KVER/updates"
install -m 0644 /root/amdgpu-5k.ko "/lib/modules/$KVER/updates/amdgpu.ko"
depmod -a "$KVER"
modinfo -k "$KVER" amdgpu | grep -m1 filename
update-initramfs -u -k "$KVER" >/dev/null
mkdir -p /mnt/esp
# The SSD/stick boot partition = partition 1 of the disk Revive Display runs from. Not LABEL=EFI: the iMac's
# internal macOS disk has an EFI partition with the same label.
ESP=/dev/$(lsblk -no PKNAME "$(findmnt -no SOURCE /)")1
mountpoint -q /mnt/esp || mount "$ESP" /mnt/esp
cp "/boot/initrd.img-$KVER" /mnt/esp/reviveos/initrd-new.img
OPTS=$(sed -n 's/^options *//p' /mnt/esp/loader/entries/reviveos-new.conf)
cat > /mnt/esp/loader/entries/reviveos-5k.conf <<EOF
title   Revive Display (5K test: newer kernel + Retina iMac patch)
linux   /reviveos/vmlinuz-new
initrd  /reviveos/initrd-new.img
options $OPTS radeon.si_support=0 amdgpu.si_support=1 radeon.cik_support=0 amdgpu.cik_support=1 amdgpu.dc=1
EOF
sync
umount /mnt/esp
bootctl set-oneshot reviveos-5k.conf && echo "next boot: reviveos-5k.conf (once)"
REMOTE
echo "== done: reboot the iMac (ssh root@$HOST reboot) to try 5K"
