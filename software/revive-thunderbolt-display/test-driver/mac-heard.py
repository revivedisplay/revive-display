#!/usr/bin/env python3
# mac-heard.py <mac address of the Mac's network port>: read only. Logs, one line each, every packet the iMac's network port
# sees from that Mac (time, kind), to learn what the Mac sends when it wakes: the "Mac is awake" signal for tb-display.
import socket, struct, sys, time
me = bytes.fromhex(sys.argv[1].replace(':', ''))
s = socket.socket(socket.AF_PACKET, socket.SOCK_RAW, socket.htons(3))
def kind(f):
    et = struct.unpack('!H', f[12:14])[0]; p = f[14:]
    if et == 0x0806: return 'ARP op %d' % struct.unpack('!H', p[6:8])[0]
    if et == 0x0800:
        pr = p[9]; o = (p[0] & 15) * 4; dst = socket.inet_ntoa(p[16:20])
        if pr in (6, 17):
            sp, dp = struct.unpack('!HH', p[o:o + 4])
            return '%s %d->%d%s' % ('TCP' if pr == 6 else 'UDP', sp, dp, ' mDNS' if dp == 5353 else ' to me' if dst == sys.argv[2] else '')
        return 'IPv4 proto %d' % pr
    if et == 0x86dd:
        nh = p[6]
        if nh == 17: return 'UDP6 ->%d%s' % (struct.unpack('!H', p[42:44])[0], ' mDNS' if p[42:44] == b'\x14\xe9' else '')
        if nh == 58: return 'ICMP6 type %d' % p[40]
        return 'IPv6 next %d' % nh
    return 'ethertype %04x' % et
while True:
    f = s.recv(65535)
    if f[6:12] == me: print('%s.%03d %s' % (time.strftime('%T'), time.time() % 1 * 1000, kind(f)), flush=True)
