#!/bin/bash
# Tests the remover (scripts/uninstall-reviveos) on simulated iMacs: no real disk, no root. Every situation must end with
# exactly the Revive Display partitions gone and the space back with macOS, or with nothing touched at all.
#   ./test-uninstall.sh [script]        build-installer.sh runs it and stops if anything fails
set -uo pipefail
cd "$(dirname "$0")"; SCRIPT=${1:-scripts/uninstall-reviveos}
W=$(cd ../.. && pwd)/_tmp/uninstall-test; rm -rf "../../_tmp/uninstall-test"; mkdir -p "$W/bin"
cat > "$W/bin/diskutil" <<'PY'
#!/usr/bin/python3
import json, os, plistlib, sys
F=os.environ["SIM"]; S=json.load(open(F)); a=sys.argv[1:]
def save(): json.dump(S,open(F,"w"))
def out(d): sys.stdout.buffer.write(plistlib.dumps(d)); sys.exit(0)
def fail(m): print(m); sys.exit(1)
def find(x):
    for d,D in S["disks"].items():
        for p in D["parts"]:
            if x in (p["id"],p["uuid"]): return d,D,p
    return None
S["log"].append(" ".join(a)); save()
if a[:2]==["info","-plist"]:
    x=a[2]
    if x=="/":
        m=find(S["root"])[2]
        out({"DeviceIdentifier":"disk9s1","APFSPhysicalStores":[{"APFSPhysicalStore":m["id"]}],"APFSContainerReference":"disk9"} if m["content"]=="Apple_APFS" else {"DeviceIdentifier":m["id"],"FilesystemType":"hfs"})
    if x in S["disks"]: out({"DeviceIdentifier":x,"ParentWholeDisk":x,"Internal":S["disks"][x]["internal"],"TotalSize":1,"MediaName":"Sim"})
    r=find(x)
    if not r: fail("Could not find disk: "+x)
    d,D,p=r; o={"DeviceIdentifier":p["id"],"ParentWholeDisk":d,"Content":p["content"],"VolumeName":p["name"],"PartitionMapPartitionOffset":p["offset"],"FilesystemType":"hfs" if p["content"]=="Apple_HFS" else "apfs"}
    out(o)
if a[:2]==["list","-plist"]:
    if a[2]=="external": out({"WholeDisks":[d for d,D in S["disks"].items() if not D["internal"]]})
    out({"AllDisks":[a[2]]+[p["id"] for p in S["disks"][a[2]]["parts"]],"WholeDisks":[a[2]]})
if a[0]=="unmount": sys.exit(0)
if a[:3]==["eraseVolume","free","none"]:
    r=find(a[3])
    if not r: fail("no "+a[3])
    if S.get("busy",0)>0: S["busy"]-=1; save(); fail("Resource busy")
    S["erased"].append(r[2]["uuid"]); r[1]["parts"].remove(r[2]); save(); sys.exit(0)
if a[:2]==["apfs","resizeContainer"] or a[0]=="resizeVolume":
    x=a[2] if a[0]=="apfs" else a[1]; r=find(x)
    if S.get("stop"): fail("simulated: stopped here")
    if not r: fail("no "+x)
    kind="Apple_APFS" if a[0]=="apfs" else "Apple_HFS"
    if r[2]["content"]!=kind: fail("wrong kind")
    S["grown"].append(r[2]["uuid"]); save(); sys.exit(0)
