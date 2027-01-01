#!/usr/bin/env python3
# tb-pin-test: does "screen plugged in" on port 10 (display output) come on while a Mac holds the Thunderbolt chip?
# On a test iMac (Late 2015), as root, next to tb-chip.py. A screen in one Thunderbolt port, the Mac in the other.
#   systemd-run --unit=tb-pin python3 tb-pin-test.py [seconds, default 60]     result: /run/tb-pin.log
# Stock driver off, chip handed to the Mac, port 10 and the graphics chip's screens watched, chip taken back, driver on.
# Only the router's words 1-3 and the cable port's link word are written, never the chip's stored memory. All of it is
# also undone by switching the iMac off.
import glob, os, signal, subprocess, sys, time
from importlib.machinery import SourceFileLoader
sys.dont_write_bytecode = True
HERE = os.path.dirname(os.path.abspath(__file__))
HOPS, PORT, SWITCH = 0, 1, 2
DP, LANE_OFF, BOND = 0x39, 1 << 14, 1 << 15
# which chip: iMac3's (Late 2015) unless set. iMac1 (2017): CHIP=15d38086 HOME_WORD=0602c505 DP_OUT=11 DP_IN='9 10' (STATE-iMac1.md)
CHIP, HOME = int(os.environ.get('CHIP', '156d8086'), 16), int(os.environ.get('HOME_WORD', '00030505'), 16)   # router words 0 and 1 at home
OUT, INS = int(os.environ.get('DP_OUT', 10)), tuple(int(p) for p in os.environ.get('DP_IN', '11 12').replace(',', ' ').split())   # display output, inputs
# LANES_OFF_S: cable lanes off this long at a hand-over and when the chip is taken back. Unset: 1 s and 1.2 s (Thunderbolt 2, iMac3).
# iMac1 (Thunderbolt 3): .005; after 20 ms and more the cable link stays gone until the iMac restarts (2026-12-24, test 2)
LANES_OFF_S = float(os.environ['LANES_OFF_S']) if os.environ.get('LANES_OFF_S') else None
BLOCK = '/run/modprobe.d/tb-pin-test.conf'
h = lambda v: 'no answer' if v is None else '%08x' % v
# ONE_LANE=1 (iMac1, 2026-12-24 23:24 on): the cable link on its first lane alone. That evening the second lane (port 2) stopped
# coming up ("connecting" for ever) from one hand-over on; with it on, the whole link dropped after 1.4 s and started again, every
# 2 s, through restarts of iMac1, and the Mac never listed iMac1. With the second lane's lane-off bit set the first lane holds.
# ONE_LANE=bond: the same, but the first lane still gets the "both lanes as one link" marks. Read when used, not at the start.
def one_lane(): return os.environ.get('ONE_LANE', '')
upstream = lambda w: w >> 8 & 0x3f          # router word 1: the port that leads to whoever owns the chip (5 = our memory port)
depth = lambda w: w >> 20 & 7               # 0 = we own it, 1 and up = a Mac does

class Stop(Exception): pass

