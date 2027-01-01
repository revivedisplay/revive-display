#!/bin/sh
# Offline test of the encryption (docs/plan-encryption.md). Needs only this Mac: no iMac, no network, no Keychain.
#   reviveos/test-tls.sh            the checks
#   BENCH=1 reviveos/test-tls.sh    also the latency and speed measurement on loopback
# 1. the files are in place and agree with each other (units, Bonjour, image setup, plain ports untouched)
# 2. the iMac's own front program (revive-tls, Python) serves a fake service on loopback, and the Mac's own code
#    (software/revive-display ReviveStream, Network.framework) talks to it:
#      encrypted works and nothing readable is on the wire, the iMac's key is remembered, a changed key is refused,
#      an older iMac (plain only) works with the notice, an iMac that was encrypted is never taken plain,
#      an older app on the plain port still works, strangers on the encrypted port get nothing.
# Keys, saved keys and logs go to _tmp/tls-test in this folder and are removed at the end.
cd "$(dirname "$0")/.." || exit 1
ROOT=$(pwd)
O=reviveos/overlay
fail=0
ok() { echo "  ok    $1"; }
bad() { echo "  FAIL  $1"; fail=$((fail + 1)); }
check() { if eval "$2"; then ok "$1"; else bad "$1"; fi; }

echo "== files"
for f in reviveos/test-tls.sh $O/usr/lib/reviveos/revive-tls-keys $O/usr/lib/reviveos/revive-announce \
         $O/usr/local/sbin/revive-name $O/usr/lib/reviveos/revive-cable-busy $O/usr/lib/reviveos/revive-macs \
         $O/usr/lib/reviveos/revive-idle-sleep $O/usr/lib/reviveos/revive-control $O/usr/lib/reviveos/setup-image.sh; do
    check "sh -n $f" "sh -n $f 2>/dev/null"
done
PYCHECK='import ast, sys; ast.parse(open(sys.argv[1]).read())'
for f in $O/usr/lib/reviveos/revive-tls reviveos/test-tls/fake-service.py reviveos/test-tls/tap.py; do
    check "$f is valid Python" "python3 -c '$PYCHECK' $f"
done
check "revive-tls and revive-tls-keys are executable" "[ -x $O/usr/lib/reviveos/revive-tls ] && [ -x $O/usr/lib/reviveos/revive-tls-keys ]"

