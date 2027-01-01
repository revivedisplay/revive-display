#!/bin/bash
# the whole thing: ports 11 and 12 hidden, pin answer, the iMac as the screen
cd "$(git -C "$(dirname "$0")" rev-parse --show-toplevel)" || exit 1
find _tmp/tb-number -name '[0-9]*.txt' -delete
SCREEN=1 HIDE_MS=300 HIDE_PORTS="11 12" HID="0:8" QUEUE=128 CYCLE=1.5 PLUG_AT=2 EACH=${EACH:-25} DRV=/run/tb-screen.ko _tmp/tb-number/go.sh 200 ${ROUND:-200:0b26:20}
