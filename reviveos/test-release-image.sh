#!/bin/sh
# Test of check-release-image.py and of make-update.sh's refusal (audit fix: no update from an image that has the test
# SSH key, SSH on, or the root console on tty2). Runs on a Mac or Linux with sh and python3; no Docker, no mounting.
# It builds tiny fake ext4 images (a writer for just what the check reads) with and without the test access, puts the
# file system at the same place a real image has it (545 MiB in) and a bare one, and checks refuse / accept.
# The fake images are made by this script only; the real images are checked the same way:
#   REVIVE_REAL_RELEASE=out/revive-display-0.72.img REVIVE_REAL_TEST=out/revive-os-0.72.4b.img reviveos/test-release-image.sh
# Nothing is written outside <project>/_tmp/.
#   reviveos/test-release-image.sh
here=$(cd "$(dirname "$0")" && pwd)
T="$here/../_tmp/release-image-test.$$"; mkdir -p "$T"; trap 'rm -rf "$T"' EXIT
C="$here/check-release-image.py"
fail=0
ok() { if [ "$1" = 0 ]; then echo "ok   $2"; else echo "FAIL $2"; fail=1; fi; }
is() { if [ "$1" = "$2" ]; then echo "ok   $3"; else echo "FAIL $3 (exit $1, wanted $2)"; fail=1; fi; }

cat > "$T/mkext4.py" <<'PY'
# mkext4.py OUT SKIP_MIB path=text | path/ | L:path|target ...   (1 KiB blocks, one group, extents: what a real mkfs.ext4 -d makes)
import struct, sys
BS, NINODES, ISZ = 1024, 128, 256
ITABLE = 5; ITB = NINODES * ISZ // BS; DATA0 = ITABLE + ITB; TOTAL = 2048
out, skip = sys.argv[1], int(sys.argv[2]) * 1024 * 1024
ents = {}                                  # absolute path -> ("f", bytes) | ("d",) | ("l", target)
for a in sys.argv[3:]:
    if a.endswith("/"): ents[a.rstrip("/")] = ("d",)
    elif a.startswith("L:"): p, t = a[2:].split("|", 1); ents[p] = ("l", t)
    else: p, t = a.split("=", 1); ents[p] = ("f", t.encode())
for p in list(ents):                       # parents
    d = p.rsplit("/", 1)[0]
    while d:
        ents.setdefault(d, ("d",)); d = d.rsplit("/", 1)[0]
ents["/"] = ("d",)
ino = {"/": 2}
for n, p in enumerate(sorted(x for x in ents if x != "/")): ino[p] = 11 + n
assert max(ino.values()) < NINODES
nxt = DATA0; blocks = {}                   # path -> (first block, count)
for p in sorted(ents):
    k = ents[p]
    if k[0] == "d": blocks[p] = (nxt, 1); nxt += 1
    elif k[0] == "f" and k[1]: n = (len(k[1]) + BS - 1) // BS; blocks[p] = (nxt, n); nxt += n
assert nxt < TOTAL
img = {}                                   # offset -> bytes
def put(off, b): img[off] = b
def children(d):
    pre = d.rstrip("/") + "/"
    return [(p[len(pre):], ino[p], {"d": 2, "f": 1, "l": 7}[ents[p][0]]) for p in sorted(ents) if p != "/" and p.startswith(pre) and "/" not in p[len(pre):]]
def dirblock(d, parent):
    items = [(".", ino[d], 2), ("..", ino[parent], 2)] + children(d)
    recs = [[i, (8 + len(n.encode()) + 3) & ~3, n.encode(), t] for n, i, t in items]
    recs[-1][1] = BS - sum(r[1] for r in recs[:-1])
    return b"".join(struct.pack("<IHBB", i, rl, len(n), t) + n + b"\0" * (rl - 8 - len(n)) for i, rl, n, t in recs)
def inode(mode, size, flags, iblock):
    b = bytearray(ISZ); struct.pack_into("<H", b, 0, mode); struct.pack_into("<I", b, 4, size); struct.pack_into("<H", b, 0x1A, 1)
    struct.pack_into("<I", b, 0x20, flags); b[0x28:0x28 + len(iblock)] = iblock; return bytes(b)
