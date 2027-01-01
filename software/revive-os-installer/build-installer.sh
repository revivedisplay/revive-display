#!/bin/bash
# Builds "Revive Display OS <version>.dmg": the installer app "Install Revive Display OS.app" (pages: Welcome,
# Where, Settings, Confirm with the backup box, Install) with Revive Display inside. Run on an Intel iMac it puts
# Revive Display on the iMac's own disk next to macOS (macOS shrinks by 15 GB) or, on any Mac, onto an external
# drive (USB stick, SD card, external disk), and installs the Revive Display for iMac menu app.
#
#   VERSION=0.46 ./build-installer.sh          from reviveos/out/revive-display-<VERSION>.img (release image)
#   TEST=1 VERSION=0.50 ./build-installer.sh   Mike's test image (test SSH key!) for his own iMacs only
#   NOTARIZE=1 ...                              also notarize + staple the DMG (uploads it to Apple)
#   PAYLOAD_FROM="<an installer .dmg>" VERSION=…  a corrected installer around the SAME system: the system and its
#                                               start-up files are taken out of that installer as they are (no image,
#                                               no Docker needed); VERSION is then the new installer's own number
# Needs: Docker (the Revive Display builder image, for the ext4 steps), rsvg-convert, the Developer ID certificate.
# Output: software/revive-os-installer/out/Revive Display OS <version>.dmg   Work files: <project>/_tmp/pkg-build
set -euo pipefail
cd "$(dirname "$0")"
HERE=$PWD
VER=${VERSION:-0.50}
IMG=$HERE/../../reviveos/out/revive-display-$VER.img
[ "${TEST:-0}" = 1 ] && IMG=$HERE/../../reviveos/out/revive-os-$VER.img
W=$HERE/../../_tmp/pkg-build
OUT=$HERE/out
APPSIGN="${REVIVE_SIGN_APP:?set REVIVE_SIGN_APP to your Developer ID Application identity}"
FROM=${PAYLOAD_FROM:-}
if [ -n "$FROM" ]; then [ -f "$FROM" ] || { echo "missing $FROM"; exit 1; }
else [ -f "$IMG" ] || { echo "missing $IMG (build Revive Display $VER first)"; exit 1; }; fi

rm -rf "$W"
SUP="$W/root/Library/Application Support/Revive Display"
mkdir -p "$SUP/Installer/boot" "$W/root/Applications" "$W/root/Library/LaunchAgents" "$W/scripts" "$OUT"

echo "== the remover, on simulated iMacs (two disks, swapped numbers, Windows, stopped half way …)"
./test-uninstall.sh | tail -1; [ "${PIPESTATUS[0]}" = 0 ] || { echo "the remover failed its tests: ./test-uninstall.sh"; exit 1; }
echo "== the two partitions next to macOS, on disk images (the way of macOS 11+, and the older way for Catalina)"
./test-old-diskutil.sh | tail -1; [ "${PIPESTATUS[0]}" = 0 ] || { echo "making the partitions failed its tests: ./test-old-diskutil.sh"; exit 1; }

if [ -n "$FROM" ]; then
echo "== 1/6 + 2/6 the system and its start-up files as they are in $(basename "$FROM")"
mkdir -p "$W/from"
hdiutil attach -nobrowse -readonly -mountpoint "$W/from" "$FROM" >/dev/null
trap 'hdiutil detach "$W/from" >/dev/null 2>&1 || true' EXIT
FP="$W/from/Install Revive Display OS.app/Contents/Resources/Payload"
[ -f "$FP/root.img" ] && [ -f "$FP/boot/EFI/BOOT/BOOTX64.EFI" ] || { echo "no system in $FROM"; exit 1; }
cp -RX "$FP/boot/." "$SUP/Installer/boot/"
cp "$FP/root.img" "$SUP/Installer/root.img"
FROMSUM=$(shasum -a 256 "$FP/root.img" | cut -d" " -f1)
[ "$(shasum -a 256 "$SUP/Installer/root.img" | cut -d" " -f1)" = "$FROMSUM" ] || { echo "the system was not copied correctly"; exit 1; }
echo "   system: $(( $(stat -f %z "$SUP/Installer/root.img") / 1048576 )) MB, sha256 $FROMSUM"
hdiutil detach "$W/from" >/dev/null
trap - EXIT
else
echo "== 1/6 Revive Display from $IMG: start-up files + system partition"
DEV=$(hdiutil attach -nomount -imagekey diskimage-class=CRawDiskImage "$IMG" | awk 'NR==1{print $1}')
trap 'diskutil unmount "$W/esp" >/dev/null 2>&1 || true; hdiutil detach "$DEV" >/dev/null 2>&1 || true' EXIT
mkdir -p "$W/esp"
# diskutil sometimes can't mount the FAT start-up partition ("failed to mount", seen 2026-12-14 after a restart):
# then mount it directly with the msdos file system.
diskutil mount readOnly -mountPoint "$W/esp" "${DEV}s1" >/dev/null 2>&1 || mount -t msdos -o rdonly "${DEV}s1" "$W/esp" >/dev/null
cp -RX "$W/esp/." "$SUP/Installer/boot/"
diskutil unmount "$W/esp" >/dev/null 2>&1 || umount "$W/esp"
find "$SUP/Installer/boot" -name '._*' -delete
dd if="/dev/r${DEV#/dev/}s3" of="$W/root.raw" bs=4m 2>/dev/null
hdiutil detach "$DEV" >/dev/null
trap - EXIT

