#!/bin/bash
# Test of the rule "drives, camera and microphones only to a Mac on a direct Thunderbolt or Ethernet cable" (Mike,
# 2026-12-24), on any Mac or Linux with bash. Nothing is installed: the real programs are copied with their absolute
# paths turned into paths inside a temporary folder, and ip, smbcontrol, systemctl, gst-launch are stand-ins.
#   reviveos/test-cable-only.sh
# What it checks: revive-direct-link (the question itself, with the link an fe80 address arrived on), revive-disk-allow
# (the drive share), revive-control (the "cable" word and the drive list), revive-camera-feed and revive-av (the camera).
# What it can NOT check: revive-audiod (the microphones; it asks revive-direct-link the same way, see OnDirectCable in
# software/revive-audiod/src/main.cpp), a real Samba, a real camera. That needs an iMac.
# (REVIVE_DIRECT_LINK_SRC=<an older revive-direct-link> shows that the test catches the old answer for fe80 addresses.)
here=$(cd "$(dirname "$0")" && pwd); O="$here/overlay/usr/lib/reviveos"
T=$(mktemp -d "${TMPDIR:-/tmp}/cable-only.XXXXXX")     # (no spaces in it: the programs use their paths unquoted)
mkdir -p "$T/lib" "$T/sbin" "$T/bin" "$T/run" "$T/var" "$T/etc" "$T/sys" "$T/netif/leases" "$T/avahi" "$T/srv"
trap 'rm -rf "$T"' EXIT
fail=0
ok() { if [ "$1" = 0 ]; then echo "ok   $2"; else echo "FAIL $2"; fail=1; fi; }
stub() { printf '#!/bin/sh\n%s\n' "$2" > "$T/$1"; chmod +x "$T/$1"; }
paths="s#/usr/lib/reviveos/#$T/lib/#g; s#/usr/local/sbin/#$T/sbin/#g; s#/usr/local/bin/#$T/bin/#g; s#/run/reviveos#$T/run#g; s#/var/lib/reviveos#$T/var#g; s#/etc/reviveos#$T/etc#g; s#/sys/class/net#$T/sys#g; s#/run/systemd/netif#$T/netif#g; s#/etc/avahi/services#$T/avahi#g; s#/srv/disks#$T/srv#g"

# --- the network of the stand-in iMac: Thunderbolt cable, Ethernet to a router, a second Ethernet port straight to a Mac, Wi-Fi
for d in thunderbolt0 enp4s0f0 enp9s0 wlan0; do mkdir -p "$T/sys/$d"; done
echo 2 > "$T/sys/enp4s0f0/ifindex"; echo 3 > "$T/sys/enp9s0/ifindex"; echo 4 > "$T/sys/wlan0/ifindex"; echo 5 > "$T/sys/thunderbolt0/ifindex"
echo lease > "$T/netif/leases/2"; echo lease > "$T/netif/leases/4"
cat > "$T/routes" <<'R'
fe80::aa enp4s0f0
10.99.0.2 thunderbolt0
192.168.1.5 enp4s0f0
192.168.1.77 wlan0
169.254.9.9 enp9s0
R
cat > "$T/neigh" <<'R'
fe80::aa dev thunderbolt0 lladdr 02:00:00:00:00:01 REACHABLE
10.99.0.2 dev thunderbolt0 lladdr 02:00:00:00:00:01 REACHABLE
192.168.1.5 dev enp4s0f0 lladdr 02:00:00:00:00:02 REACHABLE
192.168.1.1 dev enp4s0f0 lladdr 02:00:00:00:00:03 REACHABLE
192.168.1.77 dev wlan0 lladdr 02:00:00:00:00:04 REACHABLE
169.254.9.9 dev enp9s0 lladdr 02:00:00:00:00:05 REACHABLE
R
cat > "$T/bin/ip" <<IP
#!/bin/sh
T="$T"
case "\$*" in
    "-o route get "*)          d=\$(awk -v a="\$4" '\$1 == a {print \$2}' "\$T/routes"); [ -n "\$d" ] && echo "\$4 dev \$d src 0.0.0.0 uid 0" ;;
    "neigh show to "*)         awk -v a="\$4" '\$1 == a' "\$T/neigh" ;;
    "neigh show dev "*)        awk -v d="\$4" '\$3 == d' "\$T/neigh" ;;
    "neigh")                   cat "\$T/neigh" ;;
    "route show default")      echo "default via 192.168.1.1 dev enp4s0f0 proto dhcp"; echo "default via 192.168.1.1 dev wlan0 proto dhcp metric 600" ;;
    "-6 route show default dev "*) : ;;
