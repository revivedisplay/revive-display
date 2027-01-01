#!/bin/bash
# Builds "Revive Display Setup <version>.exe" on this Mac (no Windows needed to build): the Windows installer.
# It installs into Program Files: Revive Display.exe (self-contained: no .NET to install on the PC), ffmpeg.exe
# (screen capture + hardware H.264; FFmpeg, LGPL build from github.com/BtbN/FFmpeg-Builds), READ ME FIRST.txt and
# the FFmpeg licence; adds the Start menu entry, the firewall rule and the Settings ▸ Apps entry (with Uninstall).
# Needs the .NET 8 SDK in <project>/.tools/dotnet (kept inside the project, not system-wide):
#   bash .tools/dotnet-install.sh --channel 8.0 --install-dir .tools/dotnet --no-path
# NuGet packages and .NET's own files also stay inside .tools/.
set -euo pipefail
cd "$(dirname "$0")"
ROOT=$(cd ../.. && pwd)
T="$ROOT/.tools"
export DOTNET_ROOT="$T/dotnet" DOTNET_CLI_HOME="$T/dotnet-home" NUGET_PACKAGES="$T/nuget" DOTNET_CLI_TELEMETRY_OPTOUT=1 DOTNET_NOLOGO=1
DOTNET="$T/dotnet/dotnet"
[ -x "$DOTNET" ] || { echo "missing $DOTNET (see the top of this script)"; exit 1; }
VER=$(sed -n 's:.*<Version>\(.*\)</Version>.*:\1:p' ReviveDisplay.csproj)
W="$ROOT/_tmp/win-build"
OUT=out
rm -rf "$W"; mkdir -p "$W/pkg" "$OUT"

echo "== 1/4 app"
"$DOTNET" publish ReviveDisplay.csproj -c Release -o "$W/publish" 2>&1 | grep -E "error|warn|->" || true
[ -f "$W/publish/Revive Display.exe" ] || { echo "build failed"; exit 1; }
cp "$W/publish/Revive Display.exe" "$W/pkg/"

echo "== 2/4 ffmpeg (LGPL)"
FF="$T/ffmpeg-win64-lgpl"
if [ ! -f "$FF/bin/ffmpeg.exe" ]; then
  curl -fsSL -o "$W/ff.zip" https://github.com/BtbN/FFmpeg-Builds/releases/download/latest/ffmpeg-n8.1-latest-win64-lgpl-8.1.zip
  mkdir -p "$W/ff" && unzip -q "$W/ff.zip" -d "$W/ff"
  rm -rf "$FF" && mv "$W/ff/"ffmpeg-* "$FF"
fi
cp "$FF/bin/ffmpeg.exe" "$W/pkg/"
cp "$FF/LICENSE.txt" "$W/pkg/FFmpeg licence (LGPL).txt"

echo "== 2b virtual screen driver (Virtual Display Driver, MIT, signed by the SignPath Foundation)"
VDD_TAG=26.12.3
VDD="$T/vdd-$VDD_TAG"
if [ ! -f "$VDD/MttVDD.inf" ]; then
  mkdir -p "$W/vdd" && curl -fsSL -o "$W/vdd/vdd.zip" "https://github.com/VirtualDrivers/Virtual-Display-Driver/releases/download/$VDD_TAG/VirtualDisplayDriver-x64.Driver.Only.zip"
  unzip -q -o "$W/vdd/vdd.zip" -d "$W/vdd/x"
  rm -rf "$VDD" && mkdir -p "$VDD" && cp "$W/vdd/x/"MttVDD.inf "$W/vdd/x/"MttVDD.dll "$W/vdd/x/"MttVDD.cat "$VDD/"
fi
mkdir -p "$W/pkg/Display" && cp "$VDD/"MttVDD.* "$W/pkg/Display/"
curl -fsSL -o "$W/pkg/Display/LICENSE (Virtual Display Driver).txt" "https://raw.githubusercontent.com/VirtualDrivers/Virtual-Display-Driver/$VDD_TAG/LICENSE" || \
  curl -fsSL -o "$W/pkg/Display/LICENSE (Virtual Display Driver).txt" "https://raw.githubusercontent.com/VirtualDrivers/Virtual-Display-Driver/master/LICENSE"

echo "== 3/4 READ ME"
cat > "$W/pkg/READ ME FIRST.txt" <<TXT
Revive Display for Windows $VER
Designed and built by Mike Wolf in Berlin.

Uses an Intel iMac with Revive Display as this PC's display: the picture, this PC's sound on the iMac's
speakers, and the iMac's keyboard and mouse working this PC.

1. Connect the PC and the iMac: an Ethernet cable, the same Wi-Fi, or a Thunderbolt / USB4 cable.
2. Start the iMac with Revive Display, wait for Ready.
3. Press Win+Alt+F1 (or click the Revive Display icon next to the clock and choose Connect Now).

To remove it: Settings > Apps > Revive Display > Uninstall.
The iMac is a screen of its own for Windows (2560 x 1440, shown sharp on the iMac's 5K panel), there only while
it is connected: Settings > System > Display arranges it. The free Virtual Display Driver makes it (MIT licence,
github.com/VirtualDrivers/Virtual-Display-Driver); Uninstall removes it too.
Not yet: the iMac's camera and microphones on the PC.
Free, never sold: https://revivedisplay.com    Bugs and questions: info@revivedisplay.com
FFmpeg is used under the LGPL 2.1 (FFmpeg licence (LGPL).txt); its source: https://ffmpeg.org
TXT

echo "== 4/4 installer"
( cd "$W/pkg" && zip -q -r "../payload.zip" . )
"$DOTNET" publish setup/ReviveDisplaySetup.csproj -c Release -p:Version=$VER -p:PayloadZip="$W/payload.zip" -o "$W/setup" 2>&1 | grep -E "error|warn|->" || true
[ -f "$W/setup/Revive Display Setup.exe" ] || { echo "installer build failed"; exit 1; }
SETUP="$OUT/Revive Display Setup $VER.exe"
rm -f "$OUT"/Revive\ Display\ for\ Windows\ *.zip "$OUT"/Revive\ Display\ Setup\ *.exe
cp "$W/setup/Revive Display Setup.exe" "$SETUP"
ls -la "$SETUP"
