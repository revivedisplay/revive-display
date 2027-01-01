#!/bin/bash
# the result of the last run, short
cd "$(git -C "$(dirname "$0")" rev-parse --show-toplevel)" || exit 1
grep -vE "ring [0-3]:|WARNING|router words" _tmp/tb-number/o.txt | awk '/FOUND|NOT|STOPPED|kind|unplugged for|ours|round over|BUG|Oops/||/screen: port 1 counter/' | cut -c1-240 | head -${1:-24}
_tmp/tb-number/i 'cd /run; wc -l < tb-screen.log; grep -vE "in: |ACK |sent pdf 1|AUX (40|10|50) 00 5[02]|no ACK" tb-screen.log | cut -c1-170 | head -90; ls -l tb-screen.picture'
