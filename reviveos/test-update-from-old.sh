#!/bin/bash
# Tests the update from a release with the old names (docs/rename-migration.md) without an iMac: a disk image with the
# old release installed, the old release's own updater run with the new system, then the first start's clean-up.
#   ./test-update-from-old.sh out/release-0.66/revive-display-os-0.66-root.img out/release-0.68/revive-display-os-0.68-root.img
# Needs the reviveos-builder container (build.sh makes it). Work files: <project>/_tmp/update-test
set -euo pipefail
cd "$(dirname "$0")"
OLD=${1:?old root.img}; NEW=${2:?new root.img}
mkdir -p ../_tmp/update-test
# CHAIN=1: two more updates after it (the same system, called 0.98 and 0.99 in lists signed for this test only)
if [ "${CHAIN:-0}" = 1 ]; then
  for v in 0.98 0.99; do
    printf '{"reviveos":{"version":"%s","size":%s,"sha256":"%s"}}' $v "$(stat -f %z "$NEW")" "$(shasum -a 256 "$NEW" | cut -c1-64)" > ../_tmp/update-test/$v.json
    openssl dgst -sha256 -sign keys/revive-update-private.pem -out ../_tmp/update-test/$v.sig ../_tmp/update-test/$v.json
  done
fi
exec docker run --rm --privileged --platform linux/amd64 -v "$(cd .. && pwd)":/work -w /work/reviveos -e CHAIN="${CHAIN:-0}" reviveos-builder \
  bash -euo pipefail -c '