esac
IP
chmod +x "$T/bin/ip"
export PATH="$T/bin:$PATH"

# --- 1. the question itself
sed "$paths" "${REVIVE_DIRECT_LINK_SRC:-$O/revive-direct-link}" > "$T/lib/revive-direct-link"; chmod +x "$T/lib/revive-direct-link"
dl() { "$T/lib/revive-direct-link" "$@"; }
dl 'fe80::aa%thunderbolt0';            ok $? "an fe80 address that came in on the Thunderbolt cable: direct (the route lookup alone says Ethernet)"
! dl 'fe80::aa';                       ok $? "the same address without its link: the route lookup decides (Ethernet with a router: not direct)"
! dl 'fe80::aa%wlan0';                 ok $? "an fe80 address that came in on Wi-Fi: not direct"
! dl 'fe80::aa%enp4s0f0';              ok $? "an fe80 address that came in on the Ethernet with a router: not direct"
! dl 'fe80::aa%nosuchlink';            ok $? "a link that does not exist is not believed"
! dl 'fe80::aa%thunderbolt0;x';        ok $? "a link name with other characters is not believed"
! dl '192.168.1.5%thunderbolt0';     ok $? "only fe80 addresses take their link from the address (others: the route lookup)"
dl 10.99.0.2;                          ok $? "an address on the Thunderbolt cable: direct"
dl ::ffff:10.99.0.2;                   ok $? "the same seen through an IPv6 socket: direct"
! dl 192.168.1.5;                      ok $? "a Mac behind the router on the Ethernet: not direct"
! dl 192.168.1.77;                     ok $? "a Mac on Wi-Fi: not direct"
dl 169.254.9.9;                        ok $? "a Mac alone on an Ethernet port without a router: direct"
echo "169.254.9.10 dev enp9s0 lladdr 02:00:00:00:00:06 REACHABLE" >> "$T/neigh"
! dl 169.254.9.9;                      ok $? "two computers on that Ethernet port (a switch): not direct"
sed -i.bak '$d' "$T/neigh"; rm -f "$T/neigh.bak"
! dl '';                               ok $? "no address: not direct"
! dl '10.99.0.2;reboot';               ok $? "an address with other characters: not direct"

# --- 2. the drive share
sed "$paths" "$O/revive-disk-allow" > "$T/lib/revive-disk-allow"; chmod +x "$T/lib/revive-disk-allow"
printf 'pic=""; mine=1; other=0\nis_me() { return 0; }\nhas_settings() { return 1; }\n' > "$T/lib/revive-macs"
stub bin/smbcontrol 'echo "$*" >> "'"$T"'/smb.log"'
allow() { cat "$T/run/smb-allow.conf" 2>/dev/null; }
"$T/lib/revive-disk-allow" 192.168.1.5 > "$T/o" 2>&1
! allow | grep -q 192.168.1.5;         ok $? "a Mac behind the router asks: the drives do not open for it"
grep -qx 192.168.1.5 "$T/run/authorized"; ok $? "...but it is still noted as let in (picture, keyboard: the password list)"
"$T/lib/revive-disk-allow" 192.168.1.77 > "$T/o" 2>&1
! allow | grep -q 192.168.1.77;        ok $? "a Mac on Wi-Fi asks: the drives do not open for it"
"$T/lib/revive-disk-allow" 10.99.0.2 > "$T/o" 2>&1
allow | grep -q '^hosts allow = 127.0.0.1 .*10\.99\.0\.2' && allow | grep -q 'fe80::aa'; ok $? "a Mac on the Thunderbolt cable asks: the drives open for its addresses on the cable"
! allow | grep -Eq '192\.168\.';       ok $? "...and for no address on the network"
: > "$T/smb.log"; "$T/lib/revive-disk-allow" 192.168.1.77 > "$T/o" 2>&1
allow | grep -q '10\.99\.0\.2' && ! grep -q close-share "$T/smb.log"; ok $? "another Mac on Wi-Fi asks meanwhile: the cabled Mac keeps the drives"
# the cable is pulled: the same address is now reached another way (stand-in: its route goes to the router's link)
sed -i.bak 's/^10.99.0.2 thunderbolt0/10.99.0.2 enp4s0f0/' "$T/routes"; rm -f "$T/routes.bak"
: > "$T/smb.log"; "$T/lib/revive-disk-allow" 10.99.0.2 > "$T/o" 2>&1
[ "$(allow)" = "hosts allow = 127.0.0.1" ] && grep -q 'close-share Disks' "$T/smb.log" && grep -q 'drives closed' "$T/o"
ok $? "a Mac that had the drives and is no longer on a direct cable: the share closes"
sed -i.bak 's/^10.99.0.2 enp4s0f0/10.99.0.2 thunderbolt0/' "$T/routes"; rm -f "$T/routes.bak"

