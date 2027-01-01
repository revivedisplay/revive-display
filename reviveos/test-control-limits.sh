#!/bin/bash
# Test of the time and size limits on the iMac's settings port (revive-control + revive-readline; audit fix: an idle or
# half-open connection ends, a line has a limit), on any Mac or Linux with bash and python3. Nothing is installed:
# the real revive-control is copied with its absolute paths turned into paths inside <project>/_tmp/, its helpers are
# stand-ins, and a "Mac" talks to it through a pipe that stays open.
#   reviveos/test-control-limits.sh
# (REVIVE_CONTROL_SRC=<an older revive-control> shows that the test catches the old behaviour: its idle checks fail.)
here=$(cd "$(dirname "$0")" && pwd); O="$here/overlay/usr/lib/reviveos"
T="$here/../_tmp/control-limits.$$"; mkdir -p "$T/lib" "$T/sbin" "$T/bin" "$T/run" "$T/var" "$T/etc"
trap 'jobs -p | xargs kill 2>/dev/null; rm -rf "$T"' EXIT
fail=0
ok() { if [ "$1" = 0 ]; then echo "ok   $2"; else echo "FAIL $2"; fail=1; fi; }

# --- 1. next_line on its own: the same cmd and arg as the old  read -r cmd arg
cp "$O/revive-readline" "$T/lib/"
parity() {   # <text>: old read and next_line must give the same two words
    old=$(printf '%s\n' "$1" | bash -c 'read -r cmd arg; printf "[%s][%s]" "$cmd" "$arg"')
    new=$(printf '%s\n' "$1" | bash -c '. "$1"; authed=1; next_line; printf "[%s][%s]" "$cmd" "$arg"' x "$T/lib/revive-readline")
    [ "$old" = "$new" ]
}
for l in "brightness 50" "  setname   6162  " "get" "" "a b c  d " "wifi 61 6263" "	tab	separated	words" 'back\slash x' "-n -e"; do
    parity "$l"; ok $? "same words as read -r cmd arg for: [$l]"
done
# the system image after an "update" line is not touched (one character at a time)
seq 1 30000 > "$T/payload"
n=$(wc -c < "$T/payload" | tr -d ' ')
got=$( { printf 'update aa bb\n'; cat "$T/payload"; } | bash -c '. "$1"; authed=1; next_line; echo "$cmd $arg" >&2; head -c "$2" | cksum' x "$T/lib/revive-readline" "$n" 2>"$T/err")
[ "$got" = "$(cksum < "$T/payload")" ] && [ "$(cat "$T/err")" = "update aa bb" ]; ok $? "the bytes after an update line arrive whole"

# --- 2. the real revive-control, in a copy that works inside $T
sed "s#/usr/lib/reviveos/#lib/#g; s#/usr/local/sbin/#sbin/#g; s#/usr/local/bin/#bin/#g; s#/run/reviveos#run#g; s#/var/lib/reviveos#var#g; s#/etc/reviveos#etc#g" \
    "${REVIVE_CONTROL_SRC:-$O/revive-control}" > "$T/rc"
stub() { printf '#!/bin/sh\n%s\n' "$2" > "$T/$1"; chmod +x "$T/$1"; }
stub lib/revive-auth 'case "$1" in has-password) [ "${STUB_PW:-0}" = 1 ] ;; nonce) echo n0nce ;; verify) [ "$3" = good ] ;; set) exit 0 ;; esac'
stub lib/revive-pair 'case "$1" in only-paired) exit 1 ;; fingerprint) echo fp ;; esac'
stub lib/revive-cable-busy 'exit 1'
stub lib/revive-model 'echo 1920x1080'
stub lib/revive-netvisible 'echo yes'
stub lib/revive-firewall 'echo off'
stub lib/revive-boot 'echo "auto=off macos=no"'
stub lib/revive-old-names 'exit 0'
stub sbin/revive-name 'echo Test'
stub sbin/revive-setting '[ "$1" = volume ] && echo 50 || echo "camera=on speakers=on mic=on"'
stub sbin/revive-language 'echo en'
chmod +x "$T/rc"

# session <hold seconds> <limits...>: the text in $T/send goes in, the pipe then stays open for <hold> s.
# Sets $took (seconds until revive-control ended) and $byself (1 = it ended while the "Mac" was still connected).
session() {
    hold=$1; shift
    rm -f "$T/in"; mkfifo "$T/in"
    ( cd "$T"; { cat send; sleep "$hold"; } > in ) 2>/dev/null & w=$!
    ( cd "$T"; exec env "$@" bash ./rc < in > o 2> e ) & r=$!
    s=$SECONDS; i=0
    while kill -0 $r 2>/dev/null && [ $i -lt $(( (hold + 3) * 10 )) ]; do sleep 0.1; i=$((i + 1)); done
    took=$((SECONDS - s)); byself=0
    if ! kill -0 $r 2>/dev/null && kill -0 $w 2>/dev/null; then byself=1; fi
    kill $r 2>/dev/null; pkill -P $w 2>/dev/null; kill $w 2>/dev/null; wait $w $r 2>/dev/null
}

