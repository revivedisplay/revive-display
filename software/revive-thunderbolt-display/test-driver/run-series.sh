#!/bin/bash
# A full run at most $1 times: TRAIN=<setting> OUT=<folder name under runs/> run-series.sh 5       ONLY with Mike's go, the Mac can crash
# Stops at the first run in which the Mac starts the picture link, or on anything unexpected. Notes go to disk before and after each run.
# SHOW=1: the picture on iMac3's screen (tb-show). Before the first run, without the Mac: the decoder's speed on iMac3's processor;
# below 330 MB/s (twice what 1280 x 720 at 60 Hz needs) nothing starts. EACH=<s>: a round's time limit (screen.sh: 25).
# CPU_FREE=1, VID_FIFO=1, AWAKE=0 (AWAKE=1 is the default): switches (tb-number-test.py). CONTROL=<n>: each run only with exactly n revive-control connections. Kept files with the packets around the first
# loss (run-N-loss-1.bin) may show the Mac's desktop: never into git.
cd "$(git -C "$(dirname "$0")" rev-parse --show-toplevel)" || exit 1
: "${TRAIN:?}" "${OUT:?}"; I=_tmp/tb-number/i; O=software/revive-thunderbolt-display/runs/$OUT; mkdir -p $O; export TRAIN
note() { echo "$(date '+%F %T') $*" | tee -a $O/progress.txt; sync; }
if [ "${SHOW:-}" = 1 ]; then
  b=$($I 'systemctl is-active -q tb-each tb-show && { echo "a test is still running"; exit 5; }; taskset -c 1 /var/lib/revive-tb/tb-show --bench /run/tb-bench.bin 330'); e=$?
  note "decoder speed on iMac3 (CPU 1, no Mac in the test): ${b:-no answer}"
  [ $e = 0 ] || { note "STOP: decoder check failed (exit $e), no run started"; exit 4; }