# --- 3. the settings port: the word for the app, and the drive list
sed "$paths" "$O/revive-control" > "$T/rc"; cp "$O/revive-readline" "$T/lib/"
stub lib/revive-auth 'case "$1" in has-password) exit 1 ;; nonce) echo n0nce ;; verify) exit 0 ;; set) exit 0 ;; esac'
stub lib/revive-pair 'case "$1" in only-paired) exit 1 ;; fingerprint) echo fp ;; esac'
stub lib/revive-cable-busy 'exit 1'
stub lib/revive-model 'echo 1920x1080'
stub lib/revive-netvisible 'echo yes'
stub lib/revive-firewall 'echo off'
stub lib/revive-boot 'echo "auto=off macos=no"'
stub lib/revive-old-names 'exit 0'
stub lib/revive-tb-option 'echo none'
stub sbin/revive-name 'echo Test'
stub sbin/revive-setting '[ "$1" = volume ] && echo 50 || echo "camera=on speakers=on mic=on"'
stub sbin/revive-language 'echo en'
mkdir -p "$T/srv/Stick One" "$T/srv/Backup"
talk() { ( cd "$T"; printf 'disks\n' | env REMOTE_ADDR="$1" bash ./rc > o 2> e ); }
talk 10.99.0.2
grep -qx 'cable yes' "$T/o";                                  ok $? "Mac on the Thunderbolt cable: the welcome says \"cable yes\""
grep -q "^disks	" "$T/o" && grep -q 'Stick One' "$T/o" && grep -q 'Backup' "$T/o"; ok $? "...and it is told the drives"
talk 192.168.1.77
grep -qx 'cable no' "$T/o";                                   ok $? "Mac on Wi-Fi: the welcome says \"cable no\""
grep -qx 'disks' "$T/o" && ! grep -q 'Stick One' "$T/o";      ok $? "...and it is told of no drive"
grep -q '^panel 1920x1080' "$T/o" && grep -q '^link plain' "$T/o"; ok $? "...the rest of the welcome is as before (picture and keyboard still work)"
talk 'fe80::aa%thunderbolt0'
grep -qx 'cable yes' "$T/o" && grep -q 'Stick One' "$T/o";    ok $? "Mac on the Thunderbolt cable by its fe80 address: cable yes, drives told"

# --- 4. the camera
sed "$paths" "$O/revive-camera-feed" > "$T/lib/revive-camera-feed"; chmod +x "$T/lib/revive-camera-feed"
stub bin/v4l2-ctl 'echo "Video Capture FaceTime HD"'
stub bin/gst-launch-1.0 'echo started >> "'"$T"'/camera.log"'
export REVIVE_DIRECT_LINK_BIN="$T/lib/revive-direct-link"
: > "$T/camera.log"; REMOTE_ADDR=192.168.1.77 "$T/lib/revive-camera-feed" > "$T/o" 2> "$T/e"; rc=$?
[ "$rc" = 0 ] && [ ! -s "$T/camera.log" ] && [ ! -s "$T/o" ] && grep -q 'refused' "$T/e"; ok $? "camera feed asked for over Wi-Fi: nothing is sent, the camera stays off"
: > "$T/camera.log"; REMOTE_ADDR= "$T/lib/revive-camera-feed" > "$T/o" 2> "$T/e"
[ ! -s "$T/camera.log" ];                                     ok $? "camera feed with no address known: nothing is sent"
: > "$T/camera.log"; REMOTE_ADDR=10.99.0.2 "$T/lib/revive-camera-feed" > "$T/o" 2> "$T/e"
[ -s "$T/camera.log" ];                                       ok $? "camera feed asked for over the Thunderbolt cable: it starts"
: > "$T/camera.log"; REMOTE_ADDR='fe80::aa%thunderbolt0' "$T/lib/revive-camera-feed" > "$T/o" 2> "$T/e"
[ -s "$T/camera.log" ];                                       ok $? "the same by the fe80 address: it starts"

