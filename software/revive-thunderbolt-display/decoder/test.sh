#!/bin/bash
# Builds the decoder and its test, makes the reference with sst_ref.py, compares. Frames and PNGs go to _tmp, never into git.
#   test.sh [kept picture file]      default: runs/2026-12-23-run-c/run-3-picture.bin (only on the MacBook Pro, 192 MB)
cd "$(dirname "$0")" || exit 1
PIC=${1:-../runs/2026-12-23-run-c/run-3-picture.bin}; OUT=../../../_tmp/decoder; mkdir -p $OUT
[ -f "$PIC" ] || { echo "no picture file $PIC"; exit 2; }
[ -f $OUT/ref.rgb -a $OUT/ref.rgb -nt "$PIC" -a $OUT/ref.rgb -nt sst_ref.py ] || python3 -I sst_ref.py "$PIC" $OUT/ref.rgb || exit 1
cc -O2 -g -Wall -Wextra -fsanitize=address,undefined -o $OUT/sst-test-asan sst.c sst-test.c && ASAN_OPTIONS=detect_leaks=0 $OUT/sst-test-asan "$PIC" $OUT/ref.rgb | grep -v "^speed" || exit 1
cc -O2 -Wall -Wextra -o $OUT/sst-test sst.c sst-test.c && $OUT/sst-test "$PIC" $OUT/ref.rgb | grep -E "^speed|CHECK"
