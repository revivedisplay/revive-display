#!/bin/bash
# imac1-test.sh <name> "<what>" [round ...]: one test on iMac1 (2017) from the MacBook on the cable. Settings of tb-number-test.py come from
# the environment (TRAIN, SHOW, SIZE, HIDE_PORTS, ...). Restarts iMac1 first unless FRESH=0 (after a hand-over its driver stays silent until
# then), pushes "RUNNING" before (no result after it = the Mac crashed), collects both sides' logs. Never TRAIN=sync or a plain number (0x1D).
cd "$(git -C "$(dirname "$0")" rev-parse --show-toplevel)" || exit 1
N=${1:?}; W=${2:?}; shift 2; B=software/revive-thunderbolt-display; D=$B/runs/2026-12-24-imac1; I=_tmp/tb-number/i1; T=/var/lib/revive-tb/t; S=${SECONDS_EACH:-25}
caffeinate -dimsu -w $$ &      # the Mac must not fall asleep in a test (test 13: idle sleep 6 s after the picture link came up); ends with this script
export TRAIN=${TRAIN:-none}; case "$TRAIN" in none|link:*) ;; *) echo "refused: TRAIN=$TRAIN"; exit 1;; esac
# iMac1 restarts itself after every test (selfguard.sh), so it is normally fresh here; FRESH=1 forces a restart first
if [ "${FRESH:-0}" = 1 ] || ! $I 'test -e /sys/bus/thunderbolt/devices/0-1' 2>/dev/null; then _tmp/tb-number/restart1.sh || exit 3; fi
B0=$($I cat /proc/sys/kernel/random/boot_id)
COPYFILE_DISABLE=1 tar --no-xattrs -C $B -cf - tb-chip.py tb-pin-test.py tb-number-test.py tb-display.py test-driver/selfguard.sh | $I "tar -C $T --no-same-owner -xf -"
$I "cat > $T/tb-screen.ko" < _tmp/tbdrv/out-imac1/thunderbolt.ko; $I "cat > /var/lib/revive-tb/tb-show" < _tmp/tb-show/tb-show
_tmp/tb-number/say.sh "TEST $N RUNNING: $W"
_tmp/tb-number/eject1.sh ${EJECT_CLEAN:-10} || exit 2      # the app opens the drives up to about 9 s after it connects
E=; for v in TRAIN SHOW SIZE HIDE_MS TAKE_S LISTEN KEEP10 PIN_MS OUT_MS RETAKE DPCD VID_FRAME NO_READY SINKS KICK SEQS NO_KEEP BACK_WORD3 END_CTL END_WATCH; do [ -n "${!v:-}" ] && E="$E -E '$v=${!v}'"; done
$I "systemd-run -q --unit=tb-each --collect -E LANES_OFF_S=.005 -E CHIP=15d38086 -E HOME_WORD=0602c505 -E DP_OUT=${DP_OUT:-11} -E 'DP_IN=9 10' -E 'HIDE_PORTS=${HIDE_PORTS:-8 9 10}' -E HIDE=${HIDE-0:8} \
  -E HIDE_MS=${HIDE_MS:-300} -E SCREEN=${SCREEN:-1} -E QUEUE=128 -E CYCLE=${CYCLE:-1.5} -E PLUG_AT=${PLUG_AT:-2} -E AWAKE=1 -E TEST_DRIVER=$T/tb-screen.ko -E SECONDS_EACH=$S $E python3 $T/tb-number-test.py ${*:-200:0b26:20}"
# the guard runs on iMac1 alone: test over (or 180 s) -> 40 s for the logs -> logs kept -> safe restart. A crashed MacBook changes nothing in that.
$I "systemd-run -q --unit=tb-guard --collect bash $T/test-driver/selfguard.sh tb-each 180 ${GUARD_GRACE:-40}"
rm -f "$D/test$N-mac.txt"; bash $B/test-driver/mac-ports.sh ${WATCH_S:-$((S + 12))} "$D/test$N-mac.txt" & P=$!
l=; while kill -0 $P 2>/dev/null; do
  s=$(ioreg -l -w0 -r -c IOThunderboltPort | grep -E '"(HPD State|HPD Plug State|DP State|Desired DP State|Failed[^"]*)" = |DPOutAdapter' | sed -E 's/<class.*//; s/^[ |+-]*//; s/o App/App/' | grep -v '"CF\|"IO' | paste -sd' ' -)
  d=$(ioreg -r -k DisplayAttributes -d1 2>/dev/null | grep -oE '"ProductName"="[^"]*"' | sort -u | paste -sd' ' -)
  [ "$s$d" != "$l" ] && { echo "$(date +%T) $s $d" >> "$D/test$N-mac.txt"; l="$s$d"; }; sleep .3
done
for w in $(seq 20); do $I 'grep -q " END$" /run/tb-number.log' && break; sleep 1; done
$I 'cat /run/tb-number.log' > "$D/test$N-imac.txt"; $I 'cat /run/tb-screen.log 2>/dev/null' > "$D/test$N-screen.txt"
$I 'dmesg | grep -iE "revive|thunderbolt|BUG|Oops" | tail -40' | sed -E 's/([0-9a-fA-F]{2}:){5}[0-9a-fA-F]{2}/xx/g' > "$D/test$N-kernel.txt"
$I 'd=$(ls -1d /var/log/revive-tb/2*/ 2>/dev/null | tail -1); [ -n "$d" ] && cat $d/tb-show.txt 2>/dev/null' > "$D/test$N-show.txt"; find $D -size 0 -delete; ls -l $D | grep "test$N-"
# iMac1 restarts itself now: wait for it, then ask the Mac's app for the picture again (the same as a key on iMac1)
for w in $(seq 150); do n=$($I cat /proc/sys/kernel/random/boot_id 2>/dev/null); [ -n "$n" ] && [ "$n" != "$B0" ] && break; sleep 1; done
for w in $(seq 40); do $I 'test -e /sys/bus/thunderbolt/devices/0-1' 2>/dev/null && break; sleep 1; done
if $I 'test -e /sys/bus/thunderbolt/devices/0-1' 2>/dev/null; then echo "$(date +%T) iMac1 restarted itself, MacBook on the cable"; [ "${PICTURE:-1}" = 1 ] && $I '/usr/lib/reviveos/revive-wake-mac >/dev/null 2>&1'
else echo "$(date +%T) iMac1 NOT back on the cable"; fi