fi
for n in $(seq ${1:-5}); do
  mount | grep -iE 'smbfs|imac3|10\.47\.|192\.168\.178\.183' && { note "run $n NOT started: a network drive is open on the Mac"; exit 2; }
  hdiutil info | grep -E '^image-path' | grep -iE 'imac3|/Volumes/' && { note "run $n NOT started: a disk image from a volume is open"; exit 2; }
  for w in $(seq 20); do s=$($I 'systemctl is-active tb-each') ; [ "$s" = inactive ] || [ "$s" = failed ] && break; sleep 1; done
  s=$($I 'l=$(smbstatus -L 2>&1) || { echo smbfail; exit; }; case "$l" in *.dmg*) echo open; exit;; esac; dmesg | grep -q "Oops:" && { echo oops; exit; }; [ -s /run/tb-screen.ko ] && { [ "'"${SHOW:-}"'" != 1 ] || [ -x /var/lib/revive-tb/tb-show ]; } && ! systemctl is-active -q tb-show && rm -f /run/tb-screen.log /run/tb-screen.picture && echo fine')
  [ "$s" = fine ] || { note "run $n NOT started: check on iMac3 says '${s:-no login}'"; exit 2; }
  # each run keeps about 300 MB in /var/log/revive-tb (picture 192 MB, packets around a loss up to 96 MB): at least 2 GB free
  free_mb=$($I 'df --output=avail -m /var/log | tail -1'); free_mb=${free_mb//[^0-9]/}
  [ "${free_mb:-0}" -ge 2048 ] || { note "run $n NOT started: only ${free_mb:-?} MB free on iMac3's disk (/var/log/revive-tb)"; exit 2; }
  if [ -n "${CONTROL:-}" ]; then                         # CONTROL=<n>: exactly n settings connections (revive-control) from Macs, else no run
    c=$($I 'systemctl list-units --no-legend --state=active "revive-control@*" | wc -l'); c=${c//[^0-9]/}
    [ "$c" = "$CONTROL" ] || { note "run $n NOT started: ${c:-?} revive-control connections open on iMac3, expected $CONTROL"; exit 2; }
  fi
  note "run $n of ${1:-5} STARTS, no drive open, training answers $TRAIN, CPU_FREE=${CPU_FREE:-0} VID_FIFO=${VID_FIFO:-0} AWAKE=${AWAKE:-1} revive-control connections ${CONTROL:-not checked}"
  _tmp/tb-number/screen.sh > $O/run-$n.txt 2>&1; e=$?
  # what the Mac's list (ioreg snapshots, deleted at the next try) says about ports 11 and 12: hidden = "Port is inactive", Adapter Type 0;
  # seen = a display input (Adapter Type 917761). Only these fields: the snapshots also hold serial numbers and UUIDs
  for f in $(ls _tmp/tb-number/[0-9]*.txt 2>/dev/null | sort -V); do
    awk -v f="${f##*/}" '/IOThunderboltPort@/ {p=""; d=""; a=""} /"Port Number" = / {p=$NF} /"Description" = / {sub(/.*= /, ""); d=$0} /"Adapter Type" = / {a=$NF}
      /^[ |]*}/ && (p == 11 || p == 12) && a != "" {print f, "port", p, "adapter type", a, d; p=""}' "$f"
  done > $O/run-$n-ports.txt
  for w in $(seq 30); do $I 'grep -q ALLDONE /run/tb-each.log' && break; sleep 1; done
  $I 'cat /run/tb-screen.log' > $O/run-$n-screen.txt; $I 'cat /run/tb-number.log' > $O/run-$n-number.txt; $I 'dmesg | tail -150' | sed -E 's/([0-9a-fA-F]{2}:){5}[0-9a-fA-F]{2}/xx:xx:xx:xx:xx:xx/g' > $O/run-$n-kernel.txt
  $I 'd=$(ls -1d /var/log/revive-tb/*/ | tail -1); tar -C "$d" -cf - .' | tar -C $O -xf - 2>/dev/null && for f in log now count tb-show; do [ -f $O/$f.txt ] && mv $O/$f.txt $O/run-$n-kept-$f.txt; done; [ -f $O/picture.bin ] && mv $O/picture.bin $O/run-$n-picture.bin; for f in $O/loss-1.bin $O/loss-1.txt; do [ -f $f ] && mv $f $O/run-$n-${f##*/}; done; sync
  [ "${SHOW:-}" = 1 ] && note "run $n: tb-show: $(tail -2 $O/run-$n-kept-tb-show.txt 2>/dev/null | cut -c1-220 | paste -sd'|' -); normal screen: $($I 'sleep 3; systemctl is-active revive-display')"
  link=$(grep -c 'SET_CONFIG .* type 01 .* lanes [1-4]' $O/run-$n-screen.txt); pic=$($I 'stat -c %s /run/tb-screen.picture 2>/dev/null || echo 0')
  note "run $n ended (exit $e): Mac still up, link starts $link, control log $(wc -l < $O/run-$n-screen.txt | tr -d ' ') lines, picture $pic bytes; $(grep -E 'QUIET|STOPPED|NOT |= round lost' $O/run-$n-number.txt | head -2 | cut -c1-200 | paste -sd';' -)"
  # the whole kernel log since the start (a long run can push an error out of the 150 lines kept above)
  { grep -q 'Oops:' $O/run-$n-kernel.txt || $I 'dmesg | grep -qE "Oops:|BUG:"'; } && { note "STOP: error in iMac3's kernel in run $n"; exit 3; }
  [ "$link" -gt 0 ] && { note "STOP: picture link reached in run $n"; exit 0; }
  grep -qE 'QUIET|STOPPED|NOT taken' $O/run-$n-number.txt && { note "STOP: the test stopped itself in run $n"; exit 3; }
done
note "STOP: ${1:-5} runs, picture link not reached"
