#!/bin/bash
# trace-rx.sh <seconds> <out>: runs ON iMac3, read only. Waits for the test driver (its revive_tx parameter), then records every
# control packet iMac3's host interface receives (kernel trace events tb_rx and tb_event, not tb_tx: the flood would fill the
# buffer) for <seconds>, saves them to <out> and switches tracing off. Question (2026-12-24): what does a cold Mac send to iMac3
# in its pause of 2.4 s after port 5 (iMac3's host interface)? Start it before tb-display's try, e.g.
#   i 'systemd-run -q --unit=tb-trace --collect bash /run/trace-rx.sh 25 /var/log/revive-tb/trace-1.txt'
T=/sys/kernel/tracing; P=/sys/module/thunderbolt/parameters/revive_tx; end=$((SECONDS + 120))
echo 0 > $T/tracing_on; echo > $T/trace; echo 4096 > $T/buffer_size_kb
until [ -e $P ] && [ -e $T/events/thunderbolt/tb_rx/enable ]; do
  [ $SECONDS -gt $end ] && { echo "no test driver within 120 s" > "$2"; exit 1; }
  sleep 0.05
done
echo 1 > $T/events/thunderbolt/tb_rx/enable; echo 1 > $T/events/thunderbolt/tb_event/enable; echo 1 > $T/tracing_on
echo "tracing on at $(cut -d' ' -f1 /proc/uptime) s since boot" > "$2"
sleep "$1"
echo 0 > $T/tracing_on; cat $T/trace >> "$2"
[ -e $T/events/thunderbolt/tb_rx/enable ] && { echo 0 > $T/events/thunderbolt/tb_rx/enable; echo 0 > $T/events/thunderbolt/tb_event/enable; }
echo > $T/trace
