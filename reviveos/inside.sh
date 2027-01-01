#!/bin/bash
# Runs inside the builder container (see build.sh). Produces out/revive-os-<version>.img(.xz).
set -euo pipefail
cd "$(dirname "$0")"

VERSION=${VERSION:-0.50}
OUT=out
# Assemble inside the container's own Linux file system: the Mac folder shared into Docker can't hold a
# Linux root (symlinks, permissions). Only the finished image goes to out/.
WORK=/var/tmp/reviveos
ROOT=$WORK/rootfs
# RELEASE=1: an image for other people: no test SSH key, SSH switched off (Mike's own test sticks keep both).
RELEASE=${RELEASE:-0}
# test builds end in "b" (0.71.2b); an image for other people never does
[ "$RELEASE" = 1 ] && case "$VERSION" in *[!0-9.]*|*.*.*) echo "refused: $VERSION is a test version"; exit 1 ;; esac
IMG=$OUT/revive-os-$VERSION.img
[ "$RELEASE" = 1 ] && IMG=$OUT/revive-display-$VERSION.img
ESP_MB=512
SETUP_MB=32
ROOT_MB=3584

mkdir -p "$OUT" "$WORK"

echo "== 1/5 revive-audiod"
# Built in the container's own file system, fresh every time (no stale download locks).
# Under emulation cmake sometimes hangs for good (a child process that never gets reaped): give each
# try 5 minutes and start over from a clean folder, up to 3 times.
for try in 1 2 3; do
  rm -rf "$WORK/build-audiod"
  if timeout -k 10 300 cmake -S ../software -B "$WORK/build-audiod" -G Ninja -DCMAKE_BUILD_TYPE=Release >/dev/null \
     && timeout -k 10 600 cmake --build "$WORK/build-audiod" --target revive-audiod; then
    break
  fi
  echo "   revive-audiod build try $try failed or hung, retrying"
  [ "$try" = 3 ] && exit 1
done

echo "   revive-kms-present (direct 5K output for Revive Display)"
gcc -O2 -Wall -o "$WORK/revive-kms-present" ../software/revive-kms-present/revive-kms-present.c \
    $(pkg-config --cflags --libs libdrm libavcodec libswscale libavutil libva libva-drm) -lm

echo "   revive-input (keyboards and mice to the Mac)"
gcc -O2 -Wall -o "$WORK/revive-input" ../software/revive-input/revive-input.c

echo "== 2/5 root file system (Debian trixie, amd64)"
# The package install (the slow part under emulation) is cached as a tarball keyed by packages.txt;
# rebuilds only redo our own changes on top. Delete out/cache/ to force a fresh install.
PACKAGES=$(grep -v '^\s*#' packages.txt | grep -v '^\s*$' | paste -sd, -)
# The second kernel is pinned (2026-12-25): the patched drivers this script installs (kernel/build-*.sh: 5K amdgpu, CS8409,
# display only) fit one kernel each, and everything was tested on 7.3.4. "linux-image-amd64" from backports moved on to 7.3.8
# overnight and the image silently lost all three for its second kernel. (build-brcmfmac.sh also builds for one kernel, but
# this script does not install that Wi-Fi driver at all yet.) To move on: build the four drivers with KVER=<new> first,
# then build with BPO_KVER=<new>.
BPO_KVER=${BPO_KVER:-7.3.4+deb13-amd64}
KEY=$({ sha256sum packages.txt; echo "$BPO_KVER"; } | sha256sum | cut -c1-16)
CACHE=$OUT/cache/base-$KEY.tar
mkdir -p "$OUT/cache"
if [ ! -f "$CACHE" ]; then
  echo "   installing packages (no cache for this package list yet)"
  rm -f "$OUT"/cache/base-*.tar
  # Second kernel: the pinned one from trixie-backports (BPO_KVER, its own boot entry, for Thunderbolt tests).
  # The stable trixie kernel stays the default. If backports has none, the image just has one kernel.
  mmdebstrap \
    --arch=amd64 --variant=minbase \
    --include="$PACKAGES" \
    --customize-hook="chroot \"\$1\" apt-get install -y -t trixie-backports linux-image-$BPO_KVER || echo \"no backports kernel\"" \
    trixie "$WORK/base.tar" \
    "deb http://deb.debian.org/debian trixie main contrib non-free non-free-firmware" \
    "deb http://deb.debian.org/debian trixie-backports main contrib non-free non-free-firmware"   # .tar = tarball
  cp "$WORK/base.tar" "$CACHE.tmp" && mv "$CACHE.tmp" "$CACHE" && rm -f "$WORK/base.tar"
