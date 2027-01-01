#!/bin/bash
# Debian's cage (the kiosk compositor of the Ready screen, AirPlay and the old HDMI route) with one addition:
# a background picture (CAGE_BACKGROUND=<png>) under every window, background.patch. Without it cage showed an
# empty black screen for a moment between the boot logo and Ready (iMac3, 2026-12-19).
# Builds out/cage-<debian version> for the image (inside.sh installs it as /usr/bin/cage).
set -euo pipefail
cd "$(dirname "$0")"
mkdir -p out
docker run --rm --platform linux/amd64 -v "$PWD:/c" debian:trixie bash -euo pipefail -c '
  echo "deb-src http://deb.debian.org/debian trixie main" > /etc/apt/sources.list.d/src.list
  apt-get -qq update >/dev/null
  DEBIAN_FRONTEND=noninteractive apt-get -qq install -y dpkg-dev libpng-dev libdrm-dev >/dev/null
  DEBIAN_FRONTEND=noninteractive apt-get -qq build-dep -y cage >/dev/null
  cd /tmp && apt-get -qq source cage >/dev/null 2>&1
  ver=$(dpkg-parsechangelog -l cage-*/debian/changelog -S Version)
  cd cage-*/ && patch -p1 < /c/background.patch
  meson setup build --buildtype=release -Dman-pages=disabled 2>&1 | tail -5 && { ninja -C build > /tmp/ninja.log 2>&1 || { tail -30 /tmp/ninja.log; exit 1; }; }
  strip build/cage && install -m 0755 build/cage /c/out/cage-$ver
  echo "built out/cage-$ver"'
