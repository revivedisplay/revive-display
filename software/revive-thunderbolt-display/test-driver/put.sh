#!/bin/bash
# the new driver onto iMac3 (memory only), and tb-show (on its disk: /run does not run programs) with the decoder's speed check file if they were built (setup.sh)
cd "$(git -C "$(dirname "$0")" rev-parse --show-toplevel)" || exit 1
COPYFILE_DISABLE=1 tar -C _tmp/tbdrv/out-screen -cf - thunderbolt.ko | _tmp/tb-number/i 'tar -xOf - thunderbolt.ko > /run/tb-screen.ko; rm -f /run/tb-screen.log /run/tb-screen.picture; n=0; while ! ls /sys/bus/thunderbolt/devices | grep -qx 0-1; do sleep 1; n=$((n+1)); [ $n -ge 20 ] && break; done; ls /sys/bus/thunderbolt/devices | tr "\n" " "'
if [ -x _tmp/tb-show/tb-show ]; then
  B=software/revive-thunderbolt-display/runs/2026-12-23-run-c/run-3-picture-first-8mb.bin
  COPYFILE_DISABLE=1 tar -C _tmp/tb-show -cf - tb-show | _tmp/tb-number/i 'mkdir -p /var/lib/revive-tb; tar -xOf - tb-show > /var/lib/revive-tb/tb-show; chmod 755 /var/lib/revive-tb/tb-show; rm -f /run/tb-show'
  _tmp/tb-number/i 'cat > /run/tb-bench.bin' < $B
  _tmp/tb-number/i 'sha256sum /var/lib/revive-tb/tb-show /run/tb-bench.bin | cut -c1-16'
fi
