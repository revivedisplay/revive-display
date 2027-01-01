#!/bin/sh
# Test of revive-firewall's ruleset text (nft itself is not needed): links are made up.
#   reviveos/test-firewall.sh
here=$(cd "$(dirname "$0")" && pwd); F="$here/overlay/usr/lib/reviveos/revive-firewall"
T="$here/../_tmp/fw.$$"; mkdir -p "$T"; trap 'rm -rf "$T"' EXIT
printf '#!/bin/sh\n[ "$1" = --dev ] && [ "$2" = enp2 ]\n' > "$T/dl"; chmod +x "$T/dl"      # enp2 is direct, enp3 goes to a router
export REVIVE_DIRECT_LINK_BIN="$T/dl" REVIVE_FIREWALL_LINKS="lo wlan0 enp2 enp3 thunderbolt0" REVIVE_FIREWALL_FILE="$T/fw"
fail=0; t() { if eval "$2"; then echo "ok   $1"; else echo "FAIL $1"; fail=1; fi; }
r=$(bash "$F" rules)
t "direct Ethernet is let in"            'echo "$r" | grep -q "iifname { \"enp2\" } accept"'
t "Ethernet to a router is not"          '! echo "$r" | grep -q enp3'
t "Wi-Fi is not"                         '! echo "$r" | grep -q wlan0'
t "Thunderbolt always"                   'echo "$r" | grep -q "iifname \"thunderbolt\*\" accept"'
t "loopback and replies are let in"      'echo "$r" | grep -q "iif lo accept" && echo "$r" | grep -q "established,related accept"'
t "only the input hook (outgoing is open)" 'echo "$r" | grep -q "hook input" && ! echo "$r" | grep -q "hook output"'
t "this version only logs, drops nothing" 'echo "$r" | grep -q "would drop" && ! echo "$r" | grep -qw "drop$"'
t "off by default"                        '[ "$(bash "$F" status)" = off ]'
echo on > "$T/fw"; t "reads the setting"  '[ "$(bash "$F" status)" = on ]'
sed 's/^LOG_ONLY=1/LOG_ONLY=0/' "$F" > "$T/fw2.sh"; r=$(bash "$T/fw2.sh" rules)
t "with LOG_ONLY=0 the last rule drops"   'echo "$r" | grep -qw "drop$"'
exit $fail