def extent(first, n): return struct.pack("<HHHHI", 0xF30A, 1, 4, 0, 0) + struct.pack("<IHHI", 0, n, 0, first)
for p, k in ents.items():
    if k[0] == "d":
        parent = p.rsplit("/", 1)[0] or "/"
        put(blocks[p][0] * BS, dirblock(p, parent if p != "/" else "/"))
        node = inode(0o40755, BS, 0x80000, extent(*blocks[p]))
    elif k[0] == "f":
        if k[1]: put(blocks[p][0] * BS, k[1]); node = inode(0o100644, len(k[1]), 0x80000, extent(*blocks[p]))
        else: node = inode(0o100644, 0, 0, b"")
    else: node = inode(0o120777, len(k[1]), 0, k[1].encode())      # a short link lives in the inode
    put(ITABLE * BS + (ino[p] - 1) * ISZ, node)
sb = bytearray(1024)
struct.pack_into("<IIIII", sb, 0, NINODES, TOTAL, 0, TOTAL - nxt, 0)        # inodes, blocks, reserved, free, free inodes
struct.pack_into("<IIII", sb, 0x14, 1, 0, 0, 8192)                       # first data block 1, 1 KiB blocks, per group
struct.pack_into("<I", sb, 0x28, NINODES); struct.pack_into("<H", sb, 0x38, 0xEF53); struct.pack_into("<I", sb, 0x4C, 1)
struct.pack_into("<H", sb, 0x58, ISZ); struct.pack_into("<I", sb, 0x60, 0x2 | 0x40)   # filetype + extents
put(1024, bytes(sb))
gd = bytearray(32); struct.pack_into("<III", gd, 0, 3, 4, ITABLE); put(2 * BS, bytes(gd))
with open(out, "wb") as f:
    for off, b in sorted(img.items()): f.seek(skip + off); f.write(b)
    f.truncate(skip + TOTAL * BS)
PY
mk() { out=$1; skip=$2; shift 2; python3 -I "$T/mkext4.py" "$out" "$skip" "$@"; }

# What a clean release image has around the places the check looks (and the masked SSH of a release build).
CLEAN="/etc/hostname=iMac /etc/ssh/sshd_config.d/ /etc/ssh/sshd_config=Port-22 /root/.bashrc=x /root/.profile=x
L:/etc/systemd/system/ssh.service|/dev/null L:/etc/systemd/system/revive-iperf.service|/dev/null
L:/etc/systemd/system/sockets.target.wants/revive-control.socket|/etc/systemd/system/revive-control.socket
/etc/systemd/system/revive-control.socket=socket /usr/lib/reviveos/revive-control=x /usr/local/sbin/revive-update=x"
chk() { python3 -I "$C" "$@" > "$T/out" 2>&1; }