if a[0]=="unmountDisk": sys.exit(0)
if a[0]=="eraseDisk": S["wiped"]=a[4]; save(); sys.exit(0)
fail("sim: "+" ".join(a))
PY
chmod +x "$W/bin/diskutil"
for c in nvram bless launchctl pkill pkgutil sleep; do printf '#!/bin/sh\nexit 1\n' > "$W/bin/$c"; done; printf '#!/bin/sh\nexit 0\n' > "$W/bin/sleep"; chmod +x "$W"/bin/*
bad=0
# run NAME 'python that builds the disks' record(yes|no) expected(erased|grown) [extra arguments]
run() {
    local name=$1 build=$2 rec=$3 want=$4 n id tool; shift 4
    local R="$W/root"; rm -rf "$W/root"; mkdir -p "$R/Library/Application Support/Revive Display" "$R/Library/LaunchAgents" "$R/Applications/Revive Display for iMac.app" "$R/etc" "$R/Users/a/Library/Preferences"
    # what each version online left in macOS (taken from the published installers): old = 0.66, 0.67; new = 0.68 and later;
    # both = an old one whose menu was updated
    local S="$R/Library/Application Support/Revive Display" L="$R/Users/a/Library"
    mkdir -p "$S/backup-1" "$L/Caches" "$L/HTTPStorages" "$L/Saved Application State" "$R/Applications/Revive Display for iMac.app/Contents/MacOS" "$R/Library/Logs"
    touch "$S/backup-1/diskutil-list.txt" "$S/backup-1/gpt-show-disk0.txt" "$R/Applications/Revive Display for iMac.app/Contents/MacOS/x" "$R/Library/Logs/Revive Display Installer.log" "$R/Users/a/mine.txt"
    for n in com.wolfcare.wolfos.menu:uninstall-wolfos:old com.revivedisplay.osmenu:uninstall-reviveos:new; do
        [ "${SIDE:-both}" = both ] || [ "${n##*:}" = "$SIDE" ] || continue
        id=${n%%:*}; tool=${n#*:}; tool=${tool%:*}
        touch "$R/Library/LaunchAgents/$id.plist" "$S/$tool" "$L/Preferences/$id.plist" "$L/HTTPStorages/$id.binarycookies"
        mkdir -p "$L/Caches/$id" "$L/HTTPStorages/$id" "$L/Saved Application State/$id.savedState"
    done
    printf 'LABEL=x none hfs\nUUID=1 none msdos rw,noauto # Revive Display start-up files (REVIVE OS)\n' > "$R/etc/fstab"
    [ "$rec" = no ] || printf 'STAMP=1\nTARGET=internal\nDISK=disk0\nSTORE=disk0s2\nKIND=%s\nBOOT_UUID=BOOT\nLINUX_UUID=LINUX\nBACKUP="/Library/Application Support/x"\n' "$rec" > "$R/Library/Application Support/Revive Display/install-record.txt"
    SIM="$W/sim.json" python3 - <<PY
import json,os
def part(i,c,n,u,o): return dict(id=i,content=c,name=n,uuid=u,offset=o)
def ssd(d,first=2,fs="Apple_APFS",boot="REVIVE OS"): return dict(internal=True,parts=[part(d+"s1","EFI","EFI","E",1),part(d+f"s{first}",fs,"mac","MAC",10),part(d+f"s{first+1}","Microsoft Basic Data",boot,"BOOT",20),part(d+f"s{first+2}","Linux Filesystem","","LINUX",30)])
def hdd(d,fs="Apple_HFS",ext=False): return dict(internal=not ext,parts=[part(d+"s1","EFI","EFI","E2",1),part(d+"s2",fs,"data","DATA",10)])
S=dict(root="MAC",erased=[],grown=[],log=[])
$build
json.dump(S,open(os.environ["SIM"],"w"))
PY
    times=1; [ "${TWICE:-0}" = 1 ] && times=2
    for t in $(seq $times); do
        SIM="$W/sim.json" PATH="$W/bin:$PATH" REVIVEOS_TEST_ROOT="$R" bash "$SCRIPT" --status "$W/status" "$@" > "$W/out" 2>&1; rc=$?
        [ "$t" = 1 ] && [ $times = 2 ] && python3 -c "import json;S=json.load(open('$W/sim.json'));S.pop('stop',0);json.dump(S,open('$W/sim.json','w'))"
    done
    got=$(python3 -c "import json;S=json.load(open('$W/sim.json'));print(','.join(sorted(S['erased']))+'|'+','.join(dict.fromkeys(S['grown']))+('|wiped '+S['wiped'] if 'wiped' in S else ''))")
    # nothing may be left but the user's own file and fstab
    left=$({ find "$W/root" -type f ! -name mine.txt ! -name fstab; find "$W/root" -type d \( -iname '*wolf*' -o -name '*osmenu*' -o -name '*for iMac.app' -o -name 'backup-*' \); } | wc -l | tr -d ' ')
    [ -f "$W/root/Users/a/mine.txt" ] || left="the user's file is gone"
    local ok=1; [ "$got" = "$want" ] || ok=0
    if [ "$want" = "|" ] && [ "${REFUSES:-0}" = 1 ]; then [ $rc != 0 ] || ok=0; else [ $rc = 0 ] && [ "$left" = 0 ] && grep -q "LABEL=x" "$W/root/etc/fstab" && ! grep -q "Revive" "$W/root/etc/fstab" || ok=0; fi
    if [ $ok = 1 ]; then echo "  ok    $name"; else echo "  WRONG $name: got $got (exit $rc, left $left), wanted $want"; grep -E "STOP|no |error" "$W/out" | head -4 | sed 's/^/          /'; bad=1; fi
}
B='BOOT,LINUX|MAC'
run "one disk"                                            'S["disks"]=dict(disk0=ssd("disk0"))' apfs "$B"
run "two disks, numbers swapped since the install"         'S["disks"]=dict(disk0=hdd("disk0"),disk1=ssd("disk1"))' apfs "$B"
run "two disks swapped, the other one is APFS too"         'S["disks"]=dict(disk0=hdd("disk0","Apple_APFS"),disk1=ssd("disk1"))' apfs "$B"
run "three disks"                                         'S["disks"]=dict(disk0=hdd("disk0"),disk1=hdd("disk1",ext=True),disk2=ssd("disk2"))' apfs "$B"
run "macOS on HFS+ (old iMacs)"                           'S["disks"]=dict(disk0=hdd("disk0","Apple_APFS"),disk1=ssd("disk1",fs="Apple_HFS"))' hfs "$B"
run "Windows on the disk, partition numbers out of order"  'd=ssd("disk1",first=2); d["parts"][2]["id"]="disk1s5"; d["parts"][3]["id"]="disk1s6"; d["parts"].append(part("disk1s3","Microsoft Basic Data","BOOTCAMP","WIN",40)); S["disks"]=dict(disk0=hdd("disk0"),disk1=d)' apfs "$B"
run "macOS has a recovery partition in front"             'd=ssd("disk0"); d["parts"].insert(1,part("disk0s9","Apple_APFS_Recovery","","REC",5)); S["disks"]=dict(disk0=d)' apfs "$B"
run "REVIVE OS deleted already (an earlier try stopped)"   'd=ssd("disk1"); d["parts"].pop(2); S["disks"]=dict(disk0=hdd("disk0"),disk1=d)' apfs "LINUX|MAC"
run "both deleted already, space not given back"           'd=ssd("disk1"); d["parts"]=d["parts"][:2]; S["disks"]=dict(disk0=hdd("disk0"),disk1=d)' apfs "|MAC"
TWICE=1 run "stopped before the space came back, tried again" 'S["stop"]=1; S["disks"]=dict(disk0=hdd("disk0"),disk1=ssd("disk1"))' apfs "$B"
run "partition busy at first"                             'S["busy"]=2; S["disks"]=dict(disk0=ssd("disk0"))' apfs "$B"
run "no install record"                                   'S["disks"]=dict(disk0=hdd("disk0"),disk1=ssd("disk1"))' no "$B"
run "no install record, first name of the start partition" 'S["disks"]=dict(disk0=ssd("disk0",boot="WOLFBOOT"))' no "$B"
run "nothing installed, only the menu left"                'S["disks"]=dict(disk0=hdd("disk0","Apple_APFS")); S["root"]="DATA"' no "|"
run "started from another macOS on the hard drive"         'S["disks"]=dict(disk0=hdd("disk0","Apple_APFS"),disk1=ssd("disk1")); S["root"]="DATA"' apfs "$B"
REFUSES=1 run "no macOS partition in front: refuses"       'd=ssd("disk0"); d["parts"].pop(1); S["disks"]=dict(disk0=d,disk1=hdd("disk1","Apple_APFS")); S["root"]="DATA"' apfs "|"
run "someone else's Linux on the disk stays"               'd=hdd("disk0","Apple_APFS"); d["parts"].append(part("disk0s3","Linux Filesystem","","THEIRS",20)); S["disks"]=dict(disk0=d); S["root"]="DATA"' no "|"
X='d=ssd("disk2"); d["internal"]=False; S["disks"]=dict(disk0=hdd("disk0","Apple_APFS"),disk2=d); S["root"]="DATA"'
run "external drive or USB stick, erased"                  "$X" no "||wiped disk2" --erase disk2
REFUSES=1 run "someone's own external drive: refuses"      'S["disks"]=dict(disk0=hdd("disk0","Apple_APFS"),disk2=hdd("disk2",ext=True)); S["root"]="DATA"' no "|" --erase disk2
echo "every version online:"
for v in "0.66 and 0.67:old" "0.68 and later:new" "0.66 / 0.67 with the menu updated to 0.68:both"; do
    export SIDE=${v##*:}; n=${v%:*}
    run "$n, one disk"                         'S["disks"]=dict(disk0=ssd("disk0"))' apfs "$B"
    run "$n, two disks swapped"                'S["disks"]=dict(disk0=hdd("disk0"),disk1=ssd("disk1"))' apfs "$B"
    run "$n, HFS+"                             'S["disks"]=dict(disk0=ssd("disk0",fs="Apple_HFS"))' hfs "$B"
    run "$n, an earlier removal stopped"       'd=ssd("disk1"); d["parts"]=d["parts"][:2]; S["disks"]=dict(disk0=hdd("disk0"),disk1=d)' apfs "|MAC"
done
# updated through the app: the partitions keep their IDs, only the menu in macOS is still the old one
SIDE=old run "0.66 updated to 0.68 by the app, two disks swapped" 'd=ssd("disk1"); d["parts"][3]["name"]="reviveos"; S["disks"]=dict(disk0=hdd("disk0"),disk1=d)' apfs "$B"
rm -rf "../../_tmp/uninstall-test"
[ $bad = 0 ] && echo "ALL OK" || { echo "FAILED"; exit 1; }
