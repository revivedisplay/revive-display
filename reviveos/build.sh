#!/bin/bash
# Build the Revive Display USB-stick image on a Mac (needs Docker Desktop, Python with Pillow, rsvg-convert).
# Result: reviveos/out/revive-os-<version>.img and .img.xz (write either to a USB stick with balenaEtcher).
set -euo pipefail
cd "$(dirname "$0")"

echo "== boot screen (still logo + progress bar), start picture and Ready screen"
rm -rf out/gen
mkdir -p out/gen/plymouth
python3 ../branding/boot-static/make_boot_static.py >/dev/null
cp plymouth/reviveos.script plymouth/reviveos.plymouth out/gen/plymouth/
cp ../branding/boot-static/wordmark.png out/gen/plymouth/logo.png   # placeholder wordmark (the revive head is gone)
cp ../branding/boot-static/track.png ../branding/boot-static/fill.png \
   ../branding/boot-static/shutdown.png ../branding/boot-static/restart.png out/gen/plymouth/
cp ../branding/boot-static/splash-4k.bmp out/gen/splash-4k.bmp
python3 ../branding/make_imac_screens.py out/gen/screens     # Ready / Shutting down / Restarting in every language
cp out/gen/screens/en/ready.png out/gen/ready.png
# Test builds: remote login for diagnosis with the project-only key in keys/ (never committed).
cp keys/reviveos-test.pub out/gen/authorized_keys

echo "== builder container"
docker build --platform linux/amd64 -q -t reviveos-builder builder/ >/dev/null

echo "== image (this takes a while: the Intel build runs emulated on Apple Silicon)"
docker run --rm --privileged --platform linux/amd64 \
  -e VERSION="${VERSION:-0.50}" -e RELEASE="${RELEASE:-0}" \
  -v "$(cd .. && pwd)":/work -w /work/reviveos \
  reviveos-builder ./inside.sh
