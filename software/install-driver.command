#!/bin/bash
# Double-click: installs the Revive Display audio driver on this Mac (the sound device is named after the iMac). Asks for your password.
cd "$(dirname "$0")"
DRIVER=build/mac-driver/ReviveAudio.driver
if [ ! -d "$DRIVER" ]; then
  echo "Driver not built yet: cmake -S . -B build -G Ninja && cmake --build build"; read -r -p "Press Return"; exit 1
fi
echo "Installing the Revive Display audio driver (needs your Mac password)..."
# The HAL folder doesn't exist on a Mac with no audio drivers: without it, "cp -R driver HAL/" copies the driver AS the HAL
# folder (a folder with Contents/ inside and no .driver name: nothing loads it). Remove such a leftover, then create it.
[ -d /Library/Audio/Plug-Ins/HAL/Contents ] && sudo rm -rf /Library/Audio/Plug-Ins/HAL
sudo mkdir -p /Library/Audio/Plug-Ins/HAL
sudo rm -rf /Library/Audio/Plug-Ins/HAL/ReviveAudio.driver
sudo cp -R "$DRIVER" /Library/Audio/Plug-Ins/HAL/ && sudo killall -9 coreaudiod   # -9: also when it hangs
echo
echo "Done. System Settings > Sound: Output and Input list the iMac by its name while it is reachable."
echo "It finds a Revive Display iMac on the same network by itself."
read -r -p "Press Return to close"
