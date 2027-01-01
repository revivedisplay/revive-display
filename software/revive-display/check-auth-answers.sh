#!/bin/sh
# Check (reads the source, needs no swift): the apps answer an iMac's password challenge only with the saved password of
# THAT iMac, never with the HMACs of every saved password (security audit 2026-12-15: a fake "iMac" could collect them
# for guessing offline; fixed in the Mac app in 6d8cc92, in the Windows app it never was a list). The Mac app has no test
# target, so this is the test; run it before a release:   software/revive-display/check-auth-answers.sh
here=$(cd "$(dirname "$0")" && pwd); S="$here/Sources/revive-display"; W="$here/../revive-display-windows"
fail=0
ok() { if [ "$1" = 0 ]; then echo "ok   $2"; else echo "FAIL $2"; fail=1; fi; }

# 1. the list of every saved password is used by the uninstall only
u=$(cd "$S" && grep -l 'ReviveKeychain\.all()' *.swift | grep -v '^Password.swift$' | tr '\n' ' ')
[ "$u" = "Uninstall.swift " ]; ok $? "ReviveKeychain.all() is used only by Uninstall.swift (used by: ${u:-nobody})"

# 2. the settings connection: the passwords tried are built from this iMac's own entry and nothing else
blk=$(sed -n '/if candidates == nil {/,/candidates = c$/p' "$S/MenuBar.swift" | grep -v '^ *//')
[ -n "$blk" ] && [ "$(echo "$blk" | grep -c 'c\.append(')" = 1 ] && echo "$blk" | grep -q 'ReviveKeychain\.get(imacName)' \
    && ! echo "$blk" | grep -q -e 'for ' -e '\.all()' -e 'forEach' -e '+= '
ok $? "MenuBar: the passwords tried silently are this iMac's own saved one only"

# 3. every other place that answers a challenge takes the password of the iMac it is talking to (name)
n=$(grep -c 'reviveAuthAnswer(password: pw' "$S/Updates.swift")
g=$(grep -c 'ReviveKeychain\.get(name)' "$S/Updates.swift")
[ "$n" -ge 1 ] && [ "$g" -ge "$n" ] && ! grep -n 'ReviveKeychain\.get(' "$S/Updates.swift" | grep -v 'get(name)' | grep -q .
ok $? "Updates: the $n answers use the saved password of that iMac (get(name)) and no other"
others=$(cd "$S" && grep -l 'reviveAuthAnswer(' *.swift | grep -v -e '^Password.swift$' -e '^MenuBar.swift$' -e '^Updates.swift$' | tr '\n' ' ')
[ -z "$others" ]; ok $? "no other file answers a password challenge (${others:-none})"

# 4. the Windows app asks for the saved password of the iMac it connects to
if [ -d "$W" ]; then
    bad=$(grep -n 'GetPassword(' "$W"/*.cs | grep -v 'GetPassword(string' | grep -v 'GetPassword(settings\.IMacName)')
    [ -z "$bad" ]; ok $? "Windows app: GetPassword is always called with the iMac's own name${bad:+ ($bad)}"
fi
exit $fail
