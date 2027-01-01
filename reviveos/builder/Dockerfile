# Build environment for the Revive Display image (Intel iMacs are x86-64, so this runs as linux/amd64).
FROM --platform=linux/amd64 debian:trixie

RUN apt-get update \
 && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
      mmdebstrap ca-certificates debian-archive-keyring gpg \
      dosfstools mtools e2fsprogs fdisk uuid-runtime xz-utils \
      cmake ninja-build g++ git pkg-config \
      libdrm-dev libavcodec-dev libswscale-dev libavutil-dev libva-dev \
 && rm -rf /var/lib/apt/lists/*

# mmdebstrap hands apt file descriptors above 9 ("cat >&13"); dash can't redirect those, bash can.
RUN ln -sf bash /bin/sh