class Test:
    def __init__(s, chip, log, sleep=time.sleep, now=time.time):
        s.x, s.log, s.sleep, s.now, s.cap = chip, log, sleep, now, {}
    def router(s): return [s.x.read(SWITCH, 0, i) for i in range(5)]
    def link_word(s, p):
        c = (s.x.read(PORT, p, 1) or 0) & 0xff
        for _ in range(12):
            if not c: break
            v = s.x.read(PORT, p, c)
            if v is None: break
            if v >> 8 & 0xff == 1: return c + 1
            c = v & 0xff
        raise Stop('port %d has no link part' % p)
    def state(s, p):
        v = s.x.read(PORT, p, s.cap[p]); return None if v is None else v >> 26 & 15
    def pin(s):
        v = s.x.read(PORT, OUT, DP + 2); return None if v is None else v >> 6 & 1
    def change(s, p, clear, put):
        for _ in range(20):                                     # one missed read happens (2026-12-22, port 2)
            v = s.x.read(PORT, p, s.cap[p])
            if v is not None: break
            s.sleep(.02)
        if v is None: raise Stop('port %d does not answer' % p)
        s.x.write(PORT, p, s.cap[p], v & ~clear | put); return v          # the word as it was (alive(): the link state)
    def check(s):
        r = s.router()
        if r[0] != CHIP or r[1] != HOME: raise Stop('not the chip or state this test knows: ' + ' '.join(map(h, r)))
        s.cap = {p: s.link_word(p) for p in (1, 2, 3, 4)}
        one = one_lane()
        if one: s.second_off()
        cable = [p for p in (1, 3) if s.state(p) in (2, 3, 4, 5, 6)]
        if len(cable) != 1: raise Stop('needs exactly one Thunderbolt cable to a Mac, found %d' % len(cable))
        s.lanes = (cable[0],) if one else (cable[0], cable[0] + 1)
        if one: s.log('ONE LANE: the second cable lane (port %d) stays off, the link is lane %d alone' % (cable[0] + 1, cable[0]))
        s.log('Mac on cable port %d; port %d pin = %s' % (cable[0], OUT, s.pin()))
    def second_off(s):                                          # ONE_LANE: the second lane of a connector with something on it off, and kept off
        seen = set(); a = s.now()                               # (with a second lane that never comes up, both lanes show "unplugged" for
        while s.now() - a < 2.5:                                # about 0.5 s of every 2 s: so look for 2.5 s)
            for p in (1, 3):
                if any(s.state(q) not in (None, 0, 7) for q in (p, p + 1)): seen.add(p)
            s.sleep(.05)
        for p in seen: s.change(p + 1, 0, LANE_OFF)
        if seen: s.sleep(1.5)
    def bond(s):                                                # both lanes as one link. ONE_LANE=1: left alone (one lane, not bonded)
        if one_lane() == '1': return
        for p in s.lanes: s.change(p, 0x3f0, 2 << 4)
        s.change(s.lanes[0], 0, BOND)
    def let_go(s):
        s.x.write(SWITCH, 0, 1, HOME & ~0x3f00 | s.lanes[0] << 8); s.x.write(SWITCH, 0, 2, 0); s.x.write(SWITCH, 0, 3, 0)
    def hand_over(s, off_s=1):                                  # off_s: seconds with the cable lanes off (the Mac must see the unplug)
        for p in s.lanes: s.change(p, 0, LANE_OFF)
        s.sleep(off_s if LANES_OFF_S is None else LANES_OFF_S)
        for p in s.lanes: s.change(p, LANE_OFF, 0)
        t = s.now()
        while s.state(s.lanes[0]) != 2:
            if s.now() - t > 4: raise Stop('the cable link did not come back')
            s.sleep(.0005)
        s.up_ms = (s.now() - t) * 1000                          # for the log only (iMac1: 3 of 21 hand-overs were not taken)
        s.bond(); s.let_go()
    def watch(s, sec, screens):
        t0, last, resets, held, seen = s.now(), None, 0, 0, False
        tick = t0
        while s.now() - t0 < sec:
            w = s.x.read(SWITCH, 0, 1)
            if w is not None and upstream(w) == 5: s.let_go(); resets += 1
            mac = bool(w is not None and upstream(w) != 5 and depth(w))
            pin = s.pin(); seen |= bool(mac and pin)
            n = s.now(); held += (n - tick) if mac else 0; tick = n
            st = (mac, pin, screens())
            if st != last: s.log('%6.2f s  Mac holds the chip: %s   pin: %s   screens: %s' % (n - t0, 'yes' if mac else 'no', *st[1:])); last = st
            s.sleep(.003)
        s.log('resets %d, held by the Mac for %.0f s, port 10: %s' % (resets, held, ' '.join(h(s.x.read(PORT, OUT, DP + i)) for i in range(6))))
        s.log('RESULT: ' + ('PIN CAME ON' if seen else 'pin stayed 0' if held > 10 else 'NOT VALID, the Mac held the chip too briefly'))
    def take_back(s, word3=0):                                  # word3: router word 3 afterwards; 80000000 = configured by iMac3's driver,
        for p in s.lanes: s.change(p, BOND, LANE_OFF)           # which only then gets answers from its router again (a second hand-over
        s.sleep(1.2 if LANES_OFF_S is None else LANES_OFF_S); w = s.x.read(SWITCH, 0, 1)                # in the same load of the driver, 2026-12-24 14:07); 0 = as before
        if w is None or upstream(w) != 5 or depth(w):
            s.x.write(SWITCH, 0, 3, 0); s.x.write(SWITCH, 0, 1, HOME); s.x.write(SWITCH, 0, 2, 0); s.sleep(.2)
        if word3: s.x.write(SWITCH, 0, 3, word3)                # also when the router went back by itself with the lanes off (word 3 0 then)
        for p in s.lanes: s.change(p, 0x3f0 | LANE_OFF, 1 << 4)
        s.sleep(1.5); r = s.router()
        s.log('chip taken back: ' + ('yes' if r[1] == HOME else 'NO, switch the iMac off and on') + '  ' + ' '.join(map(h, r)))

