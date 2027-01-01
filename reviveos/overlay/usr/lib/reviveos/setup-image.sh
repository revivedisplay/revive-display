#!/bin/sh
# Runs once inside the new root file system while the image is built (see inside.sh).
set -e

echo iMac > /etc/hostname
printf '127.0.0.1\tlocalhost\n127.0.1.1\tiMac\n' > /etc/hosts

# The display session runs as this user; it never logs in interactively.
useradd -m -s /usr/sbin/nologin -G video,audio,input,render revive
passwd -l root

chmod 0755 /usr/lib/reviveos/revive-session /usr/lib/reviveos/revive-lock-valid /usr/lib/reviveos/revive-idle-sleep /usr/lib/reviveos/revive-wifi /usr/lib/reviveos/revive-diag-save /usr/lib/reviveos/revive-thunderbolt-power /usr/lib/reviveos/revive-display-rx /usr/lib/reviveos/revive-capture /usr/lib/reviveos/revive-eject-mac /usr/lib/reviveos/revive-brightness /usr/lib/reviveos/revive-ready-link /usr/lib/reviveos/revive-camera /usr/lib/reviveos/revive-camera-feed /usr/lib/reviveos/revive-disk /usr/lib/reviveos/revive-disk-cleanup /usr/lib/reviveos/revive-control /usr/lib/reviveos/revive-tls /usr/lib/reviveos/revive-tls-keys /usr/local/bin/revive-diag /usr/local/sbin/revive-install /usr/local/sbin/revive-uninstall /usr/local/sbin/revive-update /usr/local/sbin/revive-name /usr/local/sbin/revive-setting /usr/local/sbin/revive-language /usr/lib/reviveos/revive-finish-install /usr/lib/reviveos/revive-firstboot /usr/lib/reviveos/revive-disk-allow /usr/lib/reviveos/revive-screen /usr/lib/reviveos/revive-av /usr/lib/reviveos/revive-auth /usr/lib/reviveos/revive-wifi-set /usr/lib/reviveos/revive-wifi-scan /usr/lib/reviveos/revive-backlight /usr/lib/reviveos/revive-boot-entry /usr/lib/reviveos/revive-boot /usr/lib/reviveos/revive-announce /usr/lib/reviveos/revive-sound /usr/lib/reviveos/revive-model /usr/lib/reviveos/revive-settings /usr/lib/reviveos/revive-migrate /usr/lib/reviveos/revive-old-names /usr/lib/wolfos/wolf-finish-install

systemctl enable revive-migrate.service revive-display.service systemd-networkd.service systemd-resolved.service \
  avahi-daemon.service mbpfan.service iwd.service revive-wifi.service revive-settings.service revive-iperf.service revive-diag-save.timer revive-thunderbolt-power.service revive-display-rx.socket revive-input.socket revive-control.socket revive-numlock.service revive-firstboot.service revive-backlight.service revive-brightness.service revive-boot-entry.service revive-announce.service revive-sound.service revive-power.service revive-idle-sleep.service revive-pair-key.service revive-firewall.service revive-tb-display.service ssh.service \
  revive-tls-keys.service revive-display-rx-tls.socket revive-input-tls.socket revive-control-tls.socket
systemctl enable smbd.service
systemctl disable nmbd.service samba-ad-dc.service 2>/dev/null || true
mkdir -p /srv/disks
systemctl set-default graphical.target
# user revive's PipeWire keeps running when the display session pauses (revive-audiod needs it)
mkdir -p /var/lib/systemd/linger && touch /var/lib/systemd/linger/revive
systemctl mask getty@tty1.service   # tty1 belongs to the display session
ln -sf /run/systemd/resolve/stub-resolv.conf /etc/resolv.conf

# Apple UK English keyboard on the text console: build the keymap cache now.
setupcon --save-only || true

# Boot screen: graphics drivers in the initramfs so the animation shows early.
printf 'amdgpu\nradeon\ni915\n' >> /etc/initramfs-tools/modules
plymouth-set-default-theme reviveos
update-initramfs -u -k all

# Fresh identity on first boot.
: > /etc/machine-id
rm -f /var/lib/dbus/machine-id

apt-get clean
rm -rf /var/lib/apt/lists/*
