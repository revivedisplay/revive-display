#!/bin/bash
# screen.sh again and again (at most $1 times) until the Mac's control messages reached the iMac
cd "$(git -C "$(dirname "$0")" rev-parse --show-toplevel)" || exit 1
for n in $(seq ${1:-5}); do
  _tmp/tb-number/i 'rm -f /run/tb-screen.log /run/tb-screen.picture'
  _tmp/tb-number/screen.sh > _tmp/tb-number/o.txt
  s=$(_tmp/tb-number/i 'stat -c %s /run/tb-screen.log 2>/dev/null || echo 0')
  echo "try $n: log $s bytes; $(grep -E 'cycle|STOPPED|NOT|taken back' _tmp/tb-number/o.txt | cut -c10-110 | tail -2 | paste -sd';' -)"
  [ "$s" -gt 0 ] && break
done
grep -vE "WARNING|router words changed|HPD State" _tmp/tb-number/o.txt | cut -c1-300
