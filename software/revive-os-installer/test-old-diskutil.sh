#!/bin/bash
# Tests how scripts/install-reviveos makes its two partitions next to macOS, on disk images (no real disk, no root):
#   new way  macOS 11 and later: shrink + REVIVE OS, then "diskutil addPartition"
#   old way  Catalina and older, which have no addPartition (REVIVEOS_OLD_DISKUTIL=1 turns it on here)
# each with macOS on APFS and on HFS+. It runs the script's own lines (cut out of it below), then the script's own undo.
# Every case must end with REVIVE OS (FAT32, about 512 MB) + the Revive Display partition (Linux type, no helper
# partition left), and after the undo with the disk exactly as it was.
#   ./test-old-diskutil.sh [script]
# This proves the commands on the macOS it runs on. Catalina itself has to be tried on a Catalina Mac.
set -uo pipefail
cd "$(dirname "$0")"; SCRIPT=$PWD/${1:-scripts/install-reviveos}
W=$(cd ../.. && pwd)/_tmp/old-diskutil-test
rm -rf "$W"; mkdir -p "$W"
DEV=""
cleanup() { [ -n "$DEV" ] && hdiutil detach "/dev/$DEV" -force >/dev/null 2>&1; rm -rf "$W"; }
trap cleanup EXIT

# The script's own lines: its helpers, the part that makes the space, the part that finds the partitions, its undo.
{
    awk '/^pl\(\) \{/,/^\}/' "$SCRIPT"
    grep -E '^(ids|uuids|newids)\(\) ' "$SCRIPT"
    awk '/^undo\(\) \{/,/^\}/' "$SCRIPT"
    echo 'makespace() {'
    awk '/^    RESIZED=1$/,/^    NEWIDS=\$\(newids\)$/' "$SCRIPT"
    awk '/^for id in \$NEWIDS; do$/,/^if \[ -n "\$NEWBOOT" \]/' "$SCRIPT"
    echo '}'
} > "$W/lines.sh"
for f in 'pl() {' 'newids() ' 'undo() {' 'RESIZED=1' 'diskutil addPartition' 'REVIVEOS_OLD_DISKUTIL' 'Apple_Boot) NEWBOOT'; do
    grep -qF "$f" "$W/lines.sh" || { echo "FAILED: the script changed, this test no longer finds \"$f\" in it"; exit 1; }
done

