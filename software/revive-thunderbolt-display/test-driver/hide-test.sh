#!/bin/bash
# ./sizes.sh <first list no.> <tries> <size>...   does the Mac miss port 11 with that size of fake answer?
cd "$(git -C "$(dirname "$0")" rev-parse --show-toplevel)" || exit 1
k=$1; tries=$2; shift 2
find _tmp/tb-number -name '[0-9]*.txt' -delete
for h in "$@"; do for t in $(seq $tries); do
  HID="$h" HIDE_PORTS="${HP:-11}" DRV=${DRV:-/run/tb-fast.ko} EACH=6 _tmp/tb-number/go.sh $k 200:0b26:20 > _tmp/tb-number/o.txt 2>&1
  b=; for f in $(ls _tmp/tb-number/*.txt | grep -E "/[0-9]+\.txt$" | awk -F/ -v a=$k '{n=$NF+0; if(n>a&&n<=a+19)print}' | sort -t/ -k3 -V); do
    b="$b $(grep -c 'DPInAdapter' $f)i$(grep -c 'DPOutAdapter' $f)o$(grep -c '+-o IOThunderboltPort' $f)p$(grep "Max Port Number" $f | grep -c "= 10$")m"; done
  echo "size $h try $t:$b | $(grep -E 'taken back|STOPPED|NOT|= Mac has' _tmp/tb-number/o.txt | cut -c10-60 | paste -sd';' -)" | tee -a _tmp/tb-number/sizes.txt
  k=$((k+20))
done; done