echo "== 2/6 system partition: no fixed partition IDs (the first start writes them), smallest size"
# The image's fstab names the USB stick's partitions: replace it (revive-firstboot writes the real one), then
# shrink the file system to its minimum (less to copy; it grows into its partition on the first start).
docker run --rm --platform linux/amd64 -v "$W:/w" reviveos-builder bash -c '
  set -e
  e2fsck -fy /w/root.raw >/dev/null || [ $? -le 1 ]
  printf "# Revive Display: written on the first start by revive-firstboot\n" > /tmp/fstab
  debugfs -w -R "rm /etc/fstab" /w/root.raw >/dev/null 2>&1
  debugfs -w -R "write /tmp/fstab /etc/fstab" /w/root.raw >/dev/null 2>&1
  debugfs -R "cat /etc/fstab" /w/root.raw 2>/dev/null | grep -q "first start" || { echo "fstab not replaced"; exit 1; }
  debugfs -R "stat /usr/lib/reviveos/revive-firstboot" /w/root.raw >/dev/null 2>&1 || { echo "this image has no revive-firstboot (too old)"; exit 1; }
  resize2fs -M /w/root.raw >/dev/null 2>&1
  e2fsck -fy /w/root.raw >/dev/null || [ $? -le 1 ]
  bc=$(dumpe2fs -h /w/root.raw 2>/dev/null | awk -F: "/^Block count/{gsub(/ /,\"\",\$2); print \$2}")
  bs=$(dumpe2fs -h /w/root.raw 2>/dev/null | awk -F: "/^Block size/{gsub(/ /,\"\",\$2); print \$2}")
  truncate -s $((bc * bs)) /w/root.raw
  echo "   system: $((bc * bs / 1048576)) MB"
'
mv "$W/root.raw" "$SUP/Installer/root.img"
fi