echo "== units"
S=$O/etc/systemd/system
for pair in "revive-display-rx:47810:47811" "revive-input:47830:47831" "revive-control:47840:47841"; do
    n=${pair%%:*}; r=${pair#*:}; plain=${r%%:*}; tls=${r#*:}
    check "$n: the plain socket still listens on $plain and its service does not use revive-tls" \
        "grep -q '^ListenStream=$plain\$' $S/$n.socket && ! grep -q revive-tls $S/$n.socket $S/$n@.service"
    check "$n-tls: the encrypted socket listens on $tls, Accept=yes, same limits as the plain one" \
        "grep -q '^ListenStream=$tls\$' $S/$n-tls.socket && grep -q '^Accept=yes' $S/$n-tls.socket && \
         [ \"\$(grep '^MaxConnections=' $S/$n.socket)\" = \"\$(grep '^MaxConnections=' $S/$n-tls.socket)\" ] && \
         [ \"\$(grep '^KeepAlive' $S/$n.socket | sort)\" = \"\$(grep '^KeepAlive' $S/$n-tls.socket | sort)\" ]"
    check "$n-tls: the service starts revive-tls and the same program as the plain one" \
        "grep -q '^ExecStart=/usr/lib/reviveos/revive-tls ' $S/$n-tls@.service"
    # every ExecStartPre of the plain service is a --pre / --pre-ignore of the encrypted one (the order is kept)
    plainpre=$(sed -n 's/^ExecStartPre=-\{0,1\}//p' $S/$n@.service | sed 's/\$\$/$/g')
    tlspre=$(grep '^ExecStart=' $S/$n-tls@.service | grep -o -- '--pre\(-ignore\)\{0,1\} "[^"]*"' | sed 's/^--pre\(-ignore\)\{0,1\} "//; s/"$//; s/\$\$/$/g')
    check "$n-tls: the checks before the service are the plain unit's ExecStartPre lines, in the same order" \
        "[ \"\$plainpre\" = \"\$tlspre\" ]"
    check "$n-tls: needs the key that revive-tls-keys makes" "grep -q 'revive-tls-keys.service' $S/$n-tls.socket"
    check "$n-tls: StandardInput=socket and the same user/stdout kind as the plain service" \
        "grep -q '^StandardInput=socket' $S/$n-tls@.service && \
         { [ \"\$(grep '^StandardOutput=' $S/$n@.service)\" = 'StandardOutput=socket' ] && grep -q -- '--child-stdout socket\\|^StandardOutput=socket' $S/$n-tls@.service || \
           { [ \"\$(grep '^StandardOutput=' $S/$n@.service)\" = 'StandardOutput=journal' ] && grep -q -- '--child-stdout inherit' $S/$n-tls@.service; }; }"
done
check "revive-tls-keys.service has no default dependencies (no ordering cycle with sockets.target)" "grep -q '^DefaultDependencies=no' $S/revive-tls-keys.service"
check "setup-image.sh enables the three encrypted sockets and the key service, and still the plain ones" \
    "for u in revive-tls-keys.service revive-display-rx-tls.socket revive-input-tls.socket revive-control-tls.socket revive-display-rx.socket revive-input.socket revive-control.socket; do grep -q \"[ ]\$u\" $O/usr/lib/reviveos/setup-image.sh || exit 1; done"
check "setup-image.sh makes revive-tls and revive-tls-keys executable" "grep -q '/usr/lib/reviveos/revive-tls /usr/lib/reviveos/revive-tls-keys' $O/usr/lib/reviveos/setup-image.sh || { grep -q 'revive-tls ' $O/usr/lib/reviveos/setup-image.sh && grep -q 'revive-tls-keys' $O/usr/lib/reviveos/setup-image.sh; }"
check "no private key is in the image files, the test files or the Mac sources" "! grep -rIl 'BEGIN [A-Z ]*PRIVATE KEY' $O reviveos/test-tls reviveos/test-tls.sh software/revive-display/Sources | grep -q ."
check "the generated key stays out of git (nothing under /etc/reviveos/tls in the overlay)" "[ ! -e $O/etc/reviveos/tls ]"

echo "== Bonjour"
A=$O/etc/avahi/services
check "the encrypted services have their own file (older apps' copy of the plain file stays as it was)" \
    "[ -f $A/revive-secure.service ] && grep -q '_revivedisplays._tcp' $A/revive-secure.service && grep -q '_revivecontrols._tcp' $A/revive-secure.service && ! grep -q 'revivedisplays' $A/revive-display.service"
check "Bonjour type names are at most 15 letters" "! grep -o '_revive[a-z]*s\\._tcp' $A/revive-secure.service | sed 's/^_//; s/\\._tcp//' | awk 'length(\$0) > 15 { f = 1 } END { exit !f }'"
check "the encrypted ports in Bonjour are 47811 and 47841" "grep -q '<port>47811</port>' $A/revive-secure.service && grep -q '<port>47841</port>' $A/revive-secure.service"
check "revive-name renames the encrypted services too" "grep -q 'revive-secure.service' $O/usr/local/sbin/revive-name"
check "revive-announce puts the iMac's id and Thunderbolt into the encrypted record" "grep -q 'id=' $O/usr/lib/reviveos/revive-announce && grep -q 'revive-secure.service' $O/usr/lib/reviveos/revive-announce"

echo "== the places that look at the plain ports and unit names know the encrypted ones"
check "revive-macs counts both picture ports and both settings ports" "grep -q '47841' $O/usr/lib/reviveos/revive-macs && grep -q '47811' $O/usr/lib/reviveos/revive-macs"
check "revive-cable-busy looks at both" "grep -q '47841' $O/usr/lib/reviveos/revive-cable-busy && grep -q '47811' $O/usr/lib/reviveos/revive-cable-busy"
check "revive-idle-sleep sees an encrypted picture connection" "grep -q 'revive-display-rx\\*@' $O/usr/lib/reviveos/revive-idle-sleep"
check "revive-power stops an encrypted picture connection too" "grep -q 'revive-display-rx\\*@' $O/usr/lib/reviveos/revive-power"
check "revive-control counts encrypted settings connections" "grep -q 'revive-control-tls@' $O/usr/lib/reviveos/revive-control"
check "the Thunderbolt display counts the encrypted picture port as the app" "grep -q \"'47810,47811'\" software/revive-thunderbolt-display/tb-display.py"

echo "== the Mac app"
check "the app's Info.plist may browse the two encrypted Bonjour types (macOS refuses a type that is not listed)" \
    "grep -q '_revivedisplays._tcp' software/revive-display/build-app.sh && grep -q '_revivecontrols._tcp' software/revive-display/build-app.sh"
check "the same two types are the ones the app browses" \
    "grep -q 'secureBonjourType' software/revive-display/Sources/revive-display/IMacBrowser.swift"
check "the Mac app has the same port rule (plain + 1)" "grep -q 'plain + 1' software/revive-display/Sources/ReviveStream/ReviveTLS.swift"

# --- 2. the real thing on loopback
PY=""
for c in "${REVIVE_TEST_PYTHON:-}" python3.14 python3.13 python3.12 python3.11 python3.10 /opt/homebrew/bin/python3.13 /opt/homebrew/bin/python3.12 /opt/homebrew/bin/python3.11 python3; do
    [ -n "$c" ] || continue
    p=$(command -v "$c" 2>/dev/null) || continue
    if [ "$("$p" -c 'import ssl; print(ssl.HAS_TLSv1_3)' 2>/dev/null)" = True ]; then PY=$p; break; fi
done
echo "== the Mac's code against revive-tls on loopback"
if [ -z "$PY" ]; then
    bad "no Python with TLS 1.3 on this Mac (set REVIVE_TEST_PYTHON); the Python of the Command Line Tools has LibreSSL 2.8"
else
    echo "  (Python: $PY, $("$PY" -c 'import ssl; print(ssl.OPENSSL_VERSION)'))"
    W=$ROOT/_tmp/tls-test
    rm -rf "$W"; mkdir -p "$W"
    ( cd software/revive-display && swift build --product revive-tls-selftest 2>&1 | grep -E "error|warning: unre|Compiling|Build" | tail -3 )
    BIN=$(cd software/revive-display && swift build --product revive-tls-selftest --show-bin-path 2>/dev/null)/revive-tls-selftest
    if [ ! -x "$BIN" ]; then bad "the self-test did not build"; else
        "$BIN" --python "$PY" --front "$ROOT/$O/usr/lib/reviveos/revive-tls" --keys "$ROOT/$O/usr/lib/reviveos/revive-tls-keys" \
               --fake "$ROOT/reviveos/test-tls/fake-service.py" --tap "$ROOT/reviveos/test-tls/tap.py" --work "$W" ${BENCH:+--bench}
        [ $? -eq 0 ] || fail=$((fail + 1))
    fi
    left=$(pgrep -f "revive-tls --listen 127.0.0.1|test-tls/fake-service.py|test-tls/tap.py" | wc -l | tr -d ' ')
    check "nothing of the test is left running" "[ \"$left\" = 0 ]"
    rm -rf "$W"
    rmdir "$ROOT/_tmp" 2>/dev/null
fi
echo
if [ $fail -eq 0 ]; then echo "test-tls: all passed"; else echo "test-tls: $fail FAILED"; fi
exit $fail