FAILS=0
layout() { diskutil list "/dev/$DEV" | sed -n '2,$p'; }
one() {     # one <apfs|hfs> <new|old>
    local kind=$1 way=$2 out store before
    echo "== macOS on $kind, the $way way"
    rm -f "$W"/mac.sparseimage
    if [ "$kind" = apfs ]; then hdiutil create -size 40g -type SPARSE -fs APFS -layout GPTSPUD -volname DummyMac "$W/mac" >/dev/null
    else hdiutil create -size 40g -type SPARSE -fs HFS+J -layout GPTSPUD -volname DummyMac "$W/mac" >/dev/null; fi
    out=$(hdiutil attach -nobrowse "$W/mac.sparseimage") || { echo "FAILED: no disk image"; FAILS=$((FAILS + 1)); return; }
    DEV=$(echo "$out" | awk '/GUID_partition_scheme/{print $1}'); DEV=${DEV#/dev/}
    store=$(echo "$out" | awk '/Apple_APFS|Apple_HFS/{print $1; exit}'); store=${store#/dev/}
    # never anything but our own image
    if ! diskutil info "/dev/$DEV" 2>/dev/null | grep -q "Protocol: *Disk Image" || [ -z "$store" ]; then
        echo "FAILED: $DEV is not the test image"; FAILS=$((FAILS + 1)); DEV=""; return
    fi
    before=$(layout)
    (
        set -euo pipefail
        LINUX_TYPE=0FC63DAF-8483-4772-8E79-3D69D8477DE4
        TARGET=internal; KIND=$kind; DISK=$DEV; STORE=$store; STATUS=/dev/null; PAY=""; CHECK=1; TR=""; APPS=/nonexistent; AGENTS=/nonexistent
        BOOTID=""; LINUXID=""; NEWBOOT=""; RESIZED=0; DONE=0; APPDONE=0; ASKN=""
        die() { echo "STOP: $*"; exit 1; }
        [ "$way" = old ] && export REVIVEOS_OLD_DISKUTIL=1
        # shellcheck disable=SC1091
        . "$W/lines.sh"
        SIZE=$(diskutil info -plist "$STORE" | pl TotalSize)
        NEWSIZE=$(( SIZE - 15 * 1000000000 ))
        BEFORE=$(uuids | cut -d" " -f1)
        makespace > "$W/make.log" 2>&1 || { echo "FAILED: making the partitions stopped:"; tail -5 "$W/make.log"; exit 1; }
        if [ "$way" = old ]; then grep -q "the older way" "$W/make.log" || { echo "FAILED: the old way was not taken"; exit 1; }
        else grep -q "the older way" "$W/make.log" && { echo "FAILED: the old way was taken"; exit 1; }; fi
        [ -n "$BOOTID" ] && [ -n "$LINUXID" ] || { echo "FAILED: REVIVE OS ($BOOTID) or the Revive Display partition ($LINUXID) missing"; exit 1; }
        B=$(diskutil info -plist "$BOOTID"); L=$(diskutil info -plist "$LINUXID")
        [ "$(echo "$B" | pl VolumeName)" = "REVIVE OS" ] || { echo "FAILED: $BOOTID is not named REVIVE OS"; exit 1; }
        [ "$(echo "$B" | pl FilesystemType)" = msdos ] || { echo "FAILED: REVIVE OS is $(echo "$B" | pl FilesystemType), not FAT32"; exit 1; }
        bs=$(echo "$B" | pl TotalSize); ls=$(echo "$L" | pl TotalSize)
        [ "$bs" -ge 500000000 ] && [ "$bs" -le 540000000 ] || { echo "FAILED: REVIVE OS has $bs bytes"; exit 1; }
        [ "$ls" -ge 14000000000 ] || { echo "FAILED: the Revive Display partition has only $ls bytes"; exit 1; }
        case "$(echo "$L" | pl Content)" in "$LINUX_TYPE"|"Linux Filesystem") ;; *) echo "FAILED: $LINUXID has the type $(echo "$L" | pl Content)"; exit 1 ;; esac
        if diskutil list "$DISK" | grep -q Apple_Boot; then echo "FAILED: a helper partition is left"; exit 1; fi
        [ "$(echo "$B" | pl PartitionMapPartitionOffset)" -lt "$(echo "$L" | pl PartitionMapPartitionOffset)" ] || { echo "FAILED: REVIVE OS is not in front of the Revive Display partition"; exit 1; }
        echo "   made: $BOOTID REVIVE OS $((bs / 1000000)) MB, $LINUXID Revive Display $((ls / 1000000)) MB"
        # the script's own undo (as after a failure later in the install)
        RESIZED=1
        ( false; undo ) > "$W/undo.log" 2>&1
        grep -q "undo finished" "$W/undo.log" || { echo "FAILED: the undo did not finish:"; tail -5 "$W/undo.log"; exit 1; }
    ) || FAILS=$((FAILS + 1))
    if [ "$(layout)" = "$before" ]; then echo "   undo: the disk is as it was"
    else echo "FAILED: after the undo the disk is not as it was:"; layout; FAILS=$((FAILS + 1)); fi
    hdiutil detach "/dev/$DEV" -force >/dev/null 2>&1; DEV=""
}
one apfs new
one apfs old
one hfs new
one hfs old
if [ "$FAILS" = 0 ]; then echo "ALL OK (4 cases)"; else echo "$FAILS FAILED"; exit 1; fi
