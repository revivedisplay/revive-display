#!/bin/bash
# iMac3 as the Thunderbolt display (tb-display.py). By hand (start, for tests with settings), or installed (install: starts by
# itself when the iMac starts, Mike's go 2026-12-24).
#   display.sh start      the programs to /run on iMac3, then the unit tb-display (put.sh first: driver and tb-show)
#   display.sh stop       ends it cleanly (picture off, stock driver, chip and the normal screen back), shows the last lines
#   display.sh log [n]    the last n lines of /var/log/revive-tb/tb-display.log (default 30)
#   display.sh install    programs and driver to /var/lib/revive-tb, the unit revive-tb-display enabled and started (default settings)
#   display.sh uninstall  that unit stopped, disabled and removed (the files stay)
# Settings that go along when set: MAX_TRIES PAUSE_S FIND_S TAKE_S HIDE_COLD_MS FAST ASLEEP_WATCH WOKEN_S WAKE_MSG ROUTER_HIDE ROUTER_PORTS RW_WATCH RW_WATCH_S RW_WORDS TMU_HIDE_MS TMU_WAIT_S TMU_AT RETAKE RETAKE_AFTER_S RETAKE_OFF_S RETAKE_BACK RETAKE_QUICK RETAKE_PLUG_S RETAKE_TAKE_S COLD_STEP_S DRIVER_WAIT_S NO_HIDE_COLD COLD_HIDE_PORTS SIZE VID_FRAME DPCD DP_CAP DP_SHAPES HIDE_MS AWAKE TRAIN (tb-display.py's header).
# start installs nothing: its unit and the driver (/run) are gone after a restart of iMac3. It refuses while the installed one runs.
cd "$(git -C "$(dirname "$0")" rev-parse --show-toplevel)" || exit 1
I=${I_CMD:-_tmp/tb-number/i}; L=/var/log/revive-tb/tb-display.log
case "$1" in
start)
  ip=$(grep -oE '[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+' "$I" | head -1)          # iMac3's address, from the login helper (not in git)
  mount | grep -iE "smbfs|imac3${ip:+|${ip//./\\.}}" && { echo "NOT started: a network drive of iMac3 is open on this Mac"; exit 2; }
  hdiutil info | grep -E '^image-path' | grep -iE 'imac3|/Volumes/' && { echo "NOT started: a disk image from a volume is open"; exit 2; }
  E=; for v in MAX_TRIES PAUSE_S FIND_S TAKE_S HIDE_COLD_MS FAST ASLEEP_WATCH WOKEN_S WAKE_MSG ROUTER_HIDE ROUTER_PORTS RW_WATCH RW_WATCH_S RW_WORDS TMU_HIDE_MS TMU_WAIT_S TMU_AT RETAKE RETAKE_AFTER_S RETAKE_OFF_S RETAKE_BACK RETAKE_QUICK RETAKE_PLUG_S RETAKE_TAKE_S COLD_STEP_S DRIVER_WAIT_S NO_HIDE_COLD COLD_HIDE_PORTS SIZE VID_FRAME DPCD DP_CAP DP_SHAPES HIDE_MS AWAKE TRAIN; do [ -n "${!v:-}" ] && E="$E -E $v=${!v}"; done
  COPYFILE_DISABLE=1 tar -C software/revive-thunderbolt-display -cf - tb-chip.py tb-pin-test.py tb-number-test.py tb-display.py |
    $I 'systemctl is-active -q tb-display revive-tb-display tb-each tb-show && { echo "NOT started: tb-display or a test is running"; exit 5; }
        tar -C /run --no-same-owner -xf - && systemd-run -q --unit=tb-display --collect -p KillMode=mixed -p TimeoutStopSec=120'"$E"' python3 /run/tb-display.py &&
        sleep 3 && systemctl is-active tb-display && tail -3 '$L;;
stop) $I 'systemctl stop tb-display revive-tb-display; systemctl is-active tb-display revive-tb-display tb-show; tail -8 '$L'; systemctl is-active revive-display';;
install)
  [ -f _tmp/tbdrv/out-screen/thunderbolt.ko ] || { echo "NOT installed: no test driver built (setup.sh)"; exit 3; }
  { COPYFILE_DISABLE=1 tar --no-xattrs -C software/revive-thunderbolt-display -cf - tb-chip.py tb-pin-test.py tb-number-test.py tb-display.py test-driver/revive-tb-display.service
  } | $I 'systemctl is-active -q tb-display tb-each && { echo "NOT installed: tb-display (by hand) or a test is running: display.sh stop first"; exit 5; }
        [ -x /var/lib/revive-tb/tb-show ] || { echo "NOT installed: no tb-show (put.sh)"; exit 6; }
        systemctl stop revive-tb-display 2>/dev/null; cd /var/lib/revive-tb && tar --no-same-owner -xf - && mv test-driver/revive-tb-display.service /etc/systemd/system/ && rmdir test-driver' || exit
  $I 'cat > /var/lib/revive-tb/tb-screen.ko.new && mv /var/lib/revive-tb/tb-screen.ko.new /var/lib/revive-tb/tb-screen.ko' < _tmp/tbdrv/out-screen/thunderbolt.ko
  $I 'systemctl daemon-reload && systemctl enable -q revive-tb-display && systemctl start revive-tb-display && sleep 3 && systemctl is-enabled revive-tb-display && systemctl is-active revive-tb-display && tail -3 '$L;;
uninstall) $I 'systemctl disable -q --now revive-tb-display; rm -f /etc/systemd/system/revive-tb-display.service; systemctl daemon-reload; tail -5 '$L;;
log)  $I "tail -${2:-30} $L";;
*) sed -n '2,7p' "$0"; exit 1;;
esac