# 2a. a normal talk still works, and ends when the Mac closes the connection
printf 'get\nsounddelay 7\nbogus\nbrightness 30\nsetname 6162\n' > "$T/send"
session 0 STUB_PW=0
grep -q '^panel 1920x1080' "$T/o" && grep -q '^password no' "$T/o" && grep -q '^name 54657374' "$T/o"; ok $? "the welcome is sent as before"
grep -q '^brightness 100' "$T/o" && grep -q '^volume 50' "$T/o";                                         ok $? "get is answered"
grep -q '^sounddelay 7' "$T/o" && [ "$(cat "$T/run/sound-delay-ms")" = 7 ];                              ok $? "sounddelay works"
grep -q '^name 54657374' "$T/o";                                                                         ok $? "setname works"
[ "$byself" = 0 ];                                                                                       ok $? "it ends when the Mac hangs up"

# 2b. a Mac that is let in and then says nothing: the connection ends by itself
printf 'get\n' > "$T/send"
session 12 STUB_PW=0 REVIVE_IDLE=2
[ "$byself" = 1 ] && [ "$took" -le 6 ] && grep -q '^brightness 100' "$T/o"; ok $? "idle after the password: ended by itself after ~2 s (took ${took} s)"
# 2c. nothing after the connect, no password set: also ends (the first read is timed too)
: > "$T/send"
session 12 STUB_PW=0 REVIVE_IDLE=2
[ "$byself" = 1 ] && [ "$took" -le 6 ];   ok $? "idle with no password set: ended by itself (took ${took} s)"
# 2d. a password is set and the Mac never answers the challenge
: > "$T/send"
session 12 STUB_PW=1 REVIVE_IDLE_LOGIN=2
[ "$byself" = 1 ] && [ "$took" -le 6 ] && grep -q '^auth n0nce' "$T/o"; ok $? "no answer to the password challenge: ended by itself (took ${took} s)"
# 2e. a half line and then silence
printf 'brightness 4' > "$T/send"
session 12 STUB_PW=0 REVIVE_IDLE=2
[ "$byself" = 1 ] && [ "$took" -le 6 ];   ok $? "half a line, then nothing: ended by itself (took ${took} s)"
# 2f. a Mac with the right password is let in; the wrong one is not, and a slow person gets the full time
printf 'auth good\nget\n' > "$T/send"
session 0 STUB_PW=1
grep -q '^auth ok' "$T/o" && grep -q '^brightness 100' "$T/o"; ok $? "the right password still lets the Mac in"
printf 'auth bad\n' > "$T/send"
session 0 STUB_PW=1
grep -q '^auth failed' "$T/o" && ! grep -q '^panel' "$T/o";   ok $? "the wrong password still does not"
# 2g. lines that are too long end the connection (before the password: 8 KB, here shortened to 2000)
python3 -c 'print("x" * 5000)' > "$T/send"
session 12 STUB_PW=1 REVIVE_MAXLINE_LOGIN=2000
[ "$byself" = 1 ] && [ "$took" -le 6 ];   ok $? "a line over the limit before the password: ended by itself"
python3 -c 'print("auth " + "0" * 1500)' > "$T/send"
session 0 STUB_PW=1 REVIVE_MAXLINE_LOGIN=2000
grep -q '^auth failed' "$T/o";            ok $? "a line under the limit before the password is read"
python3 -c 'print("get\n" + "y" * 300000)' > "$T/send"
session 12 STUB_PW=0 REVIVE_MAXLINE=100000
grep -q '^brightness 100' "$T/o" && [ "$byself" = 1 ] && [ "$took" -le 8 ]; ok $? "a line over the limit after the password: ended by itself, the lines before it were answered"
# 2h. the real longest line, a lock screen picture of 450 KB (600 KB in base64), goes through with the real limits
python3 - "$T" <<'PY'
import base64, os, sys
t = sys.argv[1]; raw = os.urandom(450000)
open(t + "/jpg", "wb").write(raw)
open(t + "/send", "w").write("lockimg idle " + base64.b64encode(raw).decode() + "\nget\n")
PY
session 0 STUB_PW=0
cmp -s "$T/jpg" "$T/var/lockscreen/idle.jpg";                 ok $? "a 600 KB lockimg line arrives whole (the longest real one)"
grep -q '^brightness 100' "$T/o";                              ok $? "and the connection goes on after it"
exit $fail
