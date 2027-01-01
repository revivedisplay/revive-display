-- Uninstall Revive Display: in the Mac installer's disk image. Runs uninstall.sh (in this app's Resources), which
-- removes everything the Mac app added, whatever version is installed. Built by build-pkg.sh.
-- A progress window shows each step (Mike, 2026-12-18: with nothing on screen nobody knows if anything happens).
set s to quoted form of (POSIX path of (path to resource "uninstall.sh"))
set t to "Uninstall Revive Display"
display dialog "Remove Revive Display from this Mac?" & return & return & "The app, its sound driver, its camera, its login items, its settings, the saved iMac passwords and its log are removed. Nothing else is touched." & return & return & "You'll be asked for your Mac's password." buttons {"Cancel", "Uninstall"} default button "Uninstall" cancel button "Cancel" with title t with icon caution

set progress total steps to 4
set progress description to "Removing Revive Display…"

set progress additional description to "Quitting Revive Display and ejecting the iMac's drives…"
set progress completed steps to 0
do shell script "/bin/bash " & s & " quit"

set progress additional description to "Removing the camera…"
set progress completed steps to 1
do shell script "/bin/bash " & s & " camera"

set progress additional description to "Removing login items, settings, saved passwords and the log…"
set progress completed steps to 2
do shell script "/bin/bash " & s & " clean"

set progress additional description to "Removing the app and the sound driver (asks for your Mac's password)…"
set progress completed steps to 3
try
	do shell script "/bin/bash " & s & " admin" with prompt "Uninstall Revive Display wants to remove the app and its sound driver." with administrator privileges
on error number -128
	set progress completed steps to 4
	display dialog "Revive Display is partly removed. The app and its sound driver are still there. Open Uninstall Revive Display again and type your Mac's password." buttons {"OK"} default button "OK" with title t with icon caution
	return
end try

set progress additional description to "Done."
set progress completed steps to 4
display dialog "Revive Display is removed from this Mac. Everything it added is cleaned up." buttons {"OK"} default button "OK" with title t
