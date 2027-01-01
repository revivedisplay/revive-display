#!/bin/sh
# Test of revive-pair (the iMac's trusted-computer list and key proof), runs on any machine with sh, python3 and OpenSSL
# 1.1.1+ (X25519). Nothing is installed or written outside a temporary folder inside this repo (_tmp/).
#   reviveos/test-pairing.sh
here=$(cd "$(dirname "$0")" && pwd)
T="$here/../_tmp/pairing-test.$$"; mkdir -p "$T"; trap 'rm -rf "$T"' EXIT
export REVIVE_PAIR_DIR="$T/paired" REVIVE_PAIR_ONLY="$T/only-paired" REVIVE_PAIR_WINDOW="$T/window"
P="$here/overlay/usr/lib/reviveos/revive-pair"
fail=0
ok() { if [ "$1" = 0 ]; then echo "ok   $2"; else echo "FAIL $2"; fail=1; fi; }
no() { if [ "$1" != 0 ]; then echo "ok   $2"; else echo "FAIL $2"; fail=1; fi; }
hex() { od -An -tx1 | tr -d ' \n'; }
h2b() { python3 -c 'import sys; sys.stdout.buffer.write(bytes.fromhex(sys.argv[1]))' "$1"; }
pubof() { openssl pkey -in "$1" -pubout -outform DER | tail -c 32 | hex; }
# what a Mac does (TypeAhead.swift's key; Mac app: ReviveIdentity.answer)
mac_answer() {   # <mac private pem> <E hex>  -> "<M hex> <hmac hex>"
    m=$(pubof "$1"); { h2b 302a300506032b656e032100"$2"; } > "$T/e.der"
    k=$(openssl pkeyutl -derive -inkey "$1" -peerkey "$T/e.der" -peerform DER | hex)
    echo "$m $( { printf revive-pair-v1; h2b "$2"; h2b "$m"; } | openssl dgst -sha256 -mac HMAC -macopt hexkey:"$k" -r | cut -d' ' -f1)"
}
for n in a b c; do openssl genpkey -algorithm X25519 -out "$T/mac$n.pem" 2>/dev/null; done
A=$(pubof "$T/maca.pem"); B=$(pubof "$T/macb.pem"); C=$(pubof "$T/macc.pem")
name() { printf %s "$1" | hex; }

"$P" only-paired; no $? "off by default"
"$P" set-only on >/dev/null 2>&1; no $? "cannot switch on with nobody paired"
fa=$("$P" add "$A" "$(name "MacBook")"); ok $? "pair Mac A ($fa)"
fb=$("$P" add "$B" "$(name "Mac mini")"); ok $? "pair Mac B ($fb)"
[ "$(fp=$("$P" list | wc -l | tr -d ' '); echo $fp)" = 2 ]; ok $? "list has two"
"$P" is-trusted "$A"; ok $? "A trusted"
"$P" is-trusted "$C"; no $? "C not trusted"
"$P" set-only on >/dev/null; ok $? "switch on"
"$P" only-paired; ok $? "only paired is on"

proof() {   # <pem>: a full challenge and answer
    E=$("$P" challenge "$T/eph.pem"); set -- $(mac_answer "$1" "$E"); "$P" verify "$T/eph.pem" "$1" "$2"
}
proof "$T/maca.pem"; ok $? "A proves its key"
proof "$T/macb.pem"; ok $? "B proves its key"
proof "$T/macc.pem"; no $? "C (not paired) is refused"
# a Mac that knows A's public key but not its private key
E=$("$P" challenge "$T/eph.pem"); set -- $(mac_answer "$T/macc.pem" "$E")
"$P" verify "$T/eph.pem" "$A" "$2"; no $? "C using A's public key is refused"
# an answer cannot be used a second time (the challenge is gone after one try)
E=$("$P" challenge "$T/eph.pem"); r=$(mac_answer "$T/maca.pem" "$E"); set -- $r
"$P" verify "$T/eph.pem" "$1" "$2"; "$P" verify "$T/eph.pem" "$1" "$2"; no $? "an answer works once"
"$P" may-add 192.0.2.9 >/dev/null 2>&1; no $? "no direct cable and no window: adding refused"
"$P" window 60 >/dev/null; "$P" may-add 192.0.2.9; ok $? "pairing window open: adding allowed"
echo 1 > "$T/window"; "$P" may-add 192.0.2.9 >/dev/null 2>&1; no $? "pairing window runs out"
"$P" remove "$fa"; "$P" is-trusted "$A"; no $? "unpair A"
"$P" only-paired; ok $? "still on with B left"
"$P" remove "$fb"; "$P" only-paired; no $? "unpairing the last one switches it off (no lock-out)"
"$P" add "$A" "$(name x)" >/dev/null; "$P" set-only on >/dev/null; "$P" recover >/dev/null
"$P" only-paired; no $? "recover: switched off"; "$P" is-trusted "$A"; ok $? "recover keeps the list"
"$P" set-only on >/dev/null; "$P" recover-all >/dev/null
"$P" only-paired; no $? "recover-all: off"; [ -z "$("$P" list)" ]; ok $? "recover-all empties the list"
exit $fail