else
  echo "   reusing cached packages ($CACHE)"
fi
rm -rf "$ROOT"
mkdir -p "$ROOT"
tar -xpf "$CACHE" -C "$ROOT"

echo "   applying Revive Display files"
cp -a --no-preserve=ownership overlay/. "$ROOT"/ && chmod 0700 "$ROOT"/root
mkdir -p "$ROOT"/usr/share/plymouth/themes/reviveos
cp -a --no-preserve=ownership out/gen/plymouth/. "$ROOT"/usr/share/plymouth/themes/reviveos/
install -D -m 0644 out/gen/ready.png "$ROOT"/usr/share/reviveos/ready.png
mkdir -p "$ROOT"/usr/share/reviveos/screens && cp -R out/gen/screens/. "$ROOT"/usr/share/reviveos/screens/   # revive-language
mkdir -p "$ROOT"/etc/reviveos && echo "VERSION=$VERSION" > "$ROOT"/etc/reviveos/version   # revive-update, Check for Updates
install -D -m 0644 out/gen/splash-4k.bmp "$ROOT"/usr/share/reviveos/splash-4k.bmp   # start picture (revive-install)
# the Mac boot menu's name and icon, also for installs and updates (revive-finish-install writes them to REVIVE OS)
install -D -m 0644 ../branding/boot-menu/.disk_label "$ROOT"/usr/share/reviveos/boot-menu/.disk_label
install -D -m 0644 ../branding/boot-menu/.disk_label_2x "$ROOT"/usr/share/reviveos/boot-menu/.disk_label_2x
install -D -m 0644 ../branding/boot-menu/VolumeIcon.icns "$ROOT"/usr/share/reviveos/boot-menu/VolumeIcon.icns
install -D -m 0755 "$WORK/build-audiod/revive-audiod/revive-audiod" "$ROOT"/usr/local/bin/revive-audiod
install -D -m 0755 "$WORK/revive-kms-present" "$ROOT"/usr/local/bin/revive-kms-present
# cage with the Ready picture as its background (cage/build-cage.sh, background.patch), over Debian's
for c in cage/out/cage-*; do
  [ -f "$c" ] && install -m 0755 "$c" "$ROOT"/usr/bin/cage && echo "   cage with background: $(basename "$c")"
done
install -D -m 0755 "$WORK/revive-input" "$ROOT"/usr/local/bin/revive-input
if [ "$RELEASE" = 1 ]; then
  echo "   release image: no test SSH key"
else
  install -D -m 0600 out/gen/authorized_keys "$ROOT"/root/.ssh/authorized_keys && chmod 0700 "$ROOT"/root/.ssh
  # An update never touches /root, so on an iMac that had a public version the key above doesn't arrive: a second copy in
  # /etc/ssh does. The next public version removes both files again (revive-update deletes what it doesn't have).
  install -D -m 0644 out/gen/authorized_keys "$ROOT"/etc/ssh/revive-test-keys
  install -d "$ROOT"/etc/ssh/sshd_config.d
  echo "AuthorizedKeysFile .ssh/authorized_keys /etc/ssh/revive-test-keys" > "$ROOT"/etc/ssh/sshd_config.d/10-revive-test.conf
  install -D -m 0755 ../software/revive-thunderbolt-display/tb-probe "$ROOT"/usr/local/bin/tb-probe
fi

mount -t proc proc "$ROOT/proc"
mount -t sysfs sys "$ROOT/sys"
mount --rbind /dev "$ROOT/dev"
trap 'umount -R "$ROOT/dev" "$ROOT/sys" "$ROOT/proc" 2>/dev/null || true' EXIT
chroot "$ROOT" /usr/lib/reviveos/setup-image.sh
rm -f "$ROOT"/usr/lib/reviveos/setup-image.sh      # only for the build
if [ "$RELEASE" = 1 ]; then                    # no remote login at all on release images (root stays locked)
  chroot "$ROOT" systemctl disable ssh.service ssh.socket >/dev/null 2>&1 || true
  chroot "$ROOT" systemctl mask ssh.service ssh.socket >/dev/null 2>&1 || true
  rm -rf "$ROOT"/root/.ssh
  # test tools: the root console on Ctrl+Alt+F2 (autologin) and the open iperf3 speed-test server
  rm -rf "$ROOT"/etc/systemd/system/getty@tty2.service.d "$ROOT"/etc/systemd/system/autovt@tty2.service.d
  chroot "$ROOT" systemctl disable revive-iperf.service >/dev/null 2>&1 || true
  chroot "$ROOT" systemctl mask revive-iperf.service >/dev/null 2>&1 || true
  echo "   release image: SSH off, no root console on tty2, no iperf3 server"
