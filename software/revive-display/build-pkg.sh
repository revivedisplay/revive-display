#!/bin/bash
# Builds the Mac installer: "Revive Display App <version>.dmg" with "Install Revive Display App.pkg" and
# "Uninstall Revive Display.app" inside. The .pkg puts
# Revive Display.app in /Applications and the sound driver (ReviveAudio.driver) in /Library/Audio/Plug-Ins/HAL,
# restarts Core Audio and opens the app. Everything universal (Apple Silicon + Intel), signed, notarized, stapled.
#   VERSION=0.54 ./build-pkg.sh
#   NOTARIZE=0 ...   skip notarization (quick local test)
# Output: software/revive-display/out/Revive Display App <version>.dmg   Work files: <project>/_tmp/mac-pkg
set -euo pipefail
cd "$(dirname "$0")"
VER=${VERSION:?VERSION=x.yz}
ROOTDIR=$(cd ../.. && pwd)
W=$ROOTDIR/_tmp/mac-pkg
DRVB=$ROOTDIR/_tmp/drv-universal
OUT=$PWD/out
APPSIGN="${REVIVE_SIGN_APP:?set REVIVE_SIGN_APP to your Developer ID Application identity}"
PKGSIGN="${REVIVE_SIGN_PKG:?set REVIVE_SIGN_PKG to your Developer ID Installer identity}"
rm -rf "$W"; mkdir -p "$W/root/Applications" "$W/root/Library/Audio/Plug-Ins/HAL" "$W/scripts" "$OUT"

echo "== 1/5 app"
VERSION=$VER INSTALL=0 NOTARIZE=0 ./build-app.sh | tail -1
ditto "build/app/Revive Display.app" "$W/root/Applications/Revive Display.app"

echo "== 2/5 sound driver (universal)"
cmake -S .. -B "$DRVB" -G Ninja -DCMAKE_BUILD_TYPE=Release -DCMAKE_OSX_ARCHITECTURES="arm64;x86_64" >/dev/null
cmake --build "$DRVB" --target ReviveAudio | tail -1
DRV=$W/root/Library/Audio/Plug-Ins/HAL/ReviveAudio.driver
ditto "$DRVB/mac-driver/ReviveAudio.driver" "$DRV"
[ "$(lipo -archs "$DRV/Contents/MacOS/ReviveAudio")" = "x86_64 arm64" ] || { echo "driver not universal"; exit 1; }
codesign --force --options runtime --timestamp --sign "$APPSIGN" "$DRV"

echo "== 3/5 installer package"
cat > "$W/scripts/preinstall" <<'SH'
#!/bin/bash
# What 0.59 and older left on this Mac under their old ID (docs/rename-migration.md)
APP="/Applications/Revive Display.app"; ASIDE="/Applications/Revive Display (before 0.60).app"
U=$(stat -f %u /dev/console)
# The running programs whose file is in $APP now. Not by the command line: that keeps the old place after a move, and
# would name the version that was moved aside and still shows the picture.
ours() { for p in $(pgrep -f "Contents/MacOS/Revive Display"); do lsof -a -p "$p" -d txt -Fn 2>/dev/null | grep -qxF "n$APP/Contents/MacOS/Revive Display" && echo "$p"; done; }
OLD=$(/usr/libexec/PlistBuddy -c "Print CFBundleIdentifier" "$APP/Contents/Info.plist" 2>/dev/null)
case "$OLD" in *.wolfdisplay)
  if pgrep -fl "$APP/Contents/MacOS/Revive Display" | grep -v -q -- "--hotkey-helper"; then
    # It is running and may be showing the picture on the user's only screen: it goes on, just moved aside, until the
    # new app has its permissions and takes over (Handover.swift removes it then).
    rm -rf "$ASIDE"; mv "$APP" "$ASIDE"
  else
    # not running: it goes. The privacy entries first: macOS only finds them while an app with that ID is there.
    [ "$U" -gt 0 ] && launchctl asuser "$U" sudo -u "#$U" tccutil reset All $OLD >/dev/null 2>&1
    tccutil reset All $OLD >/dev/null 2>&1
    rm -rf "$APP"
  fi ;;
esac
rm -rf /Library/Audio/Plug-Ins/HAL/WolfOSAudio.driver
for r in $(pkgutil --pkgs | grep "\.wolfdisplay\.pkg$"); do pkgutil --forget "$r" >/dev/null 2>&1; done
# quit a running Revive Display before its files are replaced (a hung copy whose files were swapped froze the screen)
if [ -n "$(ours)" ]; then
  osascript -e 'tell application id "com.revivedisplay.app" to quit' >/dev/null 2>&1 || true
  for _ in $(seq 1 20); do [ -n "$(ours)" ] || break; sleep 0.5; done
  kill -9 $(ours) 2>/dev/null || true
