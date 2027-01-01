#!/bin/bash
# Builds "Revive Display.app" (menu bar app, universal: Apple Silicon + Intel), signs it with the Developer ID,
# notarizes and staples it, and installs it in /Applications. Its log: ~/Library/Logs/Revive Display.log
#   ./build-app.sh             build + sign + notarize + install
#   NOTARIZE=0 ./build-app.sh  without notarization (quick local test)
#   INSTALL=0 ./build-app.sh   build only, leave /Applications alone
set -euo pipefail
cd "$(dirname "$0")"
VER=${VERSION:-0.31}
SIGN="${REVIVE_SIGN_APP:?set REVIVE_SIGN_APP to your Developer ID Application identity}"
ID=com.revivedisplay.app
OUT=build/app
# BRIDGE=1: the update for 0.59 and older, which only accept an app with their own ID: this same version under that ID, with
# the finished installer inside (Handover.swift). Run build-pkg.sh first. Goes to out/bridge.
if [ "${BRIDGE:-0}" = 1 ]; then
  ID=com.wolfcare.wolfdisplay; OUT=out/bridge
  PKG="$(cd ../.. && pwd)/_tmp/mac-pkg/dmg/Install Revive Display App.pkg"
  [ -f "$PKG" ] && xcrun stapler validate "$PKG" >/dev/null 2>&1 || [ "${NOTARIZE:-1}" = 0 ] || { echo "run build-pkg.sh first"; exit 1; }
  pkgutil --expand "$PKG" ../../_tmp/bridge-check; grep -q "version=\"$VER\"" ../../_tmp/bridge-check/Distribution || { rm -rf ../../_tmp/bridge-check; echo "the package isn't $VER"; exit 1; }
  rm -rf ../../_tmp/bridge-check
fi
APP="$OUT/Revive Display.app"
rm -rf "$OUT"; mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