echo "== 3/6 Revive Display for iMac app"
( cd app && swift build -c release --arch x86_64 >/dev/null )
APP="$W/root/Applications/Revive Display for iMac.app"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp app/.build/x86_64-apple-macosx/release/ReviveOSMenu "$APP/Contents/MacOS/Revive Display for iMac"
rsvg-convert -w 18 -h 18 ../../branding/boot-menu/display-icon-plain.svg -o "$APP/Contents/Resources/MenuIcon.png"
rsvg-convert -w 36 -h 36 ../../branding/boot-menu/display-icon-plain.svg -o "$APP/Contents/Resources/MenuIcon@2x.png"
# its own app icon: without one macOS showed a blank placeholder in its dialogs ("Restart as Display?", 2026-12-18)
cp ../../branding/revive-display-app.icns "$APP/Contents/Resources/AppIcon.icns"
# Languages: app/Localization/<lang>.lproj (English master made by make-strings.py)
../make-strings.py app/Sources/ReviveOSMenu app/Localization "Revive Display for iMac" >/dev/null
cp -R app/Localization/*.lproj "$APP/Contents/Resources/"
LANGS=$(cd app/Localization && for d in *.lproj; do printf '<string>%s</string>' "${d%.lproj}"; done)
cat > "$APP/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleName</key><string>Revive Display for iMac</string>
  <key>CFBundleDisplayName</key><string>Revive Display for iMac</string>
  <key>CFBundleIdentifier</key><string>com.revivedisplay.osmenu</string>
  <key>CFBundleExecutable</key><string>Revive Display for iMac</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$VER</string>
  <key>CFBundleVersion</key><string>$VER</string>
  <key>CFBundleDevelopmentRegion</key><string>en</string>
  <key>CFBundleLocalizations</key><array>$LANGS</array>
  <key>LSMinimumSystemVersion</key><string>10.15</string>
  <key>LSUIElement</key><true/>
  <key>NSAppleEventsUsageDescription</key><string>Revive Display restarts this iMac when you choose Restart as Display.</string>
</dict></plist>
EOF
codesign --force --options runtime --timestamp --sign "$APPSIGN" "$APP"
cat > "$W/root/Library/LaunchAgents/com.revivedisplay.osmenu.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>com.revivedisplay.osmenu</string>
  <key>ProgramArguments</key><array><string>/Applications/Revive Display for iMac.app/Contents/MacOS/Revive Display for iMac</string></array>
  <key>RunAtLoad</key><true/>
  <key>LimitLoadToSessionType</key><string>Aqua</string>
</dict></plist>
EOF


echo "== 4/6 the installer app"
( cd installer-app && swift build -c release --arch x86_64 --arch arm64 >/dev/null )
../make-strings.py installer-app/Sources/ReviveInstaller installer-app/Localization "Install Revive Display OS" >/dev/null
IAPP="$W/dmg/Install Revive Display OS.app"
PAY="$IAPP/Contents/Resources/Payload"
mkdir -p "$IAPP/Contents/MacOS" "$PAY"
cp installer-app/.build/apple/Products/Release/ReviveInstaller "$IAPP/Contents/MacOS/Install Revive Display OS"
cp -R installer-app/Localization/*.lproj "$IAPP/Contents/Resources/"
cp ../../branding/revive-display-app.icns "$IAPP/Contents/Resources/AppIcon.icns"
sips -z 128 128 ../../website/icon.png --out "$IAPP/Contents/Resources/Logo.png" >/dev/null
mv "$SUP/Installer/root.img" "$PAY/root.img"
mv "$SUP/Installer/boot" "$PAY/boot"
mv "$W/root/Applications/Revive Display for iMac.app" "$PAY/"
cp "$W/root/Library/LaunchAgents/com.revivedisplay.osmenu.plist" "$PAY/"
install -m 0755 scripts/install-reviveos scripts/uninstall-reviveos scripts/reset-pairing "$PAY/"
ILANGS=$(cd installer-app/Localization && for d in *.lproj; do printf '<string>%s</string>' "${d%.lproj}"; done)
cat > "$IAPP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleName</key><string>Install Revive Display OS</string>
  <key>CFBundleDisplayName</key><string>Install Revive Display OS</string>
  <key>CFBundleIdentifier</key><string>com.revivedisplay.osinstaller</string>
  <key>CFBundleExecutable</key><string>Install Revive Display OS</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$VER</string>
  <key>CFBundleVersion</key><string>$VER</string>
  <key>CFBundleDevelopmentRegion</key><string>en</string>
  <key>CFBundleLocalizations</key><array>$ILANGS</array>
  <key>LSMinimumSystemVersion</key><string>10.15</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSRemovableVolumesUsageDescription</key><string>Install Revive Display OS writes Revive Display onto the drive you chose.</string>
</dict></plist>
PLIST
codesign --force --options runtime --timestamp --sign "$APPSIGN" "$IAPP"
codesign --verify --strict --deep "$IAPP"

echo "== 5/6 disk image"
cat > "$W/dmg/READ ME FIRST.txt" <<TXT
Revive Display $VER
Designed and built by Mike Wolf in Berlin.

Revive Display turns an Intel iMac (Late 2012 - 2020) into a display for another Mac.

1. Open "Install Revive Display OS" (on the iMac itself, macOS 10.15 Catalina or newer).
2. Pick where it goes: the iMac's own disk, next to macOS (15 GB of free space; macOS and your files stay
   as they are), or an external drive (USB stick, SD card, external disk: it is erased).
   An external drive can also be made on any other Mac.
3. Type the Wi-Fi and the passwords if you like (all optional), tick the backup box, click Install.
4. Start the iMac with the Option key held and pick Revive Display (once).

Make a Time Machine backup first. To remove it: the monitor icon in the menu bar > Remove Revive Display...
Free, never sold: https://revivedisplay.com    Bugs and questions: info@revivedisplay.com
TXT
DMG="$OUT/Revive Display OS $VER.dmg"
mkdir -p "$OUT"
rm -f "$DMG"
hdiutil create -volname "Revive Display OS $VER" -srcfolder "$W/dmg" -format UDZO -imagekey zlib-level=6 -ov "$DMG" >/dev/null
codesign --force --timestamp --sign "$APPSIGN" "$DMG"

echo "== 6/6 notarize"
if [ "${NOTARIZE:-0}" = 1 ]; then
  xcrun notarytool submit "$DMG" --keychain-profile "${REVIVE_NOTARY_PROFILE:?set REVIVE_NOTARY_PROFILE to your notarytool keychain profile}" --wait | tee "$W/notary.txt"
  grep -q "status: Accepted" "$W/notary.txt" || { echo "notarization failed"; exit 1; }
  xcrun stapler staple "$DMG"
else
  echo "   skipped (NOTARIZE=1 to notarize)"
fi
ls -la "$DMG"
