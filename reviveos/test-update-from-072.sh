#!/bin/bash
# The update every user of the public 0.72 will get, without an iMac: a disk image with 0.72 installed as its own first
# start leaves it (slim start files, the trim hook), then the update handed to 0.72's own control program, exactly as the
# Mac app does it, and a look at what is on the disk afterwards.
#   ./test-update-from-072.sh out/release-0.72/revive-display-os-0.72-root.img out/release-0.72.4b
# (second argument: a release folder from make-update.sh with the root image, the signed list and its signature)
# Needs the reviveos-builder container (build.sh makes it). Nothing is kept: the disk image lives inside the container.
set -euo pipefail
cd "$(dirname "$0")"
OLD=${1:?old root.img}; REL=${2:?new release folder}
exec docker run --rm --privileged --platform linux/amd64 -v "$(cd .. && pwd)":/work:ro -w /work/reviveos reviveos-builder \
  bash -euo pipefail -c '
OLD=$1; REL=$2; D=/var/tmp/disk.img; M=/mnt/r
NEW=$(ls $REL/*-root.img); NV=$(python3 -c "import json,sys; print(json.load(open(sys.argv[1]))[\"reviveos\"][\"version\"])" $REL/revive-display-update.json)
truncate -s 14250M $D      # the partitions as the installer makes them (15 GB together)
printf "label: gpt\nsize=512M, type=EBD0A0A2-B9E5-4433-87C0-68B6B72699C7, name=\"REVIVE OS\"\ntype=0FC63DAF-8483-4772-8E79-3D69D8477DE4, name=\"reviveos\"\n" | sfdisk -q $D
L=$(losetup -fP --show $D)
for p in 1 2; do n=${L}p$p; [ -b $n ] || mknod $n b $(tr : " " < /sys/class/block/${n##*/}/dev); done
mkfs.vfat -n "REVIVE OS" ${L}p1 >/dev/null
dd if=$OLD of=${L}p2 bs=8M status=none; e2fsck -fy ${L}p2 >/dev/null 2>&1 || true; resize2fs ${L}p2 >/dev/null 2>&1
mkdir -p $M; mount ${L}p2 $M; mount ${L}p1 $M/setup
for d in proc sys dev; do mount --bind /$d $M/$d; done; mount -t tmpfs t $M/run; mkdir -p $M/run/reviveos $M/run/udev/data
udev() { printf "I:1\nE:ID_FS_LABEL=%s\nE:ID_FS_LABEL_ENC=%s\nE:ID_PART_ENTRY_SCHEME=gpt\nE:ID_PART_ENTRY_NUMBER=%s\nE:ID_PART_ENTRY_NAME=%s\nE:ID_PART_ENTRY_UUID=%s\n" "$2" "$2" $1 "$3" "$(sfdisk --part-uuid $L $1 | tr A-Z a-z)" \
    > $M/run/udev/data/b$(cat /sys/class/block/${L##*/}p$1/dev); }
udev 1 "REVIVE\\x20OS" "REVIVE\\x20OS"; udev 2 reviveos-root reviveos
trap "umount -R $M 2>/dev/null; losetup -d $L; rm -f $D" EXIT
c() { chroot $M "$@"; }
bad=0; ok() { if eval "$2"; then echo "  ok    $1"; else echo "  WRONG $1"; bad=1; fi; }
echo "== 0.72 as its own first start leaves it"
echo "   version: $(cat $M/etc/reviveos/version)"
c /usr/lib/reviveos/revive-finish-install --root / --boot /setup --disk $L --rootpart ${L}p2 --bootpart ${L}p1 2>&1 | sed "s/^/   /" | tail -6 || true
# the slim way of 0.72 depends on the machine it runs on; in this container it may leave full packages. Make them slim
# for sure (what an iMac has): small files, as the first start of 0.72 leaves them.
for f in $M/boot/initrd.img-*; do [ $(stat -c %s $f) -lt 60000000 ] || head -c 25000000 /dev/urandom > $f; done
cp $M/boot/initrd.img-$(ls $M/lib/modules | sort -V | head -1) $M/setup/reviveos/initrd.img 2>/dev/null || true
sed -i "s/^MODULES=.*/MODULES=dep/" $M/etc/initramfs-tools/initramfs.conf
echo "   start files before: $(ls -la $M/setup/reviveos | awk "NR>3{printf \"%s %d MB, \", \$9, \$5/1000000}")"
ok "0.72 has the trim hook" "[ -f $M/etc/initramfs-tools/hooks/zz-reviveos-trim ]"
# an iMac in use
c /usr/local/sbin/revive-name "Shop 2" >/dev/null 2>&1 || true; echo de > $M/etc/reviveos/language; echo speakers=off > $M/etc/reviveos/settings
echo x > $M/home/revive/mine; mkdir -p $M/var/lib/iwd; echo net > $M/var/lib/iwd/Home.psk
echo "== the update to $NV, handed to the control program of 0.72 as the Mac app does"
rm -f $M/etc/reviveos/password
{ echo "app 0.65"; echo "update $(od -An -tx1 -v $REL/revive-display-update.json | tr -d " \n") $(od -An -tx1 -v $REL/revive-display-update.json.sig | tr -d " \n")"; cat $NEW; } \
  | c /usr/lib/reviveos/revive-control 2>/tmp/err | grep -a "^updat" > /tmp/ans || true
sed "s/^/   iMac: /" /tmp/ans
ok "accepted and installed" "grep -q \"^update done $NV\" /tmp/ans"
tail -4 $M/var/log/revive-update.log | sed "s/^/   log: /"
echo "== what is on the disk now"
ok "version is $NV" "grep -q \"VERSION=$NV\" $M/etc/reviveos/version"
ok "name kept" "[ \"$(cat $M/etc/reviveos/name)\" = \"Shop 2\" ] && grep -q \"Shop 2\" $M/etc/avahi/services/revive-display.service"
ok "language and switch kept" "[ $(cat $M/etc/reviveos/language) = de ] && grep -q speakers=off $M/etc/reviveos/settings"
ok "Wi-Fi network kept" "[ -f $M/var/lib/iwd/Home.psk ]"
ok "the display user kept its file" "[ -f $M/home/revive/mine ]"
ok "trim hook gone" "[ ! -e $M/etc/initramfs-tools/hooks/zz-reviveos-trim ]"
ok "boot packages made the full way from now on" "grep -q ^MODULES=most $M/etc/initramfs-tools/initramfs.conf"
for k in $(ls $M/lib/modules); do
  ok "boot package for $k is full ($(( $(stat -c %s $M/boot/initrd.img-$k) / 1000000 )) MB)" "[ $(stat -c %s $M/boot/initrd.img-$k) -ge 60000000 ]"
  n=$(c lsinitramfs /boot/initrd.img-$k | grep -c "si58_mc.bin\|radeon.ko\|amdgpu.ko\|i915.ko\|nouveau.ko\|pitcairn_mc\|bonaire_mc\|tonga_mc\|polaris10_mc\|polaris11_mc\|vega10_asd\|navi10_asd\|hainan_ce\|oland_uvd")
  ok "…with the graphics files of every chip ($n of 14 checked)" "[ $n -ge 14 ]"
done
ok "start files on REVIVE OS are the full ones" "[ $(stat -c %s $M/setup/reviveos/initrd.img) -ge 60000000 ] && [ $(stat -c %s $M/setup/reviveos/initrd-new.img) -ge 60000000 ]"
ok "…and identical to the system'"'"'s" "cmp -s $M/setup/reviveos/initrd-new.img $M/boot/initrd.img-$(ls $M/lib/modules | sort -V | tail -1)"
ok "no half-written files left" "! ls $M/setup/reviveos/*.part $M/setup/EFI/Linux/*.part >/dev/null 2>&1"
ok "a default start entry" "grep -q \"^default reviveos\" $M/setup/loader/loader.conf && [ -s $M/setup/loader/entries/reviveos.conf ]"
echo "   REVIVE OS: $(df -m $M/setup | tail -1 | awk "{print \$3\" MB used, \"\$4\" MB free\"}"); system: $(df -h --output=used,avail $M | tail -1 | xargs) used/free"
ok "saved copy of 0.72 for going back" "[ -s $M/var/backups/reviveos-previous.tar ]"
ok "the download is gone again" "[ ! -e $M/var/lib/reviveos/update/root.img ]"
[ $bad = 0 ] && echo "ALL OK" || { echo "FAILED"; exit 1; }
' _ "$OLD" "$REL"