echo "== build (universal)"
BIN=.build/apple/Products/Release/revive-display
rm -f "$BIN"      # a failed build must never pack the program of the last good one under the new number
swift build -c release --arch arm64 --arch x86_64 2>&1 | grep -E "error|Build complete" || true
[ -x "$BIN" ] || { echo "build failed"; exit 1; }
cp "$BIN" "$APP/Contents/MacOS/Revive Display"
cp ../../branding/boot-menu/VolumeIcon.icns "$APP/Contents/Resources/AppIcon.icns"
# Languages: one Localization/<lang>.lproj per language (English master made by make-strings.py)
../make-strings.py Sources/revive-display Localization "Revive Display" >/dev/null
cp -R Localization/*.lproj "$APP/Contents/Resources/"
LANGS=$(cd Localization && for d in *.lproj; do printf '<string>%s</string>' "${d%.lproj}"; done)
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleName</key><string>Revive Display</string>
  <key>CFBundleDisplayName</key><string>Revive Display</string>
  <key>CFBundleIdentifier</key><string>$ID</string>
  <key>CFBundleExecutable</key><string>Revive Display</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$VER</string>
  <key>CFBundleVersion</key><string>$VER</string>
  <key>CFBundleDevelopmentRegion</key><string>en</string>
  <key>CFBundleLocalizations</key><array>$LANGS</array>
  <key>LSMinimumSystemVersion</key><string>12.3</string>
  <key>LSUIElement</key><true/>
  <key>NSHumanReadableCopyright</key><string>Revive Display. Designed and built by Mike Wolf in Berlin.</string>
  <key>NSSystemExtensionUsageDescription</key><string>Adds the iMac's camera as a camera on this Mac.</string>
  <key>NSLocalNetworkUsageDescription</key><string>Revive Display finds your Revive Display iMac on the network, Thunderbolt or Wi-Fi, to use it as a display.</string>
  <key>NSBonjourServices</key><array>
    <string>_revivedisplay._tcp</string><string>_revivecontrol._tcp</string><string>_reviveinput._tcp</string>
    <string>_revivecamera._tcp</string><string>_revivewake._udp</string><string>_smb._tcp</string>
    <string>_revivedisplays._tcp</string><string>_revivecontrols._tcp</string>
    <string>_wolfdisplay._tcp</string><string>_wolfcontrol._tcp</string><string>_wolfinput._tcp</string>
  </array>
</dict></plist>
PLIST
if [ "${BRIDGE:-0}" = 1 ]; then
  cp "$PKG" "$APP/Contents/Resources/install.pkg"
  # 0.58 leaves its menu open under macOS's password window, and nothing can be typed then. Its button tells the user to
  # close the menu (make-update.sh); this makes the download last long enough to do it. It goes with the hand-over app.
  head -c 120000000 /dev/urandom > "$APP/Contents/Resources/pad"
fi
ENT=""
if [ "${BRIDGE:-0}" != 1 ]; then
  # The iMac's camera: the extension and the profile that allows this app to add it (../revive-camera). Never without it:
  # up to 0.65 the camera was missing from the download and nobody noticed.
  VERSION=$VER ../revive-camera/build.sh
  mkdir -p "$APP/Contents/Library/SystemExtensions"
  ditto ../revive-camera/build/part/com.revivedisplay.app.camera.systemextension "$APP/Contents/Library/SystemExtensions/com.revivedisplay.app.camera.systemextension"
  cp ../revive-camera/build/part/embedded.provisionprofile "$APP/Contents/embedded.provisionprofile"
  ENT=build/app.entitlements
  cat > "$ENT" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>com.apple.application-identifier</key><string>5J73UL97J2.com.revivedisplay.app</string>
  <key>com.apple.developer.team-identifier</key><string>5J73UL97J2</string>
  <key>com.apple.developer.system-extension.install</key><true/>
</dict></plist>
PLIST
fi
echo "== sign"
codesign --force --options runtime --timestamp ${ENT:+--entitlements "$ENT"} --sign "$SIGN" "$APP"
codesign --verify --strict "$APP" && echo "   signature OK"
if [ "${NOTARIZE:-1}" = 1 ]; then
  echo "== notarize"
  ditto -c -k --keepParent "$APP" "$OUT/ReviveDisplay.zip"
  xcrun notarytool submit "$OUT/ReviveDisplay.zip" --keychain-profile "${REVIVE_NOTARY_PROFILE:?set REVIVE_NOTARY_PROFILE to your notarytool keychain profile}" --wait | tee "$OUT/notary.log" | tail -2
  grep -q "status: Accepted" "$OUT/notary.log" || { echo "notarization failed"; exit 1; }
  xcrun stapler staple "$APP" >/dev/null && echo "   stapled"
fi
if [ "${INSTALL:-1}" = 0 ]; then echo "built (not installed): $APP"; exit 0; fi
echo "== install"
# Never replace the files of a running app (a hung copy whose files were swapped froze the Mac's screen, 2026-12-15):
# quit it properly, wait, end it only if it doesn't go, then install and start the new one.
RUNNING=0; STANDBY=0
# in standby it must come back in standby: started normally it adds the iMac screen at once (an empty extra screen
# on the Mac when no iMac is there, 2026-12-15)
pgrep -fl "Revive Display.app/Contents/MacOS/Revive Display --standby" >/dev/null && STANDBY=1
if pgrep -fl "Revive Display.app/Contents/MacOS/Revive Display" | grep -v -q -- "--hotkey-helper"; then
  RUNNING=1
  osascript -e 'tell application "Revive Display" to quit' >/dev/null 2>&1 || true
  for _ in $(seq 1 20); do
    pgrep -fl "Revive Display.app/Contents/MacOS/Revive Display" | grep -v -q -- "--hotkey-helper" || break
    sleep 0.5
  done
  pgrep -fl "Revive Display.app/Contents/MacOS/Revive Display" | grep -v -- "--hotkey-helper" | awk '{print $1}' | xargs kill -9 2>/dev/null || true
  echo "   quit the running Revive Display"
fi
rm -rf "/Applications/Revive Display.app"
ditto "$APP" "/Applications/Revive Display.app"
echo "installed: /Applications/Revive Display.app ($VER)"
# the hotkey helper (same executable) picks up the new version
launchctl kickstart -k "gui/$(id -u)/com.revivedisplay.app.hotkey" >/dev/null 2>&1 || true
if [ "$RUNNING" = 1 ] && [ "$STANDBY" = 1 ]; then
  open -g -n "/Applications/Revive Display.app" --args --standby && echo "   started the new version (standby)"
elif [ "$RUNNING" = 1 ]; then
  open -a "/Applications/Revive Display.app" && echo "   started the new version"
fi
