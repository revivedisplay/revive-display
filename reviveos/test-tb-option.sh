#!/bin/sh
# Test of revive-tb-option (the switch for "display only"): the chip, the kernel and the files are made up.
#   reviveos/test-tb-option.sh
here=$(cd "$(dirname "$0")" && pwd); O="$here/overlay/usr/lib/reviveos/revive-tb-option"
T="$here/../_tmp/tbopt.$$"; mkdir -p "$T"; trap 'rm -rf "$T"' EXIT
dev() { mkdir -p "$T/pci/$1"; echo "$2" > "$T/pci/$1/vendor"; echo "$3" > "$T/pci/$1/device"; }
export REVIVE_TB_FILE="$T/switch" REVIVE_TB_DIR="$T/tb" REVIVE_TB_PCI="$T/pci" REVIVE_TB_KVER=7.3.4+deb13-amd64
export REVIVE_TB_WAKE="$T/revive-wake.service"; : > "$T/revive-wake.service.off"
fail=0; t() { if eval "$2"; then echo "ok   $1"; else echo "FAIL $1"; fail=1; fi; }
st() { sh "$O" status; }

t "nothing there: none"                              '[ "$(st)" = none ]'
t "switching on where it is not offered stays none"  '[ "$(sh "$O" on)" = none ] && [ ! -e "$T/switch" ]'
dev 0000:05:00.0 0x8086 0x156d
t "the chip alone (no driver in the system): none"   '[ "$(st)" = none ] && sh "$O" why | grep -q "no driver for kernel"'
mkdir -p "$T/tb/7.3.4+deb13-amd64"; : > "$T/tb/7.3.4+deb13-amd64/tb-screen.ko"
t "driver but no programs: none"                     '[ "$(st)" = none ] && sh "$O" why | grep -q "programs"'
: > "$T/tb/tb-display.py"; : > "$T/tb/tb-show"; chmod +x "$T/tb/tb-show"
t "chip, driver and programs: off by default"        '[ "$(st)" = off ]'
t "on"                                               '[ "$(sh "$O" on)" = on ] && [ "$(st)" = on ]'
t "on: the wake address is announced"                '[ -e "$T/revive-wake.service" ] && [ ! -e "$T/revive-wake.service.off" ]'
t "off again"                                        '[ "$(sh "$O" off)" = off ] && [ ! -e "$T/switch" ]'
t "off: not announced any more"                      '[ -e "$T/revive-wake.service.off" ] && [ ! -e "$T/revive-wake.service" ]'
echo on > "$T/switch"; sh "$O" announce
t "announce follows a switch that is already on"     '[ -e "$T/revive-wake.service" ]'
rm -f "$T/switch"; sh "$O" announce
t "and one that is off"                              '[ -e "$T/revive-wake.service.off" ] && [ ! -e "$T/revive-wake.service" ]'
t "the driver path is the running kernel's"          '[ "$(sh "$O" driver)" = "$T/tb/7.3.4+deb13-amd64/tb-screen.ko" ]'
t "another kernel: none"                             '[ "$(REVIVE_TB_KVER=6.12.117+deb13-amd64 sh "$O" status)" = none ]'
echo on > "$T/switch"
t "another kernel with the switch left on: still none" '[ "$(REVIVE_TB_KVER=6.12.117+deb13-amd64 sh "$O" status)" = none ]'
rm -f "$T/switch"; echo 0x1578 > "$T/pci/0000:05:00.0/device"
t "another Thunderbolt chip at that place: none"     '[ "$(st)" = none ] && sh "$O" why | grep -q DSL5520'
rm -rf "$T/pci/0000:05:00.0"
t "no chip listed at all (its power is off): none"   '[ "$(st)" = none ]'
exit $fail
