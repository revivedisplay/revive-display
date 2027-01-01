#!/usr/bin/env python3
"""check-release-image.py IMAGE [SKIP_MIB [SIZE_MIB]]

Looks into the system partition (ext4) of a Revive Display image and refuses an image that still has the test access
that Mike's own test sticks have on purpose (security audit 2026-12-15):
  - the test SSH key (root's authorized_keys, the second copy in /etc/ssh, the sshd setting that reads it)
  - SSH switched on
  - the root console that logs in by itself on Ctrl+Alt+F2 (getty / autovt for tty2)
  - the open iperf3 speed-test server

It reads the ext4 structures itself and mounts nothing (macOS cannot mount ext4), writes nothing, and needs only the
python3 that is on every Mac. SKIP_MIB is where the partition starts inside the image (default 0 = a bare root.img;
make-update.sh gives 545 and 3584, the same place it cuts the partition out).

Exit status: 0 = clean release image, 1 = test access found (listed), 2 = the image could not be read (counts as refused).
"""
import struct
import sys
import posixpath

EXT4_MAGIC = 0xEF53
EXTENTS_FL = 0x80000
INLINE_DATA_FL = 0x10000000
INCOMPAT_64BIT = 0x80
INCOMPAT_INLINE_DATA = 0x8000
S_IFMT, S_IFDIR, S_IFLNK = 0o170000, 0o040000, 0o120000


class Unreadable(Exception):
    pass


class Ext4:
    def __init__(self, path, skip_bytes=0):
        self.f = open(path, "rb")
        self.skip = skip_bytes
        sb = self.read(1024, 1024)
        if struct.unpack_from("<H", sb, 0x38)[0] != EXT4_MAGIC:
            raise Unreadable("no ext4 file system at that place in the image")
        self.first_data_block = struct.unpack_from("<I", sb, 0x14)[0]
        self.bs = 1024 << struct.unpack_from("<I", sb, 0x18)[0]
        self.inodes_per_group = struct.unpack_from("<I", sb, 0x28)[0]
        rev = struct.unpack_from("<I", sb, 0x4C)[0]
        self.inode_size = struct.unpack_from("<H", sb, 0x58)[0] if rev >= 1 else 128
        incompat = struct.unpack_from("<I", sb, 0x60)[0]
        if incompat & INCOMPAT_INLINE_DATA:
            raise Unreadable("this ext4 has inline data, which this check does not read")
        self.desc_size = 32
        if incompat & INCOMPAT_64BIT:
            self.desc_size = struct.unpack_from("<H", sb, 0xFE)[0] or 64
        if self.bs > 65536 or self.inodes_per_group == 0 or self.inode_size < 128:
            raise Unreadable("the ext4 super block makes no sense")

    def read(self, off, n):
        self.f.seek(self.skip + off)
        b = self.f.read(n)
        if len(b) != n:
            raise Unreadable("the image is shorter than its file system says")
        return b

    def block(self, n):
        return self.read(n * self.bs, self.bs)

    def inode(self, ino):
        if ino < 1:
            raise Unreadable("bad inode number")
        g, idx = divmod(ino - 1, self.inodes_per_group)
        gd = self.read((self.first_data_block + 1) * self.bs + g * self.desc_size, self.desc_size)
        table = struct.unpack_from("<I", gd, 0x08)[0]
        if self.desc_size >= 64:
            table |= struct.unpack_from("<I", gd, 0x28)[0] << 32
        raw = self.read(table * self.bs + idx * self.inode_size, 128)
        mode = struct.unpack_from("<H", raw, 0)[0]
        size = struct.unpack_from("<I", raw, 4)[0] | (struct.unpack_from("<I", raw, 0x6C)[0] << 32)
        flags = struct.unpack_from("<I", raw, 0x20)[0]
        return {"mode": mode, "size": size, "flags": flags, "iblock": raw[0x28:0x28 + 60]}

    def extents(self, node):
        magic, entries, _max, depth = struct.unpack_from("<HHHH", node, 0)
        if magic != 0xF30A:
            raise Unreadable("bad extent tree")
        out = []
        for i in range(entries):
            e = node[12 + 12 * i: 24 + 12 * i]
            if depth == 0:
                lblk, ln, hi, lo = struct.unpack("<IHHI", e)
                if ln > 32768:      # not written yet: reads as zeros
                    continue
                out.append((lblk, ln, (hi << 32) | lo))
            else:
                _lblk, lo, hi, _ = struct.unpack("<IIHH", e)
                out += self.extents(self.block((hi << 32) | lo))
        return out

    def data(self, ino):
        """The whole content of a directory, symlink or small file (these are tiny here)."""
        i = self.inode(ino)
        if i["size"] == 0:
            return b""
        if i["size"] > 64 * 1024 * 1024:
            raise Unreadable("an entry of the image is far bigger than expected")
        if i["flags"] & INLINE_DATA_FL:
            raise Unreadable("inline data is not read")
        if not i["flags"] & EXTENTS_FL:
            if (i["mode"] & S_IFMT) == S_IFLNK and i["size"] < 60:      # a short link is kept in the inode itself
                return i["iblock"][:i["size"]]
            raise Unreadable("a block-mapped file; this check reads extents only")
        buf = bytearray(i["size"])
        for lblk, ln, pblk in self.extents(i["iblock"]):
            start = lblk * self.bs
            if start >= i["size"]:
                continue
            chunk = self.read(pblk * self.bs, ln * self.bs)
            chunk = chunk[:i["size"] - start]
            buf[start:start + len(chunk)] = chunk
        return bytes(buf)

    def entries(self, dir_ino):
        d = self.data(dir_ino)
        for base in range(0, len(d), self.bs):
            off = base
            end = min(base + self.bs, len(d))
            while off + 8 <= end:
                ino, rec_len, name_len, _ftype = struct.unpack_from("<IHBB", d, off)
                if rec_len < 8 or rec_len % 4 or off + rec_len > end:
                    break          # a damaged block (or the checksum tail): nothing more in it
                if ino != 0 and name_len:
                    yield d[off + 8: off + 8 + name_len].decode("utf-8", "replace"), ino
                off += rec_len

    def lookup(self, path, follow_last=False, depth=0):
        """Inode number of an absolute path, or None. Symlinks in the middle are followed; the last one only if asked."""
        if depth > 8:
            raise Unreadable("too many symbolic links")
        parts = [p for p in path.split("/") if p]
        ino = 2
        for n, name in enumerate(parts):
            node = self.inode(ino)
            if (node["mode"] & S_IFMT) != S_IFDIR:
                return None
            child = None
            for en, ei in self.entries(ino):
                if en == name:
                    child = ei
                    break
            if child is None:
                return None
            cn = self.inode(child)
            last = n == len(parts) - 1
            if (cn["mode"] & S_IFMT) == S_IFLNK and (follow_last or not last):
                target = self.data(child).decode("utf-8", "replace")
                here = "/" + "/".join(parts[:n])
                full = target if target.startswith("/") else here + "/" + target
                rest = "/".join(parts[n + 1:])
                return self.lookup(posixpath.normpath(full + ("/" + rest if rest else "")), follow_last, depth + 1)
            ino = child
        return ino