# 1. a clean image is accepted, bare and 545 MiB in (where a real image keeps its system partition)
mk "$T/clean.img" 0 $CLEAN;   chk "$T/clean.img";     is $? 0 "clean image (bare partition) is accepted"
mk "$T/clean545.img" 545 $CLEAN; chk "$T/clean545.img" 545 3584; is $? 0 "clean image (partition at 545 MiB) is accepted"
# 2. each piece of test access alone is refused, and named
one() {   # <name> <what it is called in the answer> <entries...>
    n=$1; w=$2; shift 2
    mk "$T/one.img" 545 $CLEAN "$@"; chk "$T/one.img" 545 3584; is $? 1 "refused: $n"
    grep -q "$w" "$T/out"; ok $? "   and it says what: $w"
}
one "root's authorized_keys"        "authorized_keys"        "/root/.ssh/authorized_keys=ssh-ed25519 AAAAFAKEKEY test"
one "authorized_keys2"              "authorized_keys2"       "/root/.ssh/authorized_keys2=ssh-ed25519 AAAAFAKEKEY test"
one "the second key copy in /etc/ssh" "revive-test-keys"     "/etc/ssh/revive-test-keys=ssh-ed25519 AAAAFAKEKEY test"
one "the sshd test setting"         "10-revive-test.conf"    "/etc/ssh/sshd_config.d/10-revive-test.conf=AuthorizedKeysFile .ssh/authorized_keys /etc/ssh/revive-test-keys"
one "root autologin (getty tty2)"   "getty@tty2"             "/etc/systemd/system/getty@tty2.service.d/autologin.conf=ExecStart=-/sbin/agetty --autologin root"
one "root autologin (autovt tty2)"  "autovt@tty2"            "/etc/systemd/system/autovt@tty2.service.d/autologin.conf=ExecStart=-/sbin/agetty --autologin root"
one "SSH switched on (service)"     "ssh.service"            "L:/etc/systemd/system/multi-user.target.wants/ssh.service|/lib/systemd/system/ssh.service"
one "SSH switched on (socket)"      "ssh.socket"             "L:/etc/systemd/system/sockets.target.wants/ssh.socket|/lib/systemd/system/ssh.socket"
one "the iperf3 server"             "iperf3"                 "L:/etc/systemd/system/multi-user.target.wants/revive-iperf.service|/etc/systemd/system/revive-iperf.service"
# 3. a link in the way does not hide it: /root is a link to a folder that has the key
# (the clean list has /root as a folder, so this image is made without it)
mk "$T/link.img" 545 /etc/hostname=iMac "/home/r/.ssh/authorized_keys=ssh-ed25519 AAAAFAKEKEY test" "L:/root|/home/r"
chk "$T/link.img" 545 3584; is $? 1 "refused: the key behind a link (/root is a link)"
# 4. Mike's own test image: everything at once
mk "$T/test.img" 545 $CLEAN "/root/.ssh/authorized_keys=ssh-ed25519 AAAAFAKEKEY test" "/etc/ssh/revive-test-keys=ssh-ed25519 AAAAFAKEKEY test" \
   "/etc/ssh/sshd_config.d/10-revive-test.conf=x" "/etc/systemd/system/getty@tty2.service.d/autologin.conf=x" \
   "/etc/systemd/system/autovt@tty2.service.d/autologin.conf=x" "L:/etc/systemd/system/multi-user.target.wants/ssh.service|/lib/systemd/system/ssh.service"
chk "$T/test.img" 545 3584; is $? 1 "refused: a test image (all of it)"
[ "$(grep -c '^  - ' "$T/out")" = 6 ]; ok $? "   and all six are listed"
# 5. an image that can't be read is refused, never accepted
head -c 3000000 /dev/zero > "$T/zero.img"; chk "$T/zero.img" 0; is $? 2 "refused: no file system there"
chk "$T/nothere.img" 0; is $? 2 "refused: no such file"
head -c 1100 "$T/clean.img" > "$T/short.img"; chk "$T/short.img" 0; is $? 2 "refused: cut off image"

# 6. make-update.sh itself (a copy in a work folder, the real steps up to the point where it would cut the system out;
#    dd is a stand-in that only says "got that far", so nothing big is written)
W="$T/work/reviveos"; mkdir -p "$W/out" "$W/keys" "$T/bin"
cp "$here/make-update.sh" "$C" "$W/"
: > "$W/keys/revive-update-private.pem"
printf '#!/bin/sh\necho DD-REACHED\nexit 77\n' > "$T/bin/dd"; chmod +x "$T/bin/dd"
run() { ( cd "$W" && PATH="$T/bin:$PATH" "$@" ./make-update.sh 9.99 ) > "$T/mu" 2>&1; }
cp "$T/test.img" "$W/out/revive-display-9.99.img"
run env;           is $? 1 "make-update.sh refuses a release image that has test access"
grep -q "refused" "$T/mu" && ! grep -q DD-REACHED "$T/mu"; ok $? "   before anything is cut out of it"
cp "$T/test.img" "$W/out/revive-os-9.99.img"
run env TEST=1;    is $? 77 "make-update.sh TEST=1 (Mike's test image) is not checked"
cp "$T/clean545.img" "$W/out/revive-display-9.99.img"
run env;           is $? 77 "make-update.sh goes on with a clean release image"
grep -q "no test access" "$T/mu"; ok $? "   and says it looked"
head -c 3000000 /dev/zero > "$W/out/revive-display-9.99.img"
run env;           is $? 1 "make-update.sh refuses an image it can't read"

# 7. the real images, if they were given
if [ -n "${REVIVE_REAL_RELEASE:-}" ]; then chk "$REVIVE_REAL_RELEASE" 545 3584; is $? 0 "real release image: accepted"; fi
if [ -n "${REVIVE_REAL_TEST:-}" ]; then chk "$REVIVE_REAL_TEST" 545 3584; is $? 1 "real test image: refused"; fi
exit $fail
