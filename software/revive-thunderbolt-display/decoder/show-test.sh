#!/bin/bash
# tb-show's test, in Docker (debian:trixie, amd64, as on iMac3): builds tb-show for iMac3 (needs libdrm) and the test build,
# then plays run C's saved picture at its real speed: 1. normal, 2. the screen slowed down to 50 ms a frame, 3. the reader
# slowed down to 60 MB/s (6 passes: the packets kept must be from a loss 5 s or more after the first frame). Frames may be skipped, none may be broken, the delay may not grow, tb-show ends by itself.
# Also a 5 s pause: with the driver's "display off" or with idle packets tb-show must survive and show black, without them end as
# before; idle packets that then stop: end; idle packets before the first frame, longer than --wait: no end.
#   show-test.sh [kept picture file]     needs the reference from test.sh (_tmp/decoder/ref.rgb)
cd "$(git -C "$(dirname "$0")" rev-parse --show-toplevel)" || exit 1
PIC=${1:-software/revive-thunderbolt-display/runs/2026-12-23-run-c/run-3-picture.bin}
if [ -z "${BUILD_ONLY:-}" ] && { [ ! -f "$PIC" ] || [ ! -f _tmp/decoder/ref.rgb ]; }; then echo "needs $PIC and _tmp/decoder/ref.rgb (run decoder/test.sh first)"; exit 2; fi
docker run --rm --platform linux/amd64 -v "$PWD:/r" -w /r -e PIC="$PIC" -e BUILD_ONLY="${BUILD_ONLY:-}" debian:trixie bash -c '
set -e
apt-get update -qq; DEBIAN_FRONTEND=noninteractive apt-get install -y -qq --no-install-recommends gcc libc6-dev libdrm-dev pkg-config python3-minimal >/dev/null
D=software/revive-thunderbolt-display/decoder; O=_tmp/tb-show; mkdir -p $O
sed -n "/^\/\* stream: begin/,/^\/\* stream: end/p" software/revive-thunderbolt-display/test-driver/screen.c > $O/stream-kernel.inc
grep -q "scr_stream_take" $O/stream-kernel.inc
gcc -O2 -Wall -Wextra -o $O/tb-show $D/tb-show.c $D/tb-show-kms.c $D/sst.c $(pkg-config --cflags --libs libdrm) -lpthread
gcc -O2 -Wall -Wextra -Wno-unused-function -I$O -o $O/tb-show-sim $D/tb-show.c $D/tb-show-sim.c $D/sst.c -lpthread
echo "built: $O/tb-show (for iMac3) and $O/tb-show-sim"
[ -n "$BUILD_ONLY" ] && exit 0
r=0
SIM_FILE=$PIC SIM_REF=_tmp/decoder/ref.rgb SIM_EXPECT=normal $O/tb-show-sim > $O/normal.log || r=1; tail -5 $O/normal.log
SIM_FILE=$PIC SIM_REF=_tmp/decoder/ref.rgb SIM_EXPECT=slow-show TB_SHOW_SLOW_SHOW=50 $O/tb-show-sim > $O/slow-show.log || r=1; tail -5 $O/slow-show.log
SIM_FILE=$PIC SIM_REF=_tmp/decoder/ref.rgb SIM_EXPECT=dark SIM_PAUSE_MS=5000 SIM_DARK=1 $O/tb-show-sim > $O/dark.log || r=1; tail -4 $O/dark.log
SIM_FILE=$PIC SIM_REF=_tmp/decoder/ref.rgb SIM_EXPECT=pause SIM_PAUSE_MS=5000 $O/tb-show-sim > $O/pause.log || r=1; tail -4 $O/pause.log
SIM_FILE=$PIC SIM_REF=_tmp/decoder/ref.rgb SIM_EXPECT=first-fail SIM_FIRST_FAIL_MS=500 $O/tb-show-sim > $O/first-fail.log || r=1; tail -4 $O/first-fail.log
SIM_FILE=$PIC SIM_REF=_tmp/decoder/ref.rgb SIM_EXPECT=retake SIM_FIRST_FAIL_MS=100000 SIM_RETAKE_FIXES=1 $O/tb-show-sim > $O/retake.log || r=1; tail -4 $O/retake.log
SIM_FILE=$PIC SIM_REF=_tmp/decoder/ref.rgb SIM_EXPECT=screen-fail SIM_FIRST_FAIL_MS=100000 $O/tb-show-sim > $O/screen-fail.log || r=1; tail -4 $O/screen-fail.log
SIM_FILE=$PIC SIM_REF=_tmp/decoder/ref.rgb SIM_EXPECT=idle SIM_PAUSE_MS=5000 SIM_IDLE=1 $O/tb-show-sim > $O/idle.log || r=1; tail -4 $O/idle.log
SIM_FILE=$PIC SIM_REF=_tmp/decoder/ref.rgb SIM_EXPECT=idle-stop SIM_PAUSE_MS=3000 SIM_IDLE=1 SIM_STOP_AFTER_PAUSE=1 $O/tb-show-sim > $O/idle-stop.log || r=1; tail -4 $O/idle-stop.log
SIM_FILE=$PIC SIM_REF=_tmp/decoder/ref.rgb SIM_EXPECT=idle-first SIM_IDLE_FIRST_MS=4000 $O/tb-show-sim --wait 2 > $O/idle-first.log || r=1; tail -4 $O/idle-first.log
rm -rf $O/keep; mkdir -p $O/keep
SIM_FILE=$PIC SIM_REF=_tmp/decoder/ref.rgb SIM_EXPECT=slow-read SIM_KEEP=1 SIM_PASSES=6 TB_SHOW_SLOW_READ=60 $O/tb-show-sim --keep $O/keep > $O/slow-read.log || r=1; tail -6 $O/slow-read.log
python3 -I - $O/keep/loss-1.bin <<"P" || r=1
import struct, sys
b = open(sys.argv[1], "rb").read(); i = n = stamps = 0; kinds = set()
while i + 4 <= len(b):
    w, = struct.unpack_from("<I", b, i); l = w & 0xfff; k = w >> 12 & 15
    assert l <= 256 and k in (1, 2, 3, 4, 13, 14, 15), ("bad record", i, hex(w))
    if i + 4 + l > len(b): break                          # the last record may be cut
    kinds.add(k); stamps += k == 15; n += 1; i += 4 + (l + 3 & ~3)
assert len(b) - i < 260 and stamps >= 10 and {1, 2, 3, 15} <= kinds, (len(b) - i, stamps, kinds)
print("kept file: %d MB, %d records, %d frame starts, whole records only: ok" % (len(b) >> 20, n, stamps))
P
python3 -I - $O/keep/loss-1.txt <<"P" || r=1
import re, sys
t = open(sys.argv[1]).read(); m = re.search(r"from 5\.0 s after the first frame on: after \d+ frames, ([\d.]+) s after the first frame", t)
assert m and float(m.group(1)) >= 5, t                       # not the losses at the start: one from 5 s on
print("kept loss %s s after the first frame: ok" % m.group(1))
P
for f in $O/normal.log $O/slow-show.log $O/dark.log $O/pause.log $O/first-fail.log $O/retake.log $O/screen-fail.log $O/idle.log $O/idle-stop.log $O/idle-first.log $O/slow-read.log; do python3 -I -c "open(\"$f\", encoding=\"utf-8\").read()" || { echo "not clean text: $f"; r=1; }; done
[ $r = 0 ] && echo "SHOW TEST OK" || echo "SHOW TEST FAILED"; exit $r'