fi
# a Mac with no audio drivers can have a broken HAL "folder" left by an old copy command (Contents/ directly inside)
[ -d /Library/Audio/Plug-Ins/HAL/Contents ] && rm -rf /Library/Audio/Plug-Ins/HAL/Contents      # only that: other makers' sound drivers stay
rm -rf /Library/Audio/Plug-Ins/HAL/ReviveAudio.driver
exit 0
SH
cat > "$W/scripts/postinstall" <<'SH'
#!/bin/bash
# With an app of the same name but another ID in Applications (0.59 and older), macOS decides before preinstall runs that
# ours goes into a folder "Revive Display.localized" next to it (Mike, 2026-12-22: installed, but nothing opened)
APP="/Applications/Revive Display.app"; ELSE="/Applications/Revive Display.localized"
if [ -d "$ELSE/Revive Display.app" ]; then
  [ -d "$APP" ] && [ "$ELSE/Revive Display.app" -nt "$APP" ] && rm -rf "$APP"
  [ -d "$APP" ] || mv "$ELSE/Revive Display.app" "$APP"
  rm -rf "$ELSE"
fi
[ -d "$APP" ] || exit 1                            # the installer then says that it failed, instead of "successful"
killall -9 coreaudiod 2>/dev/null || true          # loads the new sound driver
U=$(stat -f %u /dev/console)
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$APP" 2>/dev/null
[ "$U" -gt 0 ] && launchctl asuser "$U" sudo -u "#$U" open "$APP" || true
exit 0
SH
chmod 755 "$W/scripts/preinstall" "$W/scripts/postinstall"
pkgbuild --analyze --root "$W/root" "$W/components.plist" >/dev/null
for i in 0 1 2 3 4; do (plutil -replace "$i.BundleIsRelocatable" -bool NO "$W/components.plist") 2>/dev/null || true; done
pkgbuild --root "$W/root" --component-plist "$W/components.plist" --scripts "$W/scripts" \
  --identifier com.revivedisplay.app.pkg --version "$VER" --install-location / "$W/component.pkg" >/dev/null
cat > "$W/distribution.xml" <<XML
<?xml version="1.0" encoding="utf-8"?>
<installer-gui-script minSpecVersion="2">
  <title>Revive Display App $VER</title>
  <options customize="never" require-scripts="false" hostArchitectures="arm64,x86_64"/>
  <domains enable_localSystem="true"/>
  <os-version min="12.3"/>
  <choices-outline><line choice="default"/></choices-outline>
  <choice id="default" title="Revive Display"><pkg-ref id="com.revivedisplay.app.pkg"/></choice>
  <pkg-ref id="com.revivedisplay.app.pkg" version="$VER">component.pkg</pkg-ref>
</installer-gui-script>
XML
PKG="$W/dmg/Install Revive Display App.pkg"; mkdir -p "$W/dmg"
productbuild --distribution "$W/distribution.xml" --package-path "$W" --sign "$PKGSIGN" --timestamp "$PKG" >/dev/null
pkgutil --check-signature "$PKG" | grep -q "Developer ID Installer" && echo "   package signed"

notarize() {
  [ "${NOTARIZE:-1}" = 1 ] || { echo "   notarization skipped"; return; }
  xcrun notarytool submit "$1" --keychain-profile "${REVIVE_NOTARY_PROFILE:?set REVIVE_NOTARY_PROFILE to your notarytool keychain profile}" --wait > "$W/notary.log" 2>&1 || true
  grep -q "status: Accepted" "$W/notary.log" || { cat "$W/notary.log"; echo "notarization failed"; exit 1; }
  xcrun stapler staple "$1" >/dev/null && echo "   notarized + stapled: $(basename "$1")"
}
echo "== 4/5 notarize the package"
notarize "$PKG"

echo "== uninstaller (uninstall/: removes everything the app added, whatever version is installed)"
UA="$W/dmg/Uninstall Revive Display.app"
osacompile -o "$UA" uninstall/Uninstall.applescript
cp uninstall/uninstall.sh "$UA/Contents/Resources/uninstall.sh"
cp ../../branding/boot-menu/VolumeIcon.icns "$UA/Contents/Resources/applet.icns"
plutil -replace CFBundleIdentifier -string com.revivedisplay.app.uninstall "$UA/Contents/Info.plist"
codesign --force --options runtime --timestamp --sign "$APPSIGN" "$UA"

echo "== 5/5 disk image"
DMG="$OUT/Revive Display App $VER.dmg"; rm -f "$DMG"
hdiutil create -volname "Revive Display App $VER" -srcfolder "$W/dmg" -fs HFS+ -format UDZO -ov "$DMG" >/dev/null
codesign --force --timestamp --sign "$APPSIGN" "$DMG"
notarize "$DMG"
echo "built: $DMG"
