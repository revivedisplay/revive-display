#!/usr/bin/env python3
# Reference decoder in Python, slow and simple (USB4 spec 2.0, 10.5.1): the C decoder (sst.c) is checked against it.
#   python3 sst_ref.py <kept picture file> <out.rgb> [lanes]   writes every whole frame (RGB, 3 bytes a pixel) one after another
#   python3 sst_ref.py <kept picture file> <out.png> [lanes] <frame number>   one frame as PNG (keep PNGs out of git: they show the Mac's screen)
# The kept file (debugfs "picture", runs/*/run-*-picture.bin): per packet the ring descriptor word (little endian; length bits 11:0,
# PDF bits 15:12), then the payload, padded to 4 bytes.
import struct, sys, zlib

def packets(path):
    b = open(path, 'rb').read(); i = 0
    while i + 4 <= len(b):
        w, = struct.unpack_from('<I', b, i); l = w & 0xfff
        yield w >> 12 & 15, b[i + 4:i + 4 + l]; i += 4 + (l + 3 & ~3)

def msa_size(p, lanes):                         # figure 10-32: the 36 bytes are the four logical lanes, spread over the real ones
    lg = [[0] * 9 for _ in range(4)]
    for i in range(36): lg[i % lanes + i // lanes // 9 * lanes][i // lanes % 9] = p[4 + i]
    return lg[2][3] << 8 | lg[2][4], lg[2][5] << 8 | lg[2][6]

def frames(path, lanes=4):
    """(width, height, [rows of bytes]) per whole frame, from the first vertical blank on"""
    cur = None; lane = [bytearray() for _ in range(lanes)]; w = h = 0
    for pdf, p in packets(path):
        if pdf == 1:
            i = 0
            while i + 4 <= len(p):
                hd, = struct.unpack_from('>I', p, i); i += 4
                n = (hd >> 8 & 63 or 64) * lanes; d = p[i:i + n]; i += n + 3 & ~3
                for k in range(lanes): lane[k] += d[k::lanes]
                if hd >> 28 & 1:
                    if cur is not None:
                        row = bytearray(w * 3)
                        for x in range(w): row[x * 3:x * 3 + 3] = lane[x % lanes][x // lanes * 3:x // lanes * 3 + 3]
                        cur.append(bytes(row))
                    lane = [bytearray() for _ in range(lanes)]
        elif pdf == 2 and p[4] & 1:
            if cur: yield w, h, cur
            cur = []
        elif pdf == 3:
            w, h = msa_size(p, lanes)

def png(path, w, h, rgb):
    raw = b''.join(b'\0' + rgb[y * w * 3:(y + 1) * w * 3] for y in range(h))
    c = lambda t, d: struct.pack('>I', len(d)) + t + d + struct.pack('>I', zlib.crc32(t + d) & 0xffffffff)
    open(path, 'wb').write(b'\x89PNG\r\n\x1a\n' + c(b'IHDR', struct.pack('>IIBBBBB', w, h, 8, 2, 0, 0, 0)) + c(b'IDAT', zlib.compress(raw, 6)) + c(b'IEND', b''))

if __name__ == '__main__':
    src, dst = sys.argv[1], sys.argv[2]; lanes = int(sys.argv[3]) if len(sys.argv) > 3 else 4
    if dst.endswith('.png'):
        want = int(sys.argv[4])
        for n, (w, h, rows) in enumerate(frames(src, lanes)):
            if n == want: png(dst, w, h, b''.join(rows)); print('frame %d: %d x %d' % (n, w, h)); break
    else:
        n = 0
        with open(dst, 'wb') as o:
            for w, h, rows in frames(src, lanes):
                assert len(rows) == h, (n, len(rows), h)
                o.write(b''.join(rows)); n += 1
        print('%d frames, %d x %d' % (n, w, h))
