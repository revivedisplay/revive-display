#!/bin/bash
# Test of the second check of the update image (audit fix: revive-update hashes root.img again right before it writes
# the first file). revive-image-verify is run for real; revive-update itself needs root, a loop mount and the real
# system, so its place in the order of steps is checked by reading it. Runs on a Mac or Linux with sh and python3.
#   reviveos/test-update-recheck.sh
here=$(cd "$(dirname "$0")" && pwd); O="$here/overlay"
V="$O/usr/lib/reviveos/revive-image-verify"; U="$O/usr/local/sbin/revive-update"; C="$O/usr/lib/reviveos/revive-control"
T="$here/../_tmp/recheck.$$"; mkdir -p "$T/bin"; trap 'rm -rf "$T"' EXIT
fail=0
ok() { if [ "$1" = 0 ]; then echo "ok   $2"; else echo "FAIL $2"; fail=1; fi; }
is() { if [ "$1" = "$2" ]; then echo "ok   $3"; else echo "FAIL $3 (exit $1, wanted $2)"; fail=1; fi; }
# sha256sum as on the iMac, if this Mac has only shasum
command -v sha256sum >/dev/null 2>&1 || { printf '#!/bin/sh\nexec shasum -a 256 "$@"\n' > "$T/bin/sha256sum"; chmod +x "$T/bin/sha256sum"; }
PATH="$T/bin:$PATH"
v() { sh "$V" "$@" >/dev/null 2>&1; }

python3 -c 'import os; open("'"$T"'/root.img","wb").write(os.urandom(5000000))'
cp "$T/root.img" "$T/original.img"
H=$(sha256sum "$T/root.img" | cut -c1-64)
v "$T/root.img" "$H";                       is $? 0 "the image the caller checked passes the second check"
v "$T/root.img" "$(echo "$H" | tr a-f A-F)"; is $? 0 "   (the hash in capitals too)"

# a swap between the first check and the write: the same first check passes, the second does not
v "$T/root.img" "$H";                       is $? 0 "first check (when the image arrived): passes"
printf '\377' | dd of="$T/root.img" bs=1 seek=2500000 conv=notrunc 2>/dev/null     # one byte changed in place
v "$T/root.img" "$H";                       is $? 1 "one byte changed afterwards: the second check refuses"
cp "$T/original.img" "$T/root.img"; v "$T/root.img" "$H"; is $? 0 "   (and the untouched image passes again)"
python3 -c 'import os; open("'"$T"'/other.img","wb").write(os.urandom(5000000))'
mv "$T/other.img" "$T/root.img";            v "$T/root.img" "$H"; is $? 1 "another image of the same size swapped in: refused"
head -c 4000000 "$T/original.img" > "$T/root.img"; v "$T/root.img" "$H"; is $? 1 "an image cut short: refused"
rm -f "$T/root.img";                        v "$T/root.img" "$H"; is $? 1 "an image that is gone: refused"
cp "$T/original.img" "$T/root.img"
v "$T/root.img" "";                         is $? 2 "no hash given: refused"
v "$T/root.img" "12345";                    is $? 2 "a hash that is not a SHA-256: refused"
v "$T/root.img" "$(printf 'z%.0s' $(seq 64))"; is $? 2 "64 characters that are not hex: refused"
v "";                                       is $? 2 "no file given: refused"

# revive-update: where the second check sits (read from the script)
n() { grep -n -- "$1" "$U" | head -1 | cut -d: -f1; }
backup=$(n 'mv "$BK.new" "$BK"'); lists=$(n '> "$L/old"'); verify=$(n 'revive-image-verify'); total=$(n 'echo "total'); extract=$(n 'tar -C "$M" --numeric-owner')
[ -n "$backup" ] && [ -n "$lists" ] && [ -n "$verify" ] && [ -n "$total" ] && [ -n "$extract" ] && [ "$backup" -lt "$verify" ] && [ "$lists" -lt "$verify" ] && [ "$verify" -lt "$extract" ]
ok $? "revive-update checks again after the saving of the running system and before the first file is written (lines $backup, $lists, $verify, $extract)"
sed -n "$((verify - 1)),$((verify + 1))p" "$U" | grep -q 'if \[ -n "$WANT_SHA" \]\|die "the update image changed'; ok $? "   and a failed check ends the update (die), with nothing installed"
grep -q 'WANT_SHA=${2:-}' "$U";             ok $? "   and the hash is the optional second argument (callers without it work as before)"
grep -q 'revive-update "$d/root.img" "$sha"' "$C"; ok $? "revive-control hands the checked hash on to revive-update"
# the new system is written into / only by the extraction (tar ... -xpf -): that line comes after the second check
w=$(grep -n -- "-xpf -\$" "$U" | head -1 | cut -d: -f1)
[ -n "$w" ] && [ "$verify" -lt "$w" ];      ok $? "no write of the new system comes before it (the extraction is line $w)"
exit $fail