sed "$paths" "$O/revive-av" > "$T/lib/revive-av"; chmod +x "$T/lib/revive-av"
stub bin/systemctl 'echo "$*" >> "'"$T"'/systemctl.log"'
CAM="$T/avahi/revive-camera.service"; echo x > "$CAM.off"
: > "$T/systemctl.log"; REMOTE_ADDR=192.168.1.77 "$T/lib/revive-av" on
[ -f "$CAM.off" ] && [ ! -f "$CAM" ] && ! grep -q 'start revive-camera-feed.socket' "$T/systemctl.log"; ok $? "picture over Wi-Fi: the camera is not announced, its port stays closed"
grep -q 'start revive-audiod.service' "$T/systemctl.log";     ok $? "...the sound service still starts (the speakers work; the microphones ask for the cable themselves)"
: > "$T/systemctl.log"; REMOTE_ADDR='fe80::aa%thunderbolt0' "$T/lib/revive-av" on
[ -f "$CAM" ] && grep -q 'start revive-camera-feed.socket' "$T/systemctl.log"; ok $? "picture over the Thunderbolt cable: the camera is announced and its port opens"
: > "$T/systemctl.log"; REMOTE_ADDR=192.168.1.5 "$T/lib/revive-av" on
[ -f "$CAM.off" ] && [ ! -f "$CAM" ] && grep -q 'stop revive-camera-feed.socket' "$T/systemctl.log"; ok $? "the picture moves from the cable to the network: the camera goes away again"
echo 'camera=off' > "$T/etc/settings"
: > "$T/systemctl.log"; REMOTE_ADDR=10.99.0.2 "$T/lib/revive-av" on
[ -f "$CAM.off" ] && ! grep -q 'start revive-camera-feed.socket' "$T/systemctl.log"; ok $? "camera switched off in Sound & Camera: stays off on the cable too"

# --- 5. who may connect while a Mac is on the Thunderbolt cable (revive-cable-busy), "Only with a cable" chosen
sed "$paths" "$O/revive-cable-busy" > "$T/lib/revive-cable-busy"; chmod +x "$T/lib/revive-cable-busy"
echo off > "$T/nv"; echo 192.168.1.77 > "$T/tbaddr"            # the Mac on the cable is known on the network by this address
export REVIVE_NETVISIBLE_FILE="$T/nv" REVIVE_TB_ADDR_FILE="$T/tbaddr" REVIVE_TB_CABLE_MARK="$T/cable-mark"
stub bin/pgrep '[ -e "'"$T"'/tb-display-runs" ]'
stub bin/ping 'exit 1'
stub bin/systemctl '[ "$1" = is-active ] && exit 3; exit 0'     # the picture program of display only has just stopped
busy() { "$T/lib/revive-cable-busy" "$1"; }
touch "$T/tb-display-runs"
[ "$(busy 192.168.1.77)" = closed ];                          ok $? "no mark: the cabled Mac's app on Wi-Fi is told \"closed\" in the gap between display only and display plus (the fault)"
touch "$T/cable-mark"
out=$(busy 192.168.1.77); [ $? = 1 ] && [ -z "$out" ];        ok $? "mark set (a Mac is on the Thunderbolt cable): that Mac's app may connect over Wi-Fi, no message"
[ "$(busy 192.168.1.5)" = busy ];                             ok $? "...another computer on the network is told \"busy\""
out=$(busy 10.99.0.2); [ $? = 1 ];                            ok $? "...the Mac over the cable itself may connect"
rm -f "$T/tb-display-runs"
[ "$(busy 192.168.1.77)" = closed ];                          ok $? "a mark left behind while display only is not running is not believed"
rm -f "$T/cable-mark"