def screens():
    return ' '.join(f.split('/')[4].split('-', 1)[1] for f in sorted(glob.glob('/sys/class/drm/card*-*/status')) if open(f).read().strip() == 'connected')
def sh(*a): return subprocess.run(a, capture_output=True, text=True, timeout=30)
def drives_open():
    r = sh('smbstatus', '-L')
    if r.returncode: raise Stop('cannot tell whether a drive is open: ' + r.stderr.strip())
    return '.dmg' in r.stdout

def drives_open_on_cable():
    """tb-display.py (Mike, 2026-12-24): only a drive opened over the Thunderbolt cable itself counts. That connection is
    cut when the cable becomes a display cable; a drive opened over Wi-Fi or Ethernet is not touched by it (the MacBook
    Air's app opened "Disks" over the network by itself and kept the Thunderbolt picture off). When it cannot be told
    which way a drive is open: True, as before."""
    r = sh('smbstatus', '-L')
    if r.returncode: raise Stop('cannot tell whether a drive is open: ' + r.stderr.strip())
    pids = {l.split()[0] for l in r.stdout.split('\n') if '.dmg' in l and l.split() and l.split()[0].isdigit()}
    if not pids: return '.dmg' in r.stdout
    b = sh('smbstatus', '-b')
    if b.returncode: return True
    seen = set()
    for l in b.stdout.split('\n'):
        c = l.split()
        if not c or c[0] not in pids: continue
        seen.add(c[0]); a = [x for x in c if x.startswith('(ipv')]
        if not a: return True
        a = a[0].strip('()').split(':', 1)[1].rsplit(':', 1)[0]     # ipv6:fe80::1%thunderbolt0:50000 -> fe80::1%thunderbolt0
        if '%' in a:
            if 'thunderbolt' in a: return True
            continue                                                # link-local on another card: not the cable
        g = sh('ip', 'route', 'get', a)
        if g.returncode or 'thunderbolt' in g.stdout: return True
    return seen != pids

def main():
    sec = int(sys.argv[1]) if len(sys.argv) > 1 else 60
    out = open('/run/tb-pin.log', 'w', buffering=1)
    log = lambda m: print(time.strftime('%H:%M:%S'), m, file=out)
    def bye(*_): raise Stop('stopped from outside')
    signal.signal(signal.SIGTERM, bye); signal.signal(signal.SIGHUP, bye)
    t = Test(SourceFileLoader('tbchip', HERE + '/tb-chip.py').load_module().Cio(), log); touched = False
    try:
        if drives_open(): raise Stop('a Mac has a drive of this iMac open: eject first')
        t.check()
        os.makedirs('/run/modprobe.d', exist_ok=True)
        with open(BLOCK, 'w') as f: f.write('install thunderbolt_net /bin/false\n')
        touched = True
        for m in ('thunderbolt_net', 'thunderbolt'):
            r = sh('rmmod', m)
            if r.returncode: raise Stop('driver %s stays in: %s' % (m, r.stderr.strip()))
        time.sleep(1); t.hand_over(); t.watch(sec, screens)
    except Exception as e: log('STOPPED: %s' % e)
    finally:
        signal.signal(signal.SIGTERM, signal.SIG_IGN); signal.signal(signal.SIGHUP, signal.SIG_IGN)
        if touched:
            try:
                if not os.path.isdir('/sys/module/thunderbolt'): t.take_back()
            except Exception as e: log('chip NOT taken back (%s): switch the iMac off and on' % e)
            os.path.exists(BLOCK) and os.remove(BLOCK)
            for m in ('thunderbolt', 'thunderbolt_net'): sh('modprobe', m)
            log('driver back: %s' % os.path.isdir('/sys/module/thunderbolt'))
        log('END')
if __name__ == '__main__': main()
