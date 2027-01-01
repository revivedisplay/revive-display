#!/bin/bash
# selfguard.sh <unit> <cap_s> <grace_s>: RUNS ON iMac1, started by imac1-test.sh as its own transient service, so it
# does not depend on the MacBook. After the test unit ends (or a hard cap, so a hung test still recovers), it copies the
# run logs somewhere a restart won't wipe (/var/log/revive-tb/last), then safe-restarts iMac1. This is what brings the
# Thunderbolt link (and the app's picture) back after a hand-over, with no MacBook involvement and no power button.
set -u
UNIT=${1:-tb-each}; CAP=${2:-180}; GRACE=${3:-12}
L=/var/log/revive-tb/last; mkdir -p "$L"; rm -f "$L"/* 2>/dev/null
t0=$SECONDS
while systemctl is-active --quiet "$UNIT"; do
  [ $((SECONDS - t0)) -ge "$CAP" ] && { echo "cap $CAP s reached, stopping $UNIT"; systemctl stop "$UNIT"; break; }
  sleep 1
done
sleep "$GRACE"
for f in /run/tb-number.log /run/tb-screen.log /run/tb-pin.log; do [ -e "$f" ] && cp -f "$f" "$L/"; done
dmesg 2>/dev/null | grep -iE "revive|thunderbolt|BUG|Oops|panic|rcu|lockup|hung|watchdog" | tail -80 > "$L/dmesg.txt"
d=$(ls -1d /var/log/revive-tb/*/ 2>/dev/null | grep -v '/last/' | tail -1); [ -n "$d" ] && cp -f "$d"tb-show.txt "$L/" 2>/dev/null
date +%s > "$L/restarted-at"
sync
echo u > /proc/sysrq-trigger
sleep 1
echo b > /proc/sysrq-trigger
