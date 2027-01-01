#!/bin/bash
# Makes a Revive Display update release in out/release-<version>/ (nothing is published unless PUBLISH=1):
#   revive-os-<version>-root.img     the system partition of out/revive-os-<version>.img (what revive-update installs)
#   Revive-Display-<version>.zip     the notarized Revive Display app, if software/revive-display/build has it
#   revive-display-update.json + .sig        the manifest (versions, sizes, SHA-256), signed with keys/revive-update-private.pem
#   wolf-update.json + .sig                  the same for apps up to 0.59 (they look for that name). It offers them only the
#                                            hand-over app (build-app.sh BRIDGE=1, Handover.swift), not the iMac's system: an old
#                                            app can't find an updated iMac, so the app always comes first
# Revive Display ("Check for Updates") reads the manifest from the newest GitHub release, checks the signature,
# offers the update (never installs by itself) and passes the image to the iMac, which checks again.
#   ./make-update.sh 0.32 [notes file]          PUBLISH=1 ./make-update.sh 0.32 notes.md   (asks Mike first)
set -euo pipefail
cd "$(dirname "$0")"
V=${1:?version}; NOTES=${2:-}
KEY=keys/revive-update-private.pem; R=out/release-$V
# Releases come only from the clean image (RELEASE=1 ./build.sh: no test SSH key, no test console). TEST=1 uses
# Mike's test image for a private try; it can never be published.
IMG=out/revive-display-$V.img
if [ "${TEST:-0}" = 1 ]; then
  IMG=out/revive-os-$V.img
  [ "${PUBLISH:-0}" = 1 ] && { echo "refused: a test image (TEST=1) is never published"; exit 1; }
fi
# Test builds end in "b" (0.71.2b) and stay here: public numbers are only 0.72, 0.73, … (Mike, 2026-12-22).
public() { case "$1" in *[!0-9.]*|*.*.*|'') echo "refused: $2 $1 is a test build, never published"; exit 1 ;; esac; }
[ "${PUBLISH:-0}" = 1 ] && public "$V" "version"
REPO=${REPO:-revivedisplay/revive-display-releases}
[ -f "$IMG" ] && [ -f "$KEY" ] || { echo "need $IMG and $KEY"; exit 1; }
# Where the system partition sits in the image (inside.sh: 1 MiB + 512 MiB boot + 32 MiB REVIVE OS) and how big it is
ROOT_SKIP_MIB=545; ROOT_MIB=3584
# A release image has no test access (the test SSH key, SSH on, the root console on tty2, the iperf3 server): look into
# the finished image before anything is cut out of it. It is read without mounting (macOS can't mount ext4) by
# check-release-image.py. Not being able to read it counts as refused. TEST=1 is Mike's own image, which has them on purpose.
if [ "${TEST:-0}" != 1 ]; then
  echo "== checking $IMG for test access"
  python3 -I ./check-release-image.py "$IMG" "$ROOT_SKIP_MIB" "$ROOT_MIB" || { echo "refused: $IMG is not a clean release image (RELEASE=1 ./build.sh makes one)"; exit 1; }
fi
rm -rf "$R"; mkdir -p "$R"
# The system partition: same place revive-update's callers take it from (MiB 545, 3584 MiB)
echo "== system image"
dd if="$IMG" of="$R/revive-display-os-$V-root.img" bs=1m skip="$ROOT_SKIP_MIB" count="$ROOT_MIB" status=none
RSIZE=$(stat -f %z "$R/revive-display-os-$V-root.img"); RSHA=$(shasum -a 256 "$R/revive-display-os-$V-root.img" | cut -c1-64)
# GitHub takes files up to 2 GB: the download is the xz copy (the app unpacks it and checks the unpacked file too)
echo "== compressing (xz)"
xz -6 -T0 -k -c "$R/revive-display-os-$V-root.img" > "$R/revive-display-os-$V-root.img.xz"
XSIZE=$(stat -f %z "$R/revive-display-os-$V-root.img.xz"); XSHA=$(shasum -a 256 "$R/revive-display-os-$V-root.img.xz" | cut -c1-64)
APP="../software/revive-display/build/app/Revive Display.app"
DV=""; DSIZE=0; DSHA=""
if [ -d "$APP" ]; then
  echo "== Revive Display"
  [ "${PUBLISH:-0}" = 1 ] && ! xcrun stapler validate "$APP" >/dev/null 2>&1 && { echo "refused: $APP is not notarized"; exit 1; }
  DV=$(plutil -extract CFBundleShortVersionString raw "$APP/Contents/Info.plist")
  [ "${PUBLISH:-0}" = 1 ] && public "$DV" "the app"
  ditto -c -k --keepParent "$APP" "$R/Revive-Display-App-$DV.zip"
  DSIZE=$(stat -f %z "$R/Revive-Display-App-$DV.zip"); DSHA=$(shasum -a 256 "$R/Revive-Display-App-$DV.zip" | cut -c1-64)
