#!/bin/bash
# Builds ReviveDisplayCamera.dll on this Mac (no Windows needed): the "Revive Display Camera" virtual webcam for
# Windows 11 (the iMac's FaceTime camera as a camera on the PC). Also builds grab-frame.exe, a test tool that saves
# one picture from the camera.
# Needs llvm-mingw (UCRT) in <project>/.tools/llvm-mingw-*-ucrt-macos-universal (kept inside the project).
# Output: <project>/_tmp/win-build/camera/
set -euo pipefail
cd "$(dirname "$0")"
ROOT=$(cd ../../.. && pwd)
LLVM=$(ls -d "$ROOT"/.tools/llvm-mingw-*-ucrt-macos-universal 2>/dev/null | tail -1)
[ -n "$LLVM" ] || { echo "missing llvm-mingw in $ROOT/.tools"; exit 1; }
CXX="$LLVM/bin/x86_64-w64-mingw32-clang++"
OUT="$ROOT/_tmp/win-build/camera"
mkdir -p "$OUT"

# -static: libc++ and libunwind go into the DLL, so the PC needs nothing but Windows (UCRT is part of Windows 10/11)
FLAGS=(-std=c++17 -O2 -Wall -Wno-unknown-pragmas -Wno-nonportable-include-path -static -municode -D_WIN32_WINNT=0x0A00 -DUNICODE -D_UNICODE)

echo "== ReviveDisplayCamera.dll"
"$CXX" "${FLAGS[@]}" -shared -o "$OUT/ReviveDisplayCamera.dll" dll.cpp source.cpp feed.cpp ReviveDisplayCamera.def \
  -Wl,--kill-at -lmfplat -lmfuuid -lole32 -loleaut32 -lwindowscodecs -lws2_32 -lshell32 -ladvapi32 -luuid -Wl,-s

echo "== grab-frame.exe (test tool)"
"$CXX" "${FLAGS[@]}" -o "$OUT/grab-frame.exe" grab-frame.cpp -lmfplat -lmf -lmfreadwrite -lmfuuid -lole32 -loleaut32 -lwindowscodecs -ld3d11 -luuid -Wl,-s

"$LLVM/bin/llvm-objdump" -p "$OUT/ReviveDisplayCamera.dll" | grep "DLL Name" | sort -u
ls -l "$OUT"
