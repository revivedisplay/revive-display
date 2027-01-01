#!/bin/bash
# Builds the camera part of Revive Display.app, signed with the Developer ID: build/part/com.revivedisplay.app.camera.systemextension
# and build/part/embedded.provisionprofile (what allows Revive Display.app to add a camera). ../revive-display/build-app.sh runs
# this and puts both into the app; notarization happens there, for the whole app. Nothing is installed.
#   VERSION=0.66 ./build.sh
set -euo pipefail
cd "$(dirname "$0")"
export REVIVE_VERSION=$(echo "${VERSION:?VERSION=x.yz}" | tr -d 'a-z')     # macOS wants numbers only (0.66.1b -> 0.66.1)
xcodegen generate >/dev/null
rm -rf build/ReviveCamera.xcarchive build/export build/part
mkdir -p build
xcodebuild -project ReviveCamera.xcodeproj -scheme ReviveCamera -configuration Release -derivedDataPath build/dd \
  -archivePath build/ReviveCamera.xcarchive -allowProvisioningUpdates archive > build/archive.log 2>&1 || { grep -E "error:" build/archive.log; exit 1; }
cat > build/ExportOptions.plist <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>method</key><string>developer-id</string>
  <key>teamID</key><string>5J73UL97J2</string>
  <key>signingStyle</key><string>automatic</string>
</dict></plist>
PLIST
xcodebuild -exportArchive -archivePath build/ReviveCamera.xcarchive -exportPath build/export \
  -exportOptionsPlist build/ExportOptions.plist -allowProvisioningUpdates > build/export.log 2>&1 || { grep -iE "error" build/export.log; exit 1; }
A=$(ls -d build/export/*.app)
mkdir build/part
ditto "$A/Contents/Library/SystemExtensions/com.revivedisplay.app.camera.systemextension" build/part/com.revivedisplay.app.camera.systemextension
cp "$A/Contents/embedded.provisionprofile" build/part/
codesign --verify --strict -R='anchor apple generic and certificate leaf[subject.OU] = "5J73UL97J2"' build/part/*.systemextension
[ "$(lipo -archs build/part/*.systemextension/Contents/MacOS/*)" = "x86_64 arm64" ] || { echo "camera not universal"; exit 1; }
echo "camera part: build/part ($REVIVE_VERSION)"
