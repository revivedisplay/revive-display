#!/bin/bash
# build.sh [out dir]: builds "Revive Wake.app" (Developer ID signed, hardened runtime) from revive-wake.swift
set -euo pipefail
cd "$(dirname "$0")"; OUT="${1:-build}"; A="$OUT/Revive Wake.app"
rm -rf "$A"; mkdir -p "$A/Contents/MacOS"
swiftc -O -target arm64-apple-macos12.0 -o "$OUT/rw-arm64" revive-wake.swift
swiftc -O -target x86_64-apple-macos12.0 -o "$OUT/rw-x86_64" revive-wake.swift
lipo -create -output "$A/Contents/MacOS/revive-wake" "$OUT/rw-arm64" "$OUT/rw-x86_64"; rm "$OUT/rw-arm64" "$OUT/rw-x86_64"
cat > "$A/Contents/Info.plist" <<P
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleIdentifier</key><string>com.wolfcare.revive-wake</string>
  <key>CFBundleName</key><string>Revive Wake</string>
  <key>CFBundleExecutable</key><string>revive-wake</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>0.1</string><key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>12.0</string>
  <key>LSUIElement</key><true/>
  <key>NSLocalNetworkUsageDescription</key><string>Revive Display tells your iMac display when this Mac wakes up, so the picture comes back at once.</string>
</dict></plist>
P
codesign --force --options runtime --timestamp --sign "${REVIVE_SIGN_APP:?set REVIVE_SIGN_APP to your Developer ID Application identity}" "$A"
codesign --verify --strict "$A" && echo "built: $A"
