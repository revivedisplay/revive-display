#!/usr/bin/env python3
"""On the iMac alone, Thunderbolt cable OUT: messages from the memory port to nowhere. Finds out whether the message queue stops
after one time round (64 of 64 on 2026-12-22). (Back to itself, path 5:8 -> 5:8, doesn't work: nothing arrives, 2026-12-23.) Usage: loop-test.py /run/tb-screen.ko (CABLE_IN=1: also with the cable in)"""
import os, subprocess, sys, time
P, D = '/sys/module/thunderbolt/parameters/revive_screen', '/sys/kernel/debug/revive/'
sh = lambda *a: subprocess.run(a, capture_output=True, text=True)
def cmd(c): open(P, 'w').write(c)
if not os.environ.get('CABLE_IN') and [d for d in os.listdir('/sys/bus/thunderbolt/devices') if d.startswith('0-') and d != '0-0']: sys.exit('a Mac is connected: Thunderbolt cable out first')
if '.dmg' in sh('smbstatus', '-L').stdout: sys.exit('a Mac has a drive of this iMac open: eject first')
os.makedirs('/run/modprobe.d', exist_ok=True); block = '/run/modprobe.d/tb-loop.conf'
open(block, 'w').write('install thunderbolt_net /bin/false\n')
try:
    for m in ('thunderbolt_net', 'thunderbolt'):
        r = sh('rmmod', m)
        if r.returncode: sys.exit('%s stays in: %s' % (m, r.stderr.strip()))
    r = sh('insmod', sys.argv[1], 'xdomain=0')
    if r.returncode: sys.exit('test driver: ' + r.stderr.strip())
    time.sleep(3)
    for size, n in ((64, 300), (1024, 2500)):
        for what, path in (('path off', '00000000 00000000'), ('path to port 5 itself', '800e2808 03800501'), ('without flow control', '800e2808 02800501')):
            try:
                cmd('start %d' % size); cmd('path 5 8 ' + path); cmd('sink %d' % n)
                print('%s: %s   %s' % (what, open(D + 'log').read().strip(), open(D + 'count').read().split('\n')[1]), flush=True)
            except OSError as e: print('%s, queue %d: %s' % (what, size, e))
            for c in ('path 5 8 00000000 00000000', 'stop'):
                try: cmd(c)
                except OSError as e: print('  %s: %s' % (c, e))
finally:
    print('test driver out:', sh('rmmod', 'thunderbolt').stderr.strip() or 'yes')
    os.path.exists(block) and os.remove(block)
    for m in ('thunderbolt', 'thunderbolt_net'): sh('modprobe', m)
    print('driver back:', os.path.isdir('/sys/module/thunderbolt'))