# --- 6. the Mac on the Thunderbolt cable is known by its Thunderbolt id, not by an address (Mike, 2026-12-25: any Mac
# hardwired with a cable may connect, whichever Mac it is). Made-up ids.
sed "$paths" "$O/revive-tb-id" > "$T/lib/revive-tb-id"; chmod +x "$T/lib/revive-tb-id"
IDA=11111111-2222-3333-4444-555555555555; IDB=aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee
HA=$(printf %s "$IDA" | tr -d '-' | shasum -a 256 | cut -c1-64); HB=$(printf %s "$IDB" | tr -d '-' | shasum -a 256 | cut -c1-64)
command -v sha256sum >/dev/null || stub bin/sha256sum 'exec shasum -a 256'
export REVIVE_TB_SYS="$T/tbsys" REVIVE_TB_ID_BIN="$T/lib/revive-tb-id"
mkdir -p "$T/tbsys/0-0" "$T/tbsys/0-3" "$T/tbsys/0-3.0"; echo iMac > "$T/tbsys/0-0/unique_id"
busy() { "$T/lib/revive-cable-busy" "$@"; }
touch "$T/tb-display-runs"; echo "$IDA" | tr a-f A-F > "$T/tbsys/0-3/unique_id"; : > "$T/cable-mark"
[ "$("$T/lib/revive-tb-id" list)" = "$IDA" ];                  ok $? "revive-tb-id: the Mac the driver lists on the cable (not the iMac itself, not its services)"
out=$(busy 192.168.1.5 "$HA"); [ $? = 1 ] && [ -z "$out" ];   ok $? "display only: a new Mac on the Thunderbolt cable, no helper ever heard from it, says its id over Wi-Fi: let in"
[ "$(busy 192.168.1.77 "$HB")" = busy ];                      ok $? "...the Mac that was on the cable before (its helper's address still known) says another id: busy"
[ "$(busy 192.168.1.77 "$HB" "$HB")" = busy ] && out=$(busy 192.168.1.5 "$HB" "$HA"); [ $? = 1 ]; ok $? "...several ids (one per port): one right one is enough"
out=$(busy 192.168.1.77); [ $? = 1 ];                         ok $? "...an app that says no ids (up to 0.65) is still known by its helper's address"
out=$(busy 192.168.1.77 -); [ $? = 1 ];                       ok $? "...and so is one that cannot read its ids (\"-\")"
[ "$(busy 192.168.1.5)" = busy ] && [ "$(busy 192.168.1.5 "not-hex;rm")" = busy ]; ok $? "...no id, or rubbish in its place, from another address: busy"
rm -f "$T/tbaddr"
out=$(busy 192.168.1.5 "$HA"); [ $? = 1 ];                    ok $? "...no helper heard at all: the Mac with the right id is let in"
rm -f "$T/tbsys/0-3/unique_id"; echo "$IDA" > "$T/cable-mark"
out=$(busy 192.168.1.5 "$HA"); [ $? = 1 ] && [ "$(busy 192.168.1.5 "$HB")" = busy ]; ok $? "...the Mac has the chip (picture up, nothing listed): the id tb-display.py kept in its mark counts"
rm -f "$T/tb-display-runs"
[ "$(busy 192.168.1.5 "$HA")" = closed ];                     ok $? "a mark left behind while display only is not running: its id is not believed"
echo "$IDA" > "$T/tbsys/0-3/unique_id"; rm -f "$T/cable-mark"
out=$(busy 192.168.1.5 "$HA"); [ $? = 1 ] && [ -z "$out" ];   ok $? "display only off, \"Only with a cable\": the Mac on the Thunderbolt cable is let in over Wi-Fi too (no \"only connects with a cable\")"
[ "$(busy 192.168.1.5 "$HB")" = closed ];                     ok $? "...another Mac is told \"closed\""
echo 192.168.1.77 > "$T/tbaddr"

# the settings port: the app says its ids in its first line, before or without a password
stub lib/revive-cable-busy 'shift; [ "$1" = '"$HA"' ] && exit 1; echo busy; exit 0'
say() { ( cd "$T"; printf "$2" | env REMOTE_ADDR="$1" bash ./rc > o 2> e ); }
say 192.168.1.5 "tbid $HA\\ndisks\\n"
grep -q '^panel ' "$T/o" && grep -qx 'tbmac yes' "$T/o" && ! grep -q '^network busy' "$T/o"; ok $? "settings port, no password: \"tbid\" with the right id is waited for, the Mac is let in and told \"tbmac yes\""
say 192.168.1.5 "tbid $HB\\ndisks\\n"
grep -qx 'network busy' "$T/o" && ! grep -q '^panel ' "$T/o"; ok $? "...another id: \"network busy\", nothing else"
say 192.168.1.5 "disks\\n"
grep -qx 'network busy' "$T/o" && ! grep -q '^panel ' "$T/o"; ok $? "...an app that says no ids: \"network busy\""
stub lib/revive-auth 'case "$1" in has-password) exit 0 ;; nonce) echo n0nce ;; verify) exit 0 ;; set) exit 0 ;; esac'
say 192.168.1.5 "tbid $HA\\nauth x\\ndisks\\n"
grep -qx 'auth ok' "$T/o" && grep -q '^panel ' "$T/o" && grep -qx 'tbmac yes' "$T/o"; ok $? "settings port, with a password: the ids said before the password count after it"
say 192.168.1.5 "tbid $HB\\nauth x\\ndisks\\n"
grep -qx 'network busy' "$T/o" && ! grep -q '^panel ' "$T/o"; ok $? "...another id: \"network busy\" after the password"

[ "$fail" = 0 ] && echo "ALL OK" || echo "SOME FAILED"
exit $fail
