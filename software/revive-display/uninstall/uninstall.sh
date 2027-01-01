#!/bin/bash
# Revive Display App: removes everything the Mac app put on this Mac, whatever version is installed (Mike, 2026-12-18:
# the first uninstaller asked the installed app to do it, and 0.54 didn't know how). Same list as Uninstall.swift:
#   uninstall.sh user    (or its steps one by one: quit, camera, clean) this user's part, no password: quits the app (it ejects the iMac's drives and switches
#                        clamshell mode off as it quits), removes the camera extension, login items, the ⌘⌥F1 helper,
#                        saved iMac passwords, privacy permissions, caches, settings and log
#   uninstall.sh admin   run as root (one administrator password): the apps, the sound driver, the installer receipt
# Run by "Uninstall Revive Display.app" in the installer's disk image. Nothing else is touched.
APP="/Applications/Revive Display.app"
CAM="/Applications/Revive Display Camera.app"
ASIDE="/Applications/Revive Display (before 0.60).app"      # only there during the switch from 0.59 or older
IDS="com.revivedisplay.app com.revivedisplay.app.camera com.revivedisplay.camera com.revivedisplay.camera.extension"
# 0.59 and older had another ID: found by its ending, in the app itself or in what it left behind
OLD=""
for a in "$APP" "$ASIDE"; do
    b=$(/usr/libexec/PlistBuddy -c "Print CFBundleIdentifier" "$a/Contents/Info.plist" 2>/dev/null)
    case "$b" in *.wolfdisplay) OLD=$b ;; esac
done
for f in "$HOME"/Library/Preferences/*.wolfdisplay.plist "$HOME"/Library/LaunchAgents/*.wolfdisplay.*.plist; do
    [ -z "$OLD" ] && [ -e "$f" ] && { b=${f##*/}; OLD=${b%%.wolfdisplay*}.wolfdisplay; }
done
[ -n "$OLD" ] && IDS="$IDS $OLD ${OLD%.wolfdisplay}.wolfos.camera ${OLD%.wolfdisplay}.wolfos.camera.extension"

case "$1" in
user)   # all of this user's part at once (the app shows each step: quit, camera, clean)
    bash "$0" quit; bash "$0" camera; bash "$0" clean; exit 0 ;;
quit)
    # quit it properly first: as it quits it ejects the iMac's drives and switches clamshell mode off
    for id in com.revivedisplay.app $OLD; do
        # asked only if there is such an app (macOS would ask where it is)
        for a in "$APP" "$ASIDE"; do
            [ "$(/usr/libexec/PlistBuddy -c "Print CFBundleIdentifier" "$a/Contents/Info.plist" 2>/dev/null)" = $id ] &&
                osascript -e "tell application id \"$id\" to quit" >/dev/null 2>&1
        done
    done
    for _ in $(seq 1 30); do pgrep -fl "Contents/MacOS/Revive Display" | grep -v -q -- "--hotkey-helper" || break; sleep 0.5; done
    pkill -9 -f "/Applications/Revive Display.*/Contents/MacOS/Revive Display" 2>/dev/null
    exit 0 ;;
camera)
    # the camera extension can only be removed by its own app: Revive Display (from 0.66 on), before that the camera app
    if [ -d "$APP/Contents/Library/SystemExtensions" ]; then
        "$APP/Contents/MacOS/Revive Display" --remove-camera >/dev/null 2>&1 &
        p=$!; for _ in $(seq 1 200); do kill -0 $p 2>/dev/null || break; sleep 0.5; done; kill $p 2>/dev/null
    fi
    if [ -d "$CAM" ]; then
        exe=$(/usr/libexec/PlistBuddy -c "Print CFBundleExecutable" "$CAM/Contents/Info.plist" 2>/dev/null || echo ReviveCamera)
        "$CAM/Contents/MacOS/$exe" --remove >/dev/null 2>&1 &
        p=$!; for _ in $(seq 1 120); do kill -0 $p 2>/dev/null || break; sleep 0.5; done; kill $p 2>/dev/null
    fi
    exit 0 ;;
clean)
    for label in com.revivedisplay.app.hotkey com.revivedisplay.app.login ${OLD:+$OLD.hotkey $OLD.login}; do
        launchctl bootout "gui/$(id -u)/$label" 2>/dev/null
        rm -f "$HOME/Library/LaunchAgents/$label.plist"
    done
    # Open at Login (macOS 13+): goes from the list once the app is deleted
    for s in "Revive Display" "Revive Display typed keys" "Revive Display type-ahead" "Wolf Display"; do
        for _ in $(seq 1 50); do security delete-generic-password -s "$s" >/dev/null 2>&1 || break; done
    done
    for id in $IDS; do
        tccutil reset All "$id" >/dev/null 2>&1
        rm -rf "$HOME/Library/Caches/$id" "$HOME/Library/HTTPStorages/$id" "$HOME/Library/HTTPStorages/$id.binarycookies" \
               "$HOME/Library/Saved Application State/$id.savedState" "$HOME/Library/Application Support/$id" \
               "$HOME/Library/WebKit/$id" "$HOME/Library/Containers/$id"
    done
    for id in com.revivedisplay.app $OLD; do
        defaults delete $id >/dev/null 2>&1; rm -f "$HOME/Library/Preferences/$id.plist"
    done
    rm -f "$HOME/Library/Logs/Revive Display.log"
    exit 0 ;;
admin)
    rm -rf "$APP" "$ASIDE" "$CAM" /Library/Audio/Plug-Ins/HAL/ReviveAudio.driver /Library/Audio/Plug-Ins/HAL/WolfOSAudio.driver
    for p in com.revivedisplay.app.pkg $(pkgutil --pkgs | grep "\.wolfdisplay\.pkg$"); do pkgutil --forget $p >/dev/null 2>&1; done
    killall -9 coreaudiod 2>/dev/null       # the sound driver goes from the list
    exit 0 ;;
*)
    echo "usage: uninstall.sh user|admin"; exit 1 ;;
esac
