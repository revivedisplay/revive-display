#!/bin/bash
# ./go.sh <first list number> <round> <round> ...   runs tb-number-test rounds on iMac3 and watches this Mac's Thunderbolt list
cd "$(git -C "$(dirname "$0")" rev-parse --show-toplevel)" || exit 1
I() { ssh -i reviveos/keys/reviveos-test -o UserKnownHostsFile=reviveos/keys/known_hosts -o ConnectTimeout=8 -o BatchMode=yes root@iMac3.local "$@"; }
k=$1; shift
EACH=${EACH:-6}; DRV=${DRV:-}; ANS=${ANS:-}; HID=${HID:-}
COPYFILE_DISABLE=1 tar -C software/revive-thunderbolt-display -cf - tb-chip.py tb-pin-test.py tb-number-test.py | I 'tar -C /run --no-same-owner -xf - 
cat > /run/tb-each.sh <<"E"
EACH='"$EACH"' DRV='"$DRV"'
export OUT_MS='"${OUT_MS:-30}"' PIN_MS='"${PIN_MS:-3000}"' EVERY='"${EVERY:-100}"' KEEP10='"${KEEP10:-}"' LISTEN='"${LISTEN:-}"' TRAIN='"${TRAIN:-none}"' BACK_W1='"${BACK_W1:-01800201}"' SCREEN='"${SCREEN:-}"' SHOW='"${SHOW:-}"' STREAM_MB='"${STREAM_MB:-8}"' CPU_FREE='"${CPU_FREE:-}"' AWAKE='"${AWAKE:-1}"' VID_FIFO='"${VID_FIFO:-}"' QUEUE='"${QUEUE:-}"' FAKE="'"${FAKE:-}"'" STALL='"${STALL:-}"' HIDE_MS='"${HIDE_MS:-500}"' HIDE_PORTS="'"${HIDE_PORTS:-11 12}"'" KICK='"${KICK:-}"' INPUTS_OUT='"${INPUTS_OUT:-}"' NO_READY='"${NO_READY:-}"' NO_CAPS='"${NO_CAPS:-}"' CYCLE='"${CYCLE:-}"' BUSY='"${BUSY:-}"' SEQS="'"${SEQS:-f}"'" INPUT_ID='"${INPUT_ID:-}"' MAX_PORT='"${MAX_PORT:-12}"' PLUG_AT='"${PLUG_AT:-2}"' SECONDS_EACH=${EACH} TEST_DRIVER=${DRV} HIDE="'"$HID"'" ANSWERS="'"$ANS"'"
: > /run/tb-each.log
for a in "$@"; do
  n=0; while ! ls /sys/bus/thunderbolt/devices | grep -qx 0-1; do sleep 1; n=$((n+1)); [ $n -ge 15 ] && break; done
  python3 /run/tb-number-test.py $a; echo "##### $a" >> /run/tb-each.log; grep -E "REGS|STUCK|QUIET|empty path|real number back|screen|kind |^ring |bytes Mac has it|while in use|cycle|FOUND|router word 1:|hiding|inputs|path in|ready|message|test driver|port [0-9]|STOPPED|NOT|taken back|lost|router words|mailbox 0*[1-9a-f]" /run/tb-number.log >> /run/tb-each.log
done; echo ALLDONE >> /run/tb-each.log
E
systemd-run -q --unit=tb-each sh /run/tb-each.sh '"$*" || exit 1
last=; SECONDS=0; # a round that ends early (wrong source, not taken) is noticed within the first minute, a long one from EACH - 7 s on
next=20; late=$(( $# * (EACH - 7) )); max=$(( $# * (EACH + 1) + 15 ))
while [ $SECONDS -lt $max ]; do
  ioreg -l -w0 -r -c IOThunderboltController > _tmp/tb-number/now.txt
  n=$(grep -E 'IOThunderboltSwitchType[0-9]+ .*class|"Delegate"|"HPD (Plug )?State"|"(Next |Desired )?(HPD|DP) (Plug )?State"|"Failed|"Thunderbolt Version" = |"Min Required TMU|"TMU Mode" = |"Device ID" = [0-9]' _tmp/tb-number/now.txt | sed 's/^[ |+-]*//; s/id 0x[0-9a-f]*//; s/<class.*//' | grep -vE '"Device ID" = 8196|SwitchType5|Version" = 32$' | sort | uniq -c | tr -s ' ' | paste -sd'|' -)
  if [ "$n" != "$last" ]; then k=$((k+1)); echo "$(date -u +%T) [$k] ${n:-iMac not seen as a device}"; cp _tmp/tb-number/now.txt _tmp/tb-number/$k.txt; last=$n; fi
  if [ $SECONDS -ge $next ]; then next=$((next+5)); [ $SECONDS -ge 60 ] && [ $next -lt $late ] && next=$late; I 'grep -q ALLDONE /run/tb-each.log' </dev/null 2>/dev/null && break; fi
  sleep 0.1
done
I 'cut -c1-300 /run/tb-each.log; journalctl -k --since "-'"$(( $# * (EACH + 1) + 90 ))"'sec" --no-pager | grep -iE "BUG|Oops|WARNING|revive" | tail -12 | cut -c1-170; lsmod | grep -c ^thunderbolt; systemctl is-active revive-display' </dev/null
