#!/bin/bash
# On another Mac: puts the test tools where the scripts expect them (_tmp/tbdrv and _tmp/tb-number, not in git) and builds the driver.
# Needs: Docker, and reviveos/keys/ from the first Mac (never in git). Runs nothing on an iMac.
cd "$(git -C "$(dirname "$0")" rev-parse --show-toplevel)" || exit 1
T=software/revive-thunderbolt-display/test-driver; D=_tmp/tbdrv; N=_tmp/tb-number; mkdir -p $D $N
cp $T/1-patch.py $D/patch.py; cp $T/2-patch-answer.py $D/patch-answer.py; cp $T/3-patch-flood.py $D/patch-flood.py
cp $T/4-patch-fast.py $D/patch-fast.py; cp $T/5-patch-screen.py $D/patch-screen.py; cp $T/screen.c $D/; cp $T/build.sh $D/build-screen.sh; cp $T/get-source.sh $D/get.sh
cp $T/imac3.sh $N/i; cp $T/run-and-watch.sh $N/go.sh; cp $T/put.sh $T/show.sh $T/screen.sh $T/until.sh $T/run-series.sh $T/mock.py $N/; chmod +x $N/*.sh $N/i
[ "$1" = nobuild ] && { echo "tools in place"; exit 0; }
[ -f $D/src/nhi.c ] || docker run --rm --platform linux/amd64 -v "$PWD/$D:/w" debian:trixie bash /w/get.sh
docker run --rm --platform linux/amd64 -v "$PWD/$D:/w" debian:trixie bash /w/build-screen.sh
BUILD_ONLY=1 software/revive-thunderbolt-display/decoder/show-test.sh      # tb-show for iMac3: _tmp/tb-show/tb-show
[ -d reviveos/keys ] || echo "reviveos/keys is missing: copy it from the first Mac"
