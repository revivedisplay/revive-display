#!/bin/bash
# Double-click: removes the Revive Display audio driver from this Mac. Asks for your password.
echo "Removing the Revive Display audio driver (needs your Mac password)..."
sudo rm -rf /Library/Audio/Plug-Ins/HAL/ReviveAudio.driver && sudo killall coreaudiod
echo "Done."
read -r -p "Press Return to close"