fi

# Patched amdgpu for the 5K panel (Richard Lane's Retina iMac tile patch, built by kernel/build-amdgpu-5k.sh)
# goes into the kernel it was built for, ahead of the stock driver (updates/), and into its initramfs.
FIVEK_KVER=""
for ko in kernel/out/amdgpu-*.ko; do
  [ -f "$ko" ] || continue
  kv=$(basename "$ko" .ko); kv=${kv#amdgpu-}
  [ -d "$ROOT/lib/modules/$kv" ] || { echo "   (skipping $ko: kernel $kv not in the image)"; continue; }
  install -D -m 0644 "$ko" "$ROOT/lib/modules/$kv/updates/amdgpu.ko"
  chroot "$ROOT" depmod -a "$kv"
  chroot "$ROOT" update-initramfs -u -k "$kv" >/dev/null
  FIVEK_KVER=$kv
  echo "   5K amdgpu patch installed for kernel $kv"
done
# Speaker driver for iMacs with a Cirrus CS8409 chip (kernel/build-cs8409.sh). Kept outside the module tree:
# revive-sound loads it only on tested models (iMac18,3), every other iMac keeps the stock driver.
for ko in kernel/out/snd-hda-codec-cs8409-*.ko.xz; do
  [ -f "$ko" ] || continue
  kv=$(basename "$ko" .ko.xz); kv=${kv#snd-hda-codec-cs8409-}
  [ -d "$ROOT/lib/modules/$kv" ] || { echo "   (skipping $ko: kernel $kv not in the image)"; continue; }
  install -D -m 0644 "$ko" "$ROOT/usr/lib/reviveos/sound/$kv/snd-hda-codec-cs8409.ko.xz"
  echo "   CS8409 speaker driver installed for kernel $kv"
done
# "Display only": this iMac as a Mac's plain Thunderbolt screen (kernel/build-thunderbolt-display.sh builds the driver and
# tb-show; the programs come from software/revive-thunderbolt-display). Kept outside the module tree: revive-tb-display
# loads the driver only while the switch is on (revive-tb-option: off by default, offered only on the tested chip).
# Without the built files the image has no Thunderbolt display and revive-tb-option answers "none".
TB=../software/revive-thunderbolt-display
for ko in kernel/out/tb-screen-*.ko; do
  [ -f "$ko" ] && [ -f kernel/out/tb-show ] || continue
  # Not in a public image while it is in the works (Mike, 2026-12-25); the Thunderbolt cable as a network link is the
  # stock driver and stays. TB_DISPLAY=1 RELEASE=1 puts it in.
  if [ "$RELEASE" = 1 ] && [ "${TB_DISPLAY:-0}" != 1 ]; then echo "   (display only left out of the release image)"; continue; fi
  kv=$(basename "$ko" .ko); kv=${kv#tb-screen-}
  [ -d "$ROOT/lib/modules/$kv" ] || { echo "   (skipping $ko: kernel $kv not in the image)"; continue; }
  install -D -m 0644 "$ko" "$ROOT/usr/lib/reviveos/tb/$kv/tb-screen.ko"
  install -D -m 0755 kernel/out/tb-show "$ROOT/usr/lib/reviveos/tb/tb-show"
  for f in tb-display.py tb-number-test.py tb-pin-test.py tb-chip.py; do install -D -m 0644 "$TB/$f" "$ROOT/usr/lib/reviveos/tb/$f"; done
  echo "   Thunderbolt display (display only) installed for kernel $kv"
done
umount -R "$ROOT/dev" "$ROOT/sys" "$ROOT/proc"
trap - EXIT

echo "== 3/5 boot partition (systemd-boot)"
ROOT_UUID=$(uuidgen)
SETUP_UUID=$(uuidgen)   # the stick's "REVIVE OS" partition: mounted by this, not by its name (an installed iMac has one too)
# Oldest kernel = Debian trixie's own (default); newest = backports (if there is one).
KERNEL=$(ls "$ROOT"/boot/vmlinuz-* | sort -V | head -1)
INITRD="$ROOT/boot/initrd.img-${KERNEL##*/vmlinuz-}"
NEWKERNEL=$(ls "$ROOT"/boot/vmlinuz-* | sort -V | tail -1)
NEWINITRD="$ROOT/boot/initrd.img-${NEWKERNEL##*/vmlinuz-}"
echo "   kernel ${KERNEL##*/vmlinuz-}, newer kernel ${NEWKERNEL##*/vmlinuz-}"
# video=efifb:off: the simple firmware-screen driver would clear the screen right away; without it the screen
# keeps its picture until the graphics driver takes over (the debugging entry keeps it, for its messages).
CMDLINE="root=PARTUUID=$ROOT_UUID rw quiet splash loglevel=0 rd.udev.log_level=0 udev.log_level=0 systemd.show_status=false rd.systemd.show_status=false vt.global_cursor_default=0 video=efifb:off intel_iommu=off panic=15"

rm -f "$WORK/esp.img"
mkfs.vfat -n EFI -C "$WORK/esp.img" $((ESP_MB * 1024)) >/dev/null
mmd -i "$WORK/esp.img" ::/EFI ::/EFI/BOOT ::/loader ::/loader/entries ::/reviveos
mcopy -i "$WORK/esp.img" "$ROOT/usr/lib/systemd/boot/efi/systemd-bootx64.efi" ::/EFI/BOOT/BOOTX64.EFI
# The Mac's boot menu (Option key): name "Revive Display" (label made with bless, see branding/boot-menu) and revive icon
mcopy -i "$WORK/esp.img" ../branding/boot-menu/.disk_label ../branding/boot-menu/.disk_label_2x ::/EFI/BOOT/
mcopy -i "$WORK/esp.img" ../branding/boot-menu/VolumeIcon.icns ::/.VolumeIcon.icns
mcopy -i "$WORK/esp.img" "$KERNEL" ::/reviveos/vmlinuz
mcopy -i "$WORK/esp.img" "$INITRD" ::/reviveos/initrd.img

cat > "$WORK/loader.conf" <<EOF
default reviveos.conf
timeout 10
editor no
EOF
cat > "$WORK/reviveos.conf" <<EOF
title   Revive Display $VERSION
linux   /reviveos/vmlinuz
initrd  /reviveos/initrd.img
options $CMDLINE
EOF
# 2014/2015 5K iMacs (Radeon R9 M2xx/M3xx: Southern / Sea Islands) use the old "radeon" driver by default,
# which only offers the 5K panel a 4K mode. This entry switches them to "amdgpu" with its modern display
# code (DC), the best chance of driving both 5K links. The boot menu shows for 10 s.
cat > "$WORK/reviveos-amdgpu.conf" <<EOF
title   Revive Display $VERSION (amdgpu, 5K test)
linux   /reviveos/vmlinuz
initrd  /reviveos/initrd.img
options $CMDLINE radeon.si_support=0 amdgpu.si_support=1 radeon.cik_support=0 amdgpu.cik_support=1 amdgpu.dc=1
EOF
mcopy -i "$WORK/esp.img" "$WORK/loader.conf" ::/loader/loader.conf
# Debugging: the same system with every message on screen (boot and shutdown); normal entries stay silent.
DEBUGOPTS=$(echo "$CMDLINE" | sed 's/ quiet splash loglevel=0 rd.udev.log_level=0 udev.log_level=0 systemd.show_status=false rd.systemd.show_status=false/ loglevel=7 systemd.show_status=true/; s/ video=efifb:off//; s/ panic=15//')
cat > "$WORK/reviveos-debug.conf" <<EOF
title   Revive Display $VERSION (with messages, for debugging)
linux   /reviveos/vmlinuz
initrd  /reviveos/initrd.img
options $DEBUGOPTS sysctl.kernel.printk="7 4 1 7"
EOF
mcopy -i "$WORK/esp.img" "$WORK/reviveos.conf" "$WORK/reviveos-amdgpu.conf" "$WORK/reviveos-debug.conf" ::/loader/entries/
rm -f "$WORK/reviveos-debug.conf"
if [ "$NEWKERNEL" != "$KERNEL" ]; then
  mcopy -i "$WORK/esp.img" "$NEWKERNEL" ::/reviveos/vmlinuz-new
  mcopy -i "$WORK/esp.img" "$NEWINITRD" ::/reviveos/initrd-new.img
  cat > "$WORK/reviveos-new.conf" <<EOF
title   Revive Display $VERSION (newer kernel ${NEWKERNEL##*/vmlinuz-}, Thunderbolt test)
linux   /reviveos/vmlinuz-new
initrd  /reviveos/initrd-new.img
options $CMDLINE
EOF
  mcopy -i "$WORK/esp.img" "$WORK/reviveos-new.conf" ::/loader/entries/
  # 5K: the newer kernel with the patched amdgpu (Radeon R9 M3xx switched from radeon to amdgpu + DC).
  # Default entry; if the screen stays black, pick another one in the boot menu (shown for 10 s).
  if [ "$FIVEK_KVER" = "${NEWKERNEL##*/vmlinuz-}" ]; then
    cat > "$WORK/reviveos-5k.conf" <<EOF
title   Revive Display $VERSION (5K)
linux   /reviveos/vmlinuz-new
initrd  /reviveos/initrd-new.img
options $CMDLINE radeon.si_support=0 amdgpu.si_support=1 radeon.cik_support=0 amdgpu.cik_support=1 amdgpu.dc=1
EOF
    mcopy -i "$WORK/esp.img" "$WORK/reviveos-5k.conf" ::/loader/entries/
    printf 'default reviveos-5k.conf\ntimeout 10\neditor no\n' > "$WORK/loader.conf"
    mcopy -o -i "$WORK/esp.img" "$WORK/loader.conf" ::/loader/loader.conf
    rm -f "$WORK/reviveos-5k.conf"
  fi
  rm -f "$WORK/reviveos-new.conf"
fi

echo "== 4/5 setup partition (REVIVE OS: wifi.txt, editable on any Mac or PC) and root partition (ext4)"
cat > "$WORK/wifi.txt" <<'TXT'
# Revive Display Wi-Fi
# Type your network name and password after the = signs, save, eject the stick, boot the iMac.
# Leave both empty to use Ethernet only.
SSID=
PASSWORD=
TXT
cat > "$WORK/README.txt" <<TXT
Revive Display $VERSION

Wi-Fi: open wifi.txt, fill in SSID and PASSWORD, save, eject.
Boot: plug this stick into the iMac, hold Option while powering on, pick "EFI Boot".
Older Radeon iMacs (Late 2015 27" R9 M380/M390): hold Space after picking EFI Boot, choose the amdgpu entry.
Test console: Ctrl+Alt+F2 with a USB keyboard (Apple keyboard: Ctrl+Alt+fn+F2), run revive-diag. Ctrl+Alt+F1 (fn) goes back.
TXT
rm -f "$WORK/setup.img"
mkfs.vfat -n "REVIVE OS" -C "$WORK/setup.img" $((SETUP_MB * 1024)) >/dev/null
mcopy -i "$WORK/setup.img" "$WORK/wifi.txt" "$WORK/README.txt" ::/

mkdir -p "$ROOT/setup"
cat > "$ROOT/etc/fstab" <<EOF2
PARTUUID=$ROOT_UUID / ext4 defaults,noatime 0 1
PARTUUID=$SETUP_UUID /setup vfat rw,nofail,umask=022,x-systemd.device-timeout=5s 0 0
EOF2
rm -f "$WORK/root.img"
mkfs.ext4 -q -L reviveos-root -d "$ROOT" "$WORK/root.img" "${ROOT_MB}M"

echo "== 5/5 disk image (GPT)"
rm -f "$IMG"
truncate -s $(( (1 + ESP_MB + SETUP_MB + ROOT_MB + 1) * 1024 * 1024 )) "$IMG"
sfdisk -q "$IMG" <<EOF
label: gpt
start=2048, size=$((ESP_MB * 2048)), type=C12A7328-F81F-11D2-BA4B-00A0C93EC93B, name="EFI"
size=$((SETUP_MB * 2048)), type=EBD0A0A2-B9E5-4433-87C0-68B6B72699C7, uuid=$SETUP_UUID, name="REVIVE OS"
size=$((ROOT_MB * 2048)), type=4F68BCE3-E8CD-4DB1-96E7-FBCAF984B709, uuid=$ROOT_UUID, name="reviveos-root"
EOF
dd if="$WORK/esp.img" of="$IMG" bs=1M seek=1 conv=notrunc status=none
dd if="$WORK/setup.img" of="$IMG" bs=1M seek=$((1 + ESP_MB)) conv=notrunc status=none
dd if="$WORK/root.img" of="$IMG" bs=1M seek=$((1 + ESP_MB + SETUP_MB)) conv=notrunc status=none
rm -f "$WORK/esp.img" "$WORK/setup.img" "$WORK/root.img" "$WORK/wifi.txt" "$WORK/README.txt" "$WORK/loader.conf" "$WORK/reviveos.conf" "$WORK/reviveos-amdgpu.conf"

rm -f "$IMG.xz"   # only the plain image: flash it with Etcher or dd
ls -lh "$IMG"
echo "done: $IMG"