fi
BR="../software/revive-display/out/bridge/Revive Display.app"
BSIZE=0; BSHA=""
if [ -n "$DV" ]; then
  [ -d "$BR" ] || { echo "missing the hand-over app (BRIDGE=1 software/revive-display/build-app.sh)"; exit 1; }
  [ "$(plutil -extract CFBundleShortVersionString raw "$BR/Contents/Info.plist")" = "$DV" ] || { echo "the hand-over app isn't version $DV"; exit 1; }
  [ "${PUBLISH:-0}" = 1 ] && ! xcrun stapler validate "$BR" >/dev/null 2>&1 && { echo "refused: $BR is not notarized"; exit 1; }
  ditto -c -k --keepParent "$BR" "$R/Revive-Display-App-$DV-from-0.59.zip"
  BSIZE=$(stat -f %z "$R/Revive-Display-App-$DV-from-0.59.zip"); BSHA=$(shasum -a 256 "$R/Revive-Display-App-$DV-from-0.59.zip" | cut -c1-64)
fi
echo "== manifest"
BASE="https://github.com/$REPO/releases/download/v$V"
# UPDATE_BASE=file:///Users/Shared/revive-update-test : a release that is tried from a folder first, nothing online. On the
# test Mac: copy the release folder there and  defaults write com.revivedisplay.app UpdateBaseURL "file:///Users/Shared/revive-update-test/"
if [ -n "${UPDATE_BASE:-}" ]; then
  [ "${PUBLISH:-0}" = 1 ] && { echo "refused: a release with UPDATE_BASE is for a local try, never published"; exit 1; }
  BASE=${UPDATE_BASE%/}
fi
python3 - "$R/revive-display-update.json" "$V" "$RSIZE" "$RSHA" "$BASE" "$DV" "$DSIZE" "$DSHA" "$NOTES" "$XSIZE" "$XSHA" "$BSIZE" "$BSHA" "$R/wolf-update.json" <<'PY'
import json, sys
out, v, rsize, rsha, base, dv, dsize, dsha, notes, xsize, xsha, bsize, bsha, legacy = sys.argv[1:]
m = {"reviveos": {"version": v, "url": f"{base}/revive-display-os-{v}-root.img", "size": int(rsize), "sha256": rsha,
                "xz": {"url": f"{base}/revive-display-os-{v}-root.img.xz", "size": int(xsize), "sha256": xsha}}}
if dv: m["revivedisplay"] = {"version": dv, "url": f"{base}/Revive-Display-App-{dv}.zip", "size": int(dsize), "sha256": dsha}
# the app hands this list on to the iMac, and an iMac on 0.67 or older looks its system up under this name
m["wolfos"] = m["reviveos"]
old = {}
# 0.58 shows the version as it is written here, also on its button ("Update Revive Display to …"), and compares only the
# numbers between the dots. The words get its menu closed before the Mac asks for the password (see build-app.sh)
if dv: old["wolfdisplay"] = {"version": dv + ".0 and close menu", "url": f"{base}/Revive-Display-App-{dv}-from-0.59.zip", "size": int(bsize), "sha256": bsha}
if notes: old["notes"] = open(notes).read().strip()
json.dump(old, open(legacy, "w"), indent=1, ensure_ascii=False)
if notes: m["notes"] = open(notes).read().strip()
json.dump(m, open(out, "w"), indent=1, ensure_ascii=False)
PY
for j in revive-display-update.json wolf-update.json; do
  openssl dgst -sha256 -sign "$KEY" -out "$R/$j.sig" "$R/$j"
  openssl dgst -sha256 -verify overlay/usr/share/reviveos/update-public.pem -signature "$R/$j.sig" "$R/$j"
done
ls -l "$R"
if [ "${PUBLISH:-0}" = 1 ]; then
  echo "== publish v$V on $REPO (every Revive Display that checks will offer it)"
  # everything but the unpacked system (over GitHub's 2 GB; the .xz is the download), plus EXTRA files (installers)
  gh release create "v$V" --repo "$REPO" --latest --title "Revive Display $V" ${NOTES:+--notes-file "$NOTES"} \
    $(ls "$R"/* | grep -v -- "-root.img$") ${EXTRA:-}
fi
