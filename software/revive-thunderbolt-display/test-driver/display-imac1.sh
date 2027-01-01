#!/bin/bash
# iMac1 (2017) as the Mac's Thunderbolt display by itself (tb-display-imac1.py), run from the MacBook:
#   display-imac1.sh install    programs, driver, tb-show and the unit to iMac1, unit enabled (it starts at iMac1's next start)
#   display-imac1.sh off        switched off: the file /var/lib/revive-tb/off (the unit does nothing while it is there)
#   display-imac1.sh on         switched on again, and a stop for good forgotten
#   display-imac1.sh restart    iMac1 restarted the safe way (the picture comes by itself after it when switched on)
#   display-imac1.sh log [n]    the last n lines of its log (default 30)
#   display-imac1.sh size <s>   the picture size for the next start, e.g. 2560x1440@55 (default) or 2560x1440@60s
#   display-imac1.sh uninstall  unit stopped, disabled and removed (the files stay)
# iMac1 is reached over the network (I, not in git). Driver: _tmp/tbdrv/out-imac1/thunderbolt.ko, tb-show: _tmp/tb-show/tb-show.
cd "$(git -C "$(dirname "$0")" rev-parse --show-toplevel)" || exit 1
I=${I_CMD:-_tmp/tb-number/i1}; V=/var/lib/revive-tb; L=/var/log/revive-tb/tb-display.log; U=revive-tb-display-imac1
case "$1" in
install)
  [ -f _tmp/tbdrv/out-imac1/thunderbolt.ko ] && [ -f _tmp/tb-show/tb-show ] || { echo "NOT installed: no driver or tb-show built"; exit 3; }
  COPYFILE_DISABLE=1 tar --no-xattrs -C software/revive-thunderbolt-display -cf - tb-chip.py tb-pin-test.py tb-number-test.py tb-display.py tb-display-imac1.py test-driver/$U.service |
    $I "systemctl is-active -q tb-each && { echo 'NOT installed: a test is running'; exit 5; }; mkdir -p $V && cd $V && tar --no-same-owner -xf - && mv test-driver/$U.service /etc/systemd/system/ && rmdir test-driver" || exit
  $I "cat > $V/tb-screen.ko.new && mv $V/tb-screen.ko.new $V/tb-screen.ko" < _tmp/tbdrv/out-imac1/thunderbolt.ko
  $I "cat > $V/tb-show.new && chmod 755 $V/tb-show.new && mv $V/tb-show.new $V/tb-show" < _tmp/tb-show/tb-show
  $I 'for u in revive-display.service revive-capture.service revive-blank.service revive-display-rx@.service; do mkdir -p /etc/systemd/system/$u.d && printf "# revive-tb-display-imac1: not while the Mac'"'"'s picture on the Thunderbolt cable has the screen\n[Unit]\nConditionPathExists=!/run/revive-tb/hold\n" > /etc/systemd/system/$u.d/tb-hold.conf; done'
  # No lock screen copy of the app's Mac on iMac1 (Mike, 2026-12-24: it came up in every gap of the Thunderbolt picture and nothing
  # can be typed on it). iMac1's system 0.72.4b has no revive-lock-valid (the iMac3 session's rule: only while the Mac says "asleep"),
  # so its picture session waits for ever on Ready instead (LOCK_AFTER, revive-session).
  $I 'printf "# revive-tb-display-imac1: Ready, never the lock screen copy\n[Service]\nEnvironment=LOCK_AFTER=2000000000\n" > /etc/systemd/system/revive-display.service.d/tb-nolock.conf'
  $I "systemctl daemon-reload && systemctl enable -q $U && systemctl is-enabled $U; ls -la $V | grep -v '^total' | cut -c1-120";;
off) $I "touch $V/off; echo 'switched off (from the next start of iMac1 or of the unit on)'";;
on)  $I "rm -f $V/off $V/imac1-state.json; echo 'switched on'";;
restart) $I 'systemctl is-active -q tb-each && { echo "a test is running"; exit 5; }; systemd-run -q --collect sh -c "sync; echo u > /proc/sysrq-trigger; sleep 1; echo b > /proc/sysrq-trigger"' && echo "iMac1 restarts";;
log) $I "tail -${2:-30} $L";;
size) $I "echo 'SIZE=$2' > $V/imac1.env; cat $V/imac1.env";;
uninstall) $I "systemctl disable -q --now $U; rm -f /etc/systemd/system/$U.service /etc/systemd/system/revive-*.d/tb-hold.conf /etc/systemd/system/revive-display.service.d/tb-nolock.conf; rmdir /etc/systemd/system/revive-*.d 2>/dev/null; rm -f /run/revive-tb/hold; systemctl daemon-reload; tail -5 $L";;
*) sed -n '2,9p' "$0"; exit 1;;
esac