OLD=$1; NEW=$2; W=/work/_tmp/update-test; D=/var/tmp/disk.img; M=/mnt/r
truncate -s 14250M $D      # the partitions as the installer makes them (15 GB together)
printf "label: gpt\nsize=512M, type=EBD0A0A2-B9E5-4433-87C0-68B6B72699C7, name=\"REVIVE OS\"\ntype=0FC63DAF-8483-4772-8E79-3D69D8477DE4, name=\"wolfos\"\n" | sfdisk -q $D
L=$(losetup -fP --show $D)
for p in 1 2; do n=${L}p$p; [ -b $n ] || mknod $n b $(tr : " " < /sys/class/block/${n##*/}/dev); done
mkfs.vfat -n "REVIVE OS" ${L}p1 >/dev/null
dd if=$OLD of=${L}p2 bs=8M status=none; e2fsck -fy ${L}p2 >/dev/null 2>&1 || true; resize2fs ${L}p2 >/dev/null 2>&1
mkdir -p $M; mount ${L}p2 $M; mount ${L}p1 $M/setup
for d in proc sys dev; do mount --bind /$d $M/$d; done; mkdir -p $M/run/wolfos; mount -t tmpfs t $M/run; mkdir -p $M/run/wolfos
# disk and partition names, as udev would have them (lsblk asks there)
mkdir -p $M/run/udev/data
udev() { printf "I:1\nE:ID_FS_LABEL=%s\nE:ID_FS_LABEL_ENC=%s\nE:ID_PART_ENTRY_SCHEME=gpt\nE:ID_PART_ENTRY_NUMBER=%s\nE:ID_PART_ENTRY_NAME=%s\nE:ID_PART_ENTRY_UUID=%s\n" "$2" "$2" $1 "$3" "$(sfdisk --part-uuid $L $1 | tr A-Z a-z)" \
    > $M/run/udev/data/b$(cat /sys/class/block/${L##*/}p$1/dev); }
udev 1 "REVIVE\\x20OS" "REVIVE\\x20OS"; udev 2 wolfos-root wolfos
c() { chroot $M "$@"; }
c lsblk -lnpo NAME,LABEL,PARTLABEL,PARTUUID $L
trap "umount -R $M 2>/dev/null; losetup -d $L; rm -f $D" EXIT
c() { chroot $M "$@"; }
# an iMac in use: name, language, password, a switch, the display user with a file of its own, start files of the old version
c /usr/local/sbin/wolf-name "Shop 2" >/dev/null 2>&1 || true; echo de > $M/etc/wolfos/language; echo 31323334 > $M/etc/wolfos/password; echo speakers=off > $M/etc/wolfos/settings
echo x > $M/home/wolf/mine; echo old > $M/var/log/wolf-update.log; mkdir -p $M/var/lib/wolfos/lockscreen; echo h > $M/var/lib/wolfos/lockscreen/hash
mkdir -p $M/setup/wolfos $M/setup/EFI/Linux $M/setup/loader/entries $M/setup/firmware-backup-1
head -c 90M /dev/urandom > $M/setup/wolfos/vmlinuz-new; head -c 60M /dev/urandom > $M/setup/EFI/Linux/wolfos.efi; echo 0001 > $M/setup/firmware-backup-1/WolfOS-entry.txt
printf "default wolfos.efi\n" > $M/setup/loader/loader.conf; touch $M/setup/loader/entries/wolfos.conf $M/setup/wolf-diag.txt
mkdir -p $M/mnt/new; mount --bind $(dirname $NEW) $M/mnt/new
echo "== the old updater with the new system"
c /usr/local/sbin/wolf-update /mnt/new/$(basename $NEW) 2>&1 | tail -15
umount $M/mnt/new; rmdir $M/mnt/new
bad=0; ok() { if eval "$2"; then echo "  ok    $1"; else echo "  WRONG $1"; bad=1; fi; }
echo "== until the restart: the old system must still be able to work"
ok "control program back" "[ -x $M/usr/lib/wolfos/wolf-control ]"
ok "control service back" "[ -f $M/etc/systemd/system/wolf-control@.service ]"
ok "its user is known, in the sound group" "c id wolf | grep -q audio"
ok "drives: allowed Macs reach the new settings" "[ \"\$(readlink $M/run/reviveos)\" = /run/wolfos ]"
ok "nothing old starts next time" "! find $M/etc/systemd/system -path \"*.wants/wolf*\" | grep -q ."
ok "new start file is the default" "grep -q \"^default reviveos\" $M/setup/loader/loader.conf"
ok "old start file still there" "[ -s $M/setup/EFI/Linux/wolfos.efi ]"
c sh -c "echo 35363738 > /etc/wolfos/password"      # a password changed before the restart, by the old programs
rm -rf $M/run/reviveos $M/run/wolfos          # the restart: /run starts empty
echo "== first start: clean-up"
c /usr/lib/reviveos/revive-migrate
ok "name kept" "[ \"$(cat $M/etc/reviveos/name)\" = \"Shop 2\" ] && grep -q REVIVE_NAME $M/etc/reviveos/name.env && grep -q \"Shop 2\" $M/etc/avahi/services/revive-display.service"
ok "network name kept" "[ $(cat $M/etc/hostname) = Shop-2 ]"
ok "language, password, switch kept" "[ $(cat $M/etc/reviveos/language) = de ] && [ $(cat $M/etc/reviveos/password) = 35363738 ] && grep -q speakers=off $M/etc/reviveos/settings"
ok "version is the new one" "! grep -q 0.66 $M/etc/reviveos/version && grep -q VERSION= $M/etc/reviveos/version"
ok "display user moved with its files" "[ -f $M/home/revive/mine ] && [ \"$(c stat -c %U /home/revive/mine)\" = revive ]"
ok "its sound service keeps running" "[ -e $M/var/lib/systemd/linger/revive ]"
ok "lock screen data kept" "[ -f $M/var/lib/reviveos/lockscreen/hash ]"
ok "groups intact" "c id revive | grep -q video && c getent group audio | grep -q revive"
ok "start files complete" "[ -s $M/setup/reviveos/vmlinuz ] && [ -s $M/setup/reviveos/initrd.img ]"
ok "file system name" "[ \"$(blkid -o value -s LABEL ${L}p2)\" = reviveos-root ]"
ok "partition name" "sfdisk --part-label $L 2 | grep -qx reviveos"
ok "partition table healthy" "sfdisk -V $L 2>&1 | grep -q \"No errors\""
ok "firmware note renamed" "[ -f $M/setup/firmware-backup-1/ReviveOS-entry.txt ]"
c /usr/lib/reviveos/revive-announce
ok "apps up to 0.59 still find it" "grep -q _wolfcontrol $M/etc/avahi/services/old-names.service && grep -q \"Shop 2\" $M/etc/avahi/services/old-names.service"
c sh -c "mv /etc/reviveos/password /tmp/p; echo hello 0.63 | /usr/lib/reviveos/revive-control; mv /tmp/p /etc/reviveos/password" >/dev/null 2>&1 || true
{ [ -e $M/etc/avahi/services/old-names.service ] && echo answered || echo gone; } > /tmp/first
cp $M/etc/avahi/services/old-names.service /tmp/on 2>/dev/null || c /usr/lib/reviveos/revive-old-names
c sh -c "rm -f /var/lib/reviveos/new-app; /usr/lib/reviveos/revive-old-names; mv /etc/reviveos/password /tmp/p; echo get | /usr/lib/reviveos/revive-control; echo hello 0.62 | /usr/lib/reviveos/revive-control; mv /tmp/p /etc/reviveos/password" >/dev/null 2>&1 || true
ok "a new app first: still answers older ones (14 days from the update)" "grep -q answered /tmp/first"
ok "another Mac with an older app still comes: it keeps answering it" "[ -e $M/var/lib/reviveos/old-app-seen ] && [ -e $M/etc/avahi/services/old-names.service ]"
c touch -d "15 days ago" /var/lib/reviveos/old-app-seen
c sh -c "mv /etc/reviveos/password /tmp/p; echo hello 0.62 | /usr/lib/reviveos/revive-control; mv /tmp/p /etc/reviveos/password" >/dev/null 2>&1 || true
echo "== names left on the device, once the new app has shown its picture"
n=$(find $M $M/setup -xdev -iname "*wolf*" ! -path "$M/proc/*" ! -path "$M/sys/*" ! -path "$M/dev/*" | sort -u); echo "${n:-  none}"; [ -z "$n" ] || bad=1
echo "== the word inside our own files"
grep -rIli wolf $M/etc $M/usr/lib/reviveos $M/usr/local $M/usr/share/reviveos $M/usr/share/plymouth $M/setup $M/root $M/home $M/var/lib/systemd $M/var/log 2>/dev/null | sed "s#^$M#  #" || echo "  none"
ok "old announcement gone, also after a restart" "c /usr/lib/reviveos/revive-announce; [ ! -e $M/etc/avahi/services/old-names.service ]"
if [ "$CHAIN" = 1 ]; then
  rm -f $M/etc/reviveos/password; mkdir -p $M/var/lib/reviveos
  sed -i "s/wolfos-root/reviveos-root/; s/=wolfos$/=reviveos/" $M/run/udev/data/*
  for v in 0.98 0.99; do
    echo "== update to $v through the control program ($(df -h --output=used,avail $M | tail -1 | xargs) used/free)"
    { echo "app 0.99"; echo "update $(od -An -tx1 -v $W/$v.json | tr -d " \n") $(od -An -tx1 -v $W/$v.sig | tr -d " \n")"; cat $NEW; } | c /usr/lib/reviveos/revive-control 2>/dev/null | grep -a "^update" > /tmp/ans || true
    sed "s/^/  iMac: /" /tmp/ans
    ok "$v accepted and installed" "grep -q \"^update done\" /tmp/ans"
    rm -rf $M/run/reviveos; mkdir -p $M/var/lib/reviveos; c touch -d "15 days ago" /var/lib/reviveos/old-app-seen; c /usr/lib/reviveos/revive-old-names done
    [ ! -x $M/usr/lib/reviveos/revive-migrate ] || c /usr/lib/reviveos/revive-migrate >/dev/null 2>&1
    ok "settings still there" "[ \"$(cat $M/etc/reviveos/name)\" = \"Shop 2\" ] && [ $(cat $M/etc/reviveos/language) = de ]"
    ok "saved copy without the download" "[ $(stat -c %s $M/var/backups/reviveos-previous.tar) -lt 2600000000 ]"
    ok "no old names" "! find $M $M/setup -xdev -iname \"*wolf*\" ! -path \"$M/proc/*\" ! -path \"$M/sys/*\" ! -path \"$M/dev/*\" | grep -q ."
  done
fi
[ $bad = 0 ] && echo "ALL OK" || { echo "FAILED"; exit 1; }
' _ "$OLD" "$NEW"