# What a release image must not have. (path, what it is). The same list as inside.sh's release branch removes.
FORBIDDEN = [
    ("/root/.ssh/authorized_keys", "the test SSH key (root's authorized_keys)"),
    ("/root/.ssh/authorized_keys2", "an SSH key for root (authorized_keys2)"),
    ("/etc/ssh/revive-test-keys", "the test SSH key (second copy in /etc/ssh)"),
    ("/etc/ssh/sshd_config.d/10-revive-test.conf", "the sshd setting for the test key"),
    ("/etc/systemd/system/getty@tty2.service.d", "root logs in by itself on Ctrl+Alt+F2 (getty@tty2)"),
    ("/etc/systemd/system/autovt@tty2.service.d", "root logs in by itself on Ctrl+Alt+F2 (autovt@tty2)"),
    ("/etc/systemd/system/multi-user.target.wants/ssh.service", "SSH is switched on (ssh.service)"),
    ("/etc/systemd/system/sockets.target.wants/ssh.socket", "SSH is switched on (ssh.socket)"),
    ("/etc/systemd/system/multi-user.target.wants/revive-iperf.service", "the open iperf3 speed-test server"),
]


def check(path, skip_mib=0):
    fs = Ext4(path, skip_mib * 1024 * 1024)
    found = []
    for p, why in FORBIDDEN:
        if fs.lookup(p) is not None:
            found.append("%s  (%s)" % (why, p))
    return found


def main(argv):
    if len(argv) < 2 or len(argv) > 4:
        sys.stderr.write(__doc__)
        return 2
    skip = int(argv[2]) if len(argv) > 2 else 0
    try:
        found = check(argv[1], skip)
    except (Unreadable, OSError, struct.error, ValueError) as e:
        sys.stderr.write("check-release-image: can't read %s: %s\n" % (argv[1], e))
        return 2
    if found:
        sys.stderr.write("check-release-image: %s is a test image, not a release image:\n" % argv[1])
        for f in found:
            sys.stderr.write("  - %s\n" % f)
        return 1
    print("check-release-image: no test access in %s" % argv[1])
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
