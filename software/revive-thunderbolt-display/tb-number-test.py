#!/usr/bin/env python3
# tb-number-test: the Mac takes the chip under a newer number, and the real number comes back a moment later. Does the Mac
# then go on to the ports? On a test iMac (Late 2015), as root, next to tb-chip.py and tb-pin-test.py, no screen needed.
#   systemd-run --unit=tb-number python3 tb-number-test.py       result: /run/tb-number.log (about a minute)
# Written: router words 0-4 and the cable port's link word, all lost on a reset. Never the chip's stored memory. If the Mac
# starts to write firmware through the chip's mailbox (Linux: dma_port.c), the cable link is cut at once and the test ends.
import os, signal, sys, threading, time, hashlib
from importlib.machinery import SourceFileLoader
sys.dont_write_bytecode = True
HERE = os.path.dirname(os.path.abspath(__file__))
t = SourceFileLoader('tbpin', HERE + '/tb-pin-test.py').load_module()
HOPS, PORT, SWITCH, h = t.HOPS, t.PORT, t.SWITCH, t.h
# with the test driver (TEST_DRIVER=/run/tb-plug.ko, parameter revive_tx) the "screen plugged in on port 10" message is sent too
DRIVER, TX = os.environ.get('TEST_DRIVER'), '/sys/module/thunderbolt/parameters/revive_tx'
# ANSWERS="3b:1 39:9" (first word:how many, hex:decimal): the answer "pin = 1" for these words of port 10 goes along (revive_answer)
ANSWERS, ANSWER = os.environ.get('ANSWERS', '').split(), TX.replace('revive_tx', 'revive_answer')
# HIDE="0:8": the Mac's question what ports 11 and 12 are (words asked for) is answered with "nothing" (revive_flood)
HIDE, FLOOD = os.environ.get('HIDE', '').split(), TX.replace('revive_tx', 'revive_flood')
TAKE_S = float(os.environ.get('TAKE_S', 10))                # the Mac hasn't taken the chip this long after letting go: the round ends (F2 try 2 waited 60 s)
PLUG_AT = float(os.environ.get('PLUG_AT', 2))               # seconds after letting go; the Mac must have its port list by then
# INPUT_ID=00000000: another number for ports 11 and 12 (word 0, each port has its own), so that the Mac leaves them alone
INPUT_ID = os.environ.get('INPUT_ID', '')
MAX_PORT = int(os.environ.get('MAX_PORT', t.HOME >> 14 & 0x3f))
CYCLE = float(os.environ.get('CYCLE', 0) or 0); BUSY = os.environ.get('BUSY', '') == '1'     # BUSY: "display input not free" goes along
SEQS = [int(x, 16) for x in os.environ.get('SEQS', 'f').split()]
NO_READY = os.environ.get('NO_READY', '') == '1'; NO_CAPS = os.environ.get('NO_CAPS', '') == '1'
INPUTS_OUT = os.environ.get('INPUTS_OUT', '') == '1'
# SINKS=10f:22 (router word:value, hex; Thunderbolt 3 chips only, iMac1): who owns the two display inputs (Linux lc.c, TB_LC_SNK_ALLOCATION,
# 4 bits each: 0 free, 1 the connection manager, else someone else = not available). Written before letting go, put back at the end.
SINKS = [int(x, 16) for x in os.environ.get('SINKS', '').split(':') if x]
KICK = os.environ.get('KICK', '') == '1'
# NO_KEEP=1: the first 192 MB of picture packets are not copied into the kept picture file (one copy less per packet while the picture starts)
NO_KEEP = os.environ.get('NO_KEEP', '') == '1'
# SHOW_ENV="A=1 B=2": environment for tb-show (iMac1's service: TB_SHOW_TAKE=1, see tb-show-kms.c).
# BACK_WORD3=1 (iMac1, test 21): at the end of the session the chip goes back with router word 3 as the stock driver had it before
# the hand-over (80000000 = configured), written while the cable lanes are still off. Without it (word 3 = 0) the stock driver got
# no answer from the router afterwards on iMac1 (probe failed with -110 until a restart): an unconfigured router belongs to
# whoever asks first, and the Mac on the cable asks first.
BACK_WORD3 = os.environ.get('BACK_WORD3', '') == '1'
# FAKE="<port> <1 port, 2 router> <offset hex> <length> <words>; ...": whole answers of our own from the moment of letting go
FAKE = [f.strip() for f in os.environ.get('FAKE', '').split(';') if f.strip()]
# ROUTER_HIDE="0:5,1:1" (first word:how many, hex:decimal): the Mac's reads of the router's own words are answered from the moment
# of letting go, with "10 ports" in word 1 (max port number, read-only on the chip): the Mac should then never look at ports 11
# and 12 (the iMac's display inputs), even when it reads its port list late (a "cold" try, runs/start-source.txt 7).
# README: "only 10 ports" was tried once with the old short queue and 60 ms late, before the start was known to matter.
ROUTER_HIDE = os.environ.get('ROUTER_HIDE', '').replace(',', ' ').split(); ROUTER_PORTS = int(os.environ.get('ROUTER_PORTS', 10))
# RW_WATCH=1: read only. Router words (RW_WORDS, hex) are sampled in the round's loop for RW_WATCH_S seconds after letting go:
# when each one changes (the first 6 changes with their values) and how often. Default: the words a cold try's Mac changes
# (before/after, 2026-12-24). Question: what does a cold Mac do in the 2 to 3 s before it lists ports 6 to 12?
# (Word 0x29 = the plug events word, cap 0x28 + 1 in Linux's tb_plug_events_active, not the settings memory as first thought:
# it does not change then, measured 2026-12-24 10:56. The settings memory (DROM) is read bit by bit through word 0x2c:
# cap 0x28 + ROUTER_CS_4 in Linux's eeprom.c, 3 accesses per bit. RW_WORDS="5 14 2c": when a cold Mac reads it.)
RW_WATCH, RW_WATCH_S = os.environ.get('RW_WATCH', '') == '1', float(os.environ.get('RW_WATCH_S', 8))
# NEVER the clock words (hex 6 to 13, 15 to 18: the time sync unit's local time and averages): read in this loop (2026-12-24 10:59) the
# chip reset itself every 2.8 s, right after the Mac's time sync step, and the try failed.
RW_WORDS = [int(x, 16) for x in os.environ.get('RW_WORDS', '5 14').replace(',', ' ').split()]
# TMU_HIDE_MS=1000 (tb-display.py: cold tries only): a cold Mac first sets up the time sync (router word 5 = the time sync
# unit, word 0x14 its averages: 0x14 nonzero for about 0.2 s, then 0 again, 2.5 to 2.75 s after letting go, 2026-12-24 10:59)
# and reads ports 6 to 12 about 0.2 s after that. A flood before that only delays it (4 s and 9 s hiding: ports read just
# after the flood). So: the hiding starts the moment word 0x14 goes back to 0, for this long; the plug message comes 0.3 s
# after it. Without that moment within TMU_WAIT_S of letting go: the plug message at once, as before.
# TMU_AT=start (default): the hiding starts when word 0x14 becomes non-zero (the step begins); end: when it is 0 again. "end" was
# too late (2026-12-24 11:04: step 2.429 to 2.630 s, the Mac listed ports 11 and 12 as display inputs about 2.56 s after letting go).
TMU_HIDE_MS, TMU_WAIT_S, TMU_WORD = int(os.environ.get('TMU_HIDE_MS', 0)), float(os.environ.get('TMU_WAIT_S', 5)), 0x14
TMU_AT = os.environ.get('TMU_AT', 'start')
# retake (tb-display.py RETAKE=1): RETAKE_AFTER_S after a cold Mac's time sync step is over, the chip is taken back and handed over
# once more in the same round (take_back(), then hand_over()), with the usual short hiding. The Mac now knows the iMac, so this is
# a warm hand-over: it works (2026-12-24 14:12, 14:14, 14:17: the Mac's own picture in the first try).
RETAKE_AFTER_S = float(os.environ.get('RETAKE_AFTER_S', .3))
# RETAKE_OFF_S=5: the cable lanes stay off this long before the second hand-over (test 6, 2026-12-24 11:13: with 1 s the Mac
# took the chip again but never listed the iMac; perhaps it was still busy with the unplug). COLD_STEP_S: a time sync step later
# than this after letting go = a cold Mac (2.29 to 2.55 s, 7 tries), earlier = a warm one (0.35 to 0.45 s): only a cold take gets
# the second hand-over; a warm one gets its plug message as usual.
RETAKE_OFF_S, COLD_STEP_S = float(os.environ.get('RETAKE_OFF_S', 1)), float(os.environ.get('COLD_STEP_S', 1.5))
# RETAKE_BACK=1 (default): before the second hand-over the chip is taken back as at the end of a session (take_back(): router words
# 1 to 3 iMac3's own again). Without it (test 13, 14:03) the router still pointed at the Mac: iMac3's driver got timeouts from its
# own router, the fake answers and plug messages went nowhere (136,686 "sent" in 300 ms) and the Mac never saw them.
RETAKE_BACK = os.environ.get('RETAKE_BACK', '1') == '1'
# RETAKE_QUICK=1 (a test, off by default): instead of take_back() (lanes off 1.2 s, router back, lanes on, 1.5 s) and then
# hand_over() (lanes off 1 s, on, let go): lanes off RETAKE_OFF_S, router back (word 3 too), lanes on, let go: about 3.7 s less.
# RETAKE_PLUG_S: the plug message this long after the second let-go (a warm Mac's time sync step is over by 0.65 s; PLUG_AT = 2).
# DRIVER_WAIT_S: the wait after loading the test driver (3 s in every run so far; why 3 s was never written down).
DRIVER_WAIT_S = float(os.environ.get('DRIVER_WAIT_S', 3))
# RETAKE_TAKE_S: how long the Mac may take for the second hand-over (TAKE_S, 3 s, for the first). 2026-12-24 14:37: the second one
# not taken within 3 s, while the fake answers went out very fast (396,267 in 300 ms, as on 2026-12-23 11:45, when the Mac took
# the chip late): perhaps it would have come.
RETAKE_TAKE_S = float(os.environ.get('RETAKE_TAKE_S', 8))
RETAKE_QUICK, RETAKE_PLUG_S = os.environ.get('RETAKE_QUICK', '') == '1', float(os.environ.get('RETAKE_PLUG_S', PLUG_AT))
QUEUE = os.environ.get('QUEUE', '')                        # how many answers may wait in the send queue (revive_max, needs 4-patch-fast)
# SCREEN=1 (needs 5-patch-screen): the iMac itself is the screen. The Mac's paths for port 10 go to the memory port (5) instead
SCREEN, SCR = os.environ.get('SCREEN', '') == '1', TX.replace('revive_tx', 'revive_screen')
DBG = '/sys/kernel/debug/revive/'
# second word of a path (struct tb_regs_hop, tunnel.c): flow control both ways, priority 2, weight 1; picture: none, 1, 1.
# Reading it shows 0 for weight and priority, so a copied word means "never"
EVERY = int(os.environ.get('EVERY', 100))
KEEP10 = os.environ.get('KEEP10', '') == '1'                # port 10 goes on telling the Mac "plugged in", we only listen and answer
OUT_MS, PIN_MS = float(os.environ.get('OUT_MS', 30)), int(os.environ.get('PIN_MS', 3000))
LISTEN = os.environ.get('LISTEN', '') == '1'
TRAIN = os.environ.get('TRAIN', '') or 'none'               # the "link trained" answers to the Mac: none (only the ACK), so many ms later (0 = at once),
                                                            # or sync:<ms>: clock recovery done after ms, SET_LINK back only after 9 clock sync packets
                                                            # or link:<ms>: only SET_LINK back after ms, same lanes and rate, never 0x1D (USB4 13.8.6)
# SHOW=1 (with SCREEN=1): tb-show (decoder/tb-show.c, /var/lib/revive-tb/tb-show) puts the Mac's picture on iMac3's screen. The driver passes
# ring 9 on (debugfs "stream", STREAM_MB) without waiting for it; tb-show runs on CPUs 0 and 1 (the driver's threads: 2 and 3).
# Whatever way it ends, its unit puts the normal Revive Display screen back (unless a network or HDMI picture shows).
SHOW, TB_SHOW, STREAM_MB = os.environ.get('SHOW', '') == '1', os.environ.get('TB_SHOW', '/var/lib/revive-tb/tb-show'), int(os.environ.get('STREAM_MB', 8))
# KEEP_PICTURE=0 (the installed system, revive-tb-display): no recording of the picture packets is kept (picture.bin, about 200 MB a
# try) and tb-show keeps no packets around a loss (loss-*.bin). The text logs stay. Tests keep both (default 1).
KEEP_PICTURE = os.environ.get('KEEP_PICTURE', '1') == '1'
BACK = "pgrep -f '^/usr/local/bin/revive-kms-present' >/dev/null || { chvt 1; systemctl --no-block start revive-display.service; }"
# Two switches against ring 9 overflowing (run D lost 0.16 % of the picture packets before the driver saw them), off by default
# so that runs can be compared:
# CPU_FREE=1: CPUs 2 and 3 stay free for the driver's threads (AUX on 2, video on 3): every other task (systemd slices), every
#   interrupt that can be moved and the kernel's unbound work go to CPUs 0 and 1. Put back at the end (and by any restart).
# VID_FIFO=1: the driver's video thread runs real-time (SCHED_FIFO 50) instead of at nice -20.
CPU_FREE, VID_FIFO = os.environ.get('CPU_FREE', '') == '1', os.environ.get('VID_FIFO', '') == '1'
SLICES, ROOT = ('system.slice', 'user.slice', 'init.scope'), ''
def cpus_free(log):                                         # returns what to put back
    import glob
    back = []
    for sl in SLICES:
        r = t.sh('systemctl', 'set-property', '--runtime', sl, 'AllowedCPUs=0-1')
        if r.returncode: log('CPU_FREE: %s not moved: %s' % (sl, r.stderr.strip()))
    moved = kept = 0
    for f in sorted(glob.glob(ROOT + '/proc/irq/*/smp_affinity_list')) + [ROOT + '/sys/devices/virtual/workqueue/cpumask']:
        try:
            old = open(f).read().strip()
            with open(f, 'w') as g: g.write('3' if f.endswith('cpumask') else '0-1')
            back.append((f, old)); moved += 1
        except OSError: kept += 1                           # some interrupts can't be moved (per-CPU or managed)
    log('CPU_FREE: tasks of %s on CPUs 0-1; interrupts and unbound work moved: %d, not movable: %d' % (' '.join(SLICES), moved, kept))
    return back
def cpus_back(back, log):
    for sl in SLICES: t.sh('systemctl', 'set-property', '--runtime', sl, 'AllowedCPUs=')
    bad = 0
    for f, old in back:
        try:
            with open(f, 'w') as g: g.write(old)
        except OSError: bad += 1
    log('CPU_FREE: put back (%d not)' % bad)

# AWAKE=1 (the default since run F, AWAKE=0 switches it off; run F2 threw away no frame with it, run E/F1 without it 191 to 336): no power saving between the chip and memory while the test runs (run E lost packets in a 3 s beat,
# and nearly every frame once the test stopped reading the chip):
#  - /dev/cpu_dma_latency held open at 0: the processor doesn't go deeper than C0/POLL-like states that wake at once
#  - on every PCIe link from the root port down to the Thunderbolt NHI (0000:07:00.0): ASPM off (the kernel's link/*aspm
#    files where it has them, else the LnkCtl bits directly) and runtime power management "on" (no D3 while idle)
# Everything is put back at the end, also after an error. The latency request also ends by itself if this process dies.
AWAKE, NHI_PCI = (os.environ.get('AWAKE') or '1') != '0', '0000:07:00.0'
ASPM_FILES = ('l0s_aspm', 'l1_aspm', 'l1_1_aspm', 'l1_2_aspm', 'l1_1_pcipm', 'l1_2_pcipm')
def pci_path(dev=NHI_PCI):                                  # the root port first, the NHI last
    import re
    return [p for p in os.path.realpath(ROOT + '/sys/bus/pci/devices/' + dev).split('/') if re.fullmatch(r'[0-9a-f]{4}:[0-9a-f]{2}:[0-9a-f]{2}\.[0-7]', p)]
def lnkctl_at(cfg):                                         # offset of the PCIe capability's Link Control register, or None
    c = open(cfg, 'rb').read(256); p = c[0x34] if len(c) > 0x34 else 0; n = 0
    while p and n < 48:
        if c[p] == 0x10: return p + 0x10
        p = c[p + 1]; n += 1
    return None
def awake_on(log, back=None):                               # fills and returns what to put back (the caller's dict: also if it breaks off)
    back = {'fd': None, 'files': [], 'lnk': []} if back is None else back
    try:
        fd = os.open(ROOT + '/dev/cpu_dma_latency', os.O_WRONLY); os.write(fd, (0).to_bytes(4, 'little')); back['fd'] = fd
    except OSError as e: log('AWAKE: cpu_dma_latency NOT held: %s' % e)
    path = pci_path()
    for d in path:
        base = ROOT + '/sys/bus/pci/devices/' + d
        for f, want in [('link/' + a, '0') for a in ASPM_FILES] + [('power/control', 'on')]:
            f = base + '/' + f
            if not os.path.exists(f): continue
            try:
                old = open(f).read().strip()
                if old != want:
                    with open(f, 'w') as g: g.write(want)
                    back['files'].append((f, old))
            except OSError as e: log('AWAKE: %s NOT set: %s' % (f[len(ROOT):], e))
        try:
            o = lnkctl_at(base + '/config')
            if o is None: continue
            with open(base + '/config', 'r+b') as g:
                g.seek(o); v = int.from_bytes(g.read(2), 'little')
                if v & 3: g.seek(o); g.write((v & ~3).to_bytes(2, 'little')); back['lnk'].append((base + '/config', o, v))
        except OSError as e: log('AWAKE: %s LnkCtl NOT read/set: %s' % (d, e))
    log('AWAKE: cpu_dma_latency 0 %s; path %s; changed: %s; ASPM bits cleared directly: %d' % (
        'held' if back['fd'] is not None else 'NOT held', ' > '.join(path) or 'NOT FOUND',
        ', '.join('%s %s>%s' % (f[len(ROOT):].replace('/sys/bus/pci/devices/', ''), o, open(f).read().strip()) for f, o in back['files']) or 'nothing (already off)', len(back['lnk'])))
    return back
def awake_off(back, log):
    bad = 0
    for cfg, o, v in reversed(back['lnk']):
        try:
            with open(cfg, 'r+b') as g: g.seek(o); g.write(v.to_bytes(2, 'little'))
        except OSError: bad += 1
    for f, old in reversed(back['files']):
        try:
            with open(f, 'w') as g: g.write(old)
        except OSError: bad += 1
    if back['fd'] is not None: os.close(back['fd'])
    log('AWAKE: put back (%d not)' % bad)

def show_tail(path, n=3):                                  # tb-show's last lines for our log; never raises (the clean-up after it must run)
    try:
        with open(path, 'rb') as f: return ' | '.join(f.read().decode('utf-8', 'replace').splitlines()[-n:])
    except Exception as e: return 'not readable (%s)' % e

def show_cmd(keep_dir, wait, endless=False):                 # endless (tb-display.py): no time limit of its own; it still ends without packets
    return ['systemd-run', '-q', '--unit=tb-show', '--collect', '-p', 'CPUAffinity=0 1', '-p', 'Nice=-5', '-p', 'TimeoutStopSec=5',
            '-p', 'RuntimeMaxSec=%s' % ('infinity' if endless else '%d' % (wait + 120)), '-p', 'StandardOutput=append:%s/tb-show.txt' % keep_dir,
            '-p', 'StandardError=append:%s/tb-show.txt' % keep_dir, '-p', 'ExecStopPost=-/bin/sh -c "%s"' % BACK, *[x for e in os.environ.get('SHOW_ENV', '').split() for x in ('-E', e)], TB_SHOW, '--size', SIZE.split('@')[0], '--wait', str(int(wait))
            ] + (['--keep', keep_dir] if KEEP_PICTURE else [])
def edid(clock, h, v):                                          # clock in 10 kHz; h, v = active, blank, front, sync
    d = lambda a, b: [a & 255, b & 255, a >> 8 << 4 | b >> 8]
    t = [clock & 255, clock >> 8] + d(h[0], h[1]) + d(v[0], v[1]) + [h[2] & 255, h[3] & 255, (v[2] & 15) << 4 | v[3] & 15,
         h[2] >> 8 << 6 | h[3] >> 8 << 4 | v[2] >> 4 << 2 | v[3] >> 4] + d(597, 336) + [0, 0, 0x1e]
    m = [ord(c) - 64 for c in 'RVD']; m = m[0] << 10 | m[1] << 5 | m[2]
    name, serial = screen_name()
    e = [0] + [255] * 6 + [0, m >> 8, m & 255, 1, 0] + list(serial.to_bytes(4, 'little')) + [51, 36, 1, 4, 0xa5, 60, 34, 0x78, 0x06, 0xee, 0x91, 0xa3, 0x54, 0x4c, 0x99, 0x26, 0x0f, 0x50, 0x54, 0, 0, 0] + [1] * 16
    e += t + [0, 0, 0, 0xfc, 0] + list(name) + [0, 0, 0, 0xfd, 0, 24, 75, 15, 90, 30, 0, 10] + [32] * 6 + [0, 0, 0, 0x10] + [0] * 14 + [0]
    return bytes(e + [-sum(e) & 255])
# The screen the Mac sees is this iMac: its name (System Settings > Displays shows it) and, as the serial number, the first 4
# bytes of the SHA-256 of the full name. The Revive Display app on the Mac reads that number (CGDisplaySerialNumber, maker
# "RVD") and so knows WHICH iMac is on its Thunderbolt cable while the cable carries no network (display only): it connects
# to that one and not to another iMac that answers over Wi-Fi (2026-12-24: it went to iMac1). Before: "Revive Test", serial 1.
NAME_FILE = '/etc/reviveos/name'                                # revive-name writes it; the Bonjour name is the same text
def screen_name(text=None):
    if text is None:
        try:
            with open(NAME_FILE, encoding='utf-8') as f: text = f.read().strip()
        except OSError: text = ''
    text = text or 'iMac'                                       # an iMac without a name is announced as "iMac" (revive-announce)
    serial = int.from_bytes(hashlib.sha256(text.encode('utf-8')).digest()[:4], 'little') or 1
    shown = ''.join(c for c in text if ' ' <= c <= '~')[:13] or 'iMac'     # EDID text: 13 plain characters at most
    shown = shown.encode('ascii')
    if len(shown) < 13: shown = (shown + b'\n').ljust(13, b' ')   # shorter: ended by a line feed, filled with spaces
    return shown, serial
# SIZE: the one picture size the test screen offers the Mac (its EDID), at 60 Hz: clock in 10 kHz, then active, blank, front
# porch, sync across and down. 1280x720 in every run up to 2026-12-24. The screen says 4 lanes at 2.7 Gbit/s (8.64 Gbit/s), so
# 2560x1440 with short blanking (241.5 MHz x 24 bit = 5.8 Gbit/s) is the largest of these that fits.
SIZES = {'1280x720': (7425, (1280, 370, 110, 40), (720, 30, 5, 5)), '1920x1080': (14850, (1920, 280, 88, 44), (1080, 45, 4, 5)),
         '2560x1440': (24150, (2560, 160, 48, 32), (1440, 41, 3, 5)),
         # under the chip's 2.34 million packets a second (run q, 2026-12-24): the same at 50 Hz, and a size in between at 60 Hz
         '2560x1440@50': (20125, (2560, 160, 48, 32), (1440, 41, 3, 5)), '2304x1296': (19707, (2304, 160, 48, 32), (1296, 37, 3, 5)),
         # iMac1 (2017): about 2.74 million packets a second arrive (test 14), 2560x1440 at 60 Hz needs about 2.85: the same at 55 and 57 Hz
         '2560x1440@55': (22201, (2560, 160, 48, 32), (1440, 44, 3, 5)), '2560x1440@57': (23008, (2560, 160, 48, 32), (1440, 44, 3, 5)),
         # iMac1: what the chip cannot follow is the pixel clock (packets come every 0.347 us at 241.5 MHz, it needs about 0.365 us
         # for one: test 18b lost packets inside the lines). So 60 Hz with very short blanking: 230 MHz, and one step lower
         '2560x1440@60s': (22999, (2560, 80, 8, 32), (1440, 12, 2, 4)), '2560x1440@58s': (22232, (2560, 80, 8, 32), (1440, 12, 2, 4))}
SIZE = os.environ.get('SIZE', '1280x720')
if SIZE not in SIZES: sys.exit('SIZE must be one of ' + ' '.join(SIZES))
# VID_FRAME=<start mask>:<end mask> (hex; a test, off by default): ring 9 in the chip's frame mode (screen.c, "vidframe"): packets
# joined into buffers of up to 4096 bytes. The buffers go to the kept picture file only; tb-show gets nothing (no picture).
VID_FRAME = os.environ.get('VID_FRAME', '')
# DPCD=<address>:<hex bytes>,... (a test, off by default): bytes of the test screen's capability memory, set after its start
# (screen.c "dpcd"). 2026-12-24: does the Mac switch its picture compression (DSC) on when the screen says it can take it?
# DP_CAP=<hex> (a test, 2026-12-24): the Mac's read of port 10's word 0x3d (DP_LOCAL_CAP) is answered with this value. The
# chip's own value 00c0a212 has "highest DPCD revision" (bits 7:4) = 1; the Mac's display input then keeps the screen at DPCD
# 1.2 and marks the tunnel "no FEC, no DSC" (ioreg: Cached Common DP Capabilities ba002112), whatever the screen's DPCD says.
# When: the Mac writes its own word to 0x3e about 100 ms after its "ready?" in the cycle that makes it believe the pin, so it
# reads 0x3d between the plug message and then. The answer goes out with the cycle's pin answers (120 ms) and, with all
# nine words of the display part (one word each), for 150 ms from the "ready?". Answers sent all the time hold the Mac back
# (tests 5 to 8: it stands still while answers go out that do not fit what it asked): not in the hiding, not in between.
DP_CAP = os.environ.get('DP_CAP', '')
# DP_SHAPES="6:1,4:1,4:2,0:9" (word of the display part : how many): which reads are answered from the "ready?" on (at most 12).
# Test 9 (all nine words, one each): the Mac's 0x3e write came 3 ms after our answers ended, and it had the chip's own 0x3d:
# one of its reads before that write was not among ours, so it does not read 0x3d as one word, or not 0x3f. If all its reads
# are answered, the 0x3e write must come while our answers still go out.
DP_SHAPES = [tuple(int(x) for x in q.split(':')) for q in os.environ.get('DP_SHAPES', '6:1 4:1 4:2 4:3 4:4 4:5 0:9 0:8 0:7 0:6 0:5 3:2').replace(',', ' ').split()]
DPCD = [x.split(':') for x in os.environ.get('DPCD', '').split(',') if x]
STALL = os.environ.get('STALL', '')                        # "11:4": read this empty path entry right after letting go, so the chip is busy
HIDE_MS = int(os.environ.get('HIDE_MS', 500))
HIDE_PORTS = [int(x) for x in os.environ.get('HIDE_PORTS', ' '.join(map(str, t.INS))).split()]
PLUG, UNPLUG = '5 80000000 00000001 %08x' % t.OUT, '5 80000000 00000001 %08x' % (1 << 31 | t.OUT)
NEWER, MAIL_IN = 0x15ef8086, 0x3e + 17
# (name, number shown first, seconds after letting go until the real one is back). The Mac takes the chip about 2 ms after
# the let-go under its real number and not at all under the newer one (2026-12-22), so the moment lies in between.
ROUNDS = [('real number', t.CHIP, None)] + [('newer, back after %g ms' % ms, NEWER, ms / 1000) for ms in (0.3, 0.7, 1.2, 2, 5, 30)]

class Firmware(Exception): pass

class Number(t.Test):
    base = None; found = False
    def guard(s):
        v = s.x.read(PORT, 5, MAIL_IN)
        if v is None or v == s.mail: return
        if v >> 28 != 2:                                        # 2 = reading; anything else writes, starts or restarts
            for p in s.lanes: s.change(p, 0, t.LANE_OFF)
            raise Firmware('mailbox %s' % h(v))
        s.mail = v; s.mail_n += 1; s.mail_last = (s.now(), v)        # a flash read by the Mac (Linux dma_port.c: bits 2 to 23 the
        if len(s.mail_seen) < 4: s.mail_seen.append((s.now(), v))   # word address, 24 to 27 how many words): when, and which part
    mail_n, mail_seen, mail_last = 0, [], None
    def guard4(s):                                              # the same for the USB4 way (router words 25 and 26, usb4.c)
        v = s.x.read(SWITCH, 0, 0x1a)
        if v is not None and v >> 31 and v & 0xffff in (0x20, 0x21):
            for p in s.lanes: s.change(p, 0, t.LANE_OFF)
            raise Firmware('router order %s' % h(v))
    halting = False
    def hide(s, ms=3500):                                       # longer than 3 s in pieces of at most 3 s (the driver takes 5 s at most;
        try:                                                    # quiet_down() waits 8 s for this to end): a cold try's Mac reads its
            open(FLOOD + '_add', 'w').write('x')                # port list up to 6 s late (2026-12-24, 02:57)
            for m in s.hidden: open(FLOOD + '_add', 'w').write(m)
            while ms > 0 and not s.halting and not s.quiet:
                open(FLOOD, 'w').write('%d 0' % min(ms, 3000)); ms -= 3000
        except OSError as e: s.log('  hiding NOT sent: %s' % e)
    def screen(s, aux, vid):                                    # the Mac's paths end at the memory port, rings 8 (control) and 9 (picture)
        X, L = s.x, s.lanes[0]; tx, rx = aux & 0x7ff, aux >> 11 & 0x7ff
        s.log('  screen before: ' + s.packets()); time.sleep(.1); s.log('  screen before: ' + s.packets())
        back = [X.read(HOPS, t.OUT, 2 * tx + i) for i in (0, 1)]
        if None in back: s.log('  screen: no way back'); return
        if LISTEN:                                              # what does port 10 itself say? For half a second its messages come to us
            X.write(HOPS, t.OUT, 2 * tx, back[0] & ~0x1ffff | 5 << 11 | 8); open(SCR, 'w').write('listen'); time.sleep(.5)
        if not KEEP10: X.write(HOPS, t.OUT, 2 * tx, back[0] & ~(1 << 31))         # port 10 itself no longer talks to the Mac
        s.way = back[0] & ~(0x7f << 17) | 7 << 17; s.ours('path 5 8 %08x 03800501' % s.way)
        for i in (8, 9, 10, 11):
            v = X.read(HOPS, L, 2 * i)
            if v is None or not v >> 31 or v >> 11 & 0x3f != t.OUT: continue
            ring = {rx: 8, vid: 9}.get(v & 0x7ff)
            if ring is None: continue
            w = v & ~0x1ffff | 5 << 11 | ring
            if ring == 8:                                       # the chip counts its free buffers from the start again, the Mac goes on counting:
                n = min((X.read(3, L, 3) or 0) + 8, 60)         # so the start is what the Mac has used so far (counter 1), and 8 more
                w = w & ~(0x7f << 17) | n << 17
            X.write(HOPS, L, 2 * i, w)
            s.log('  screen: port %d number %d: %s -> %s' % (L, i, h(v), h(X.read(HOPS, L, 2 * i))))
        s.log('  screen: port %d numbers 8 and 9, second word: %s %s' % (L, h(X.read(HOPS, L, 17)), h(X.read(HOPS, L, 19))))
        s.log('  screen: port 5 number 8: %s %s' % (h(X.read(HOPS, 5, 16)), h(X.read(HOPS, 5, 17))))
        if KEEP10: open(SCR, 'w').write('listen'); return
        open(SCR, 'w').write('every %d' % EVERY); open(SCR, 'w').write('unplug'); open(SCR, 'w').write('listen'); open(SCR, 'w').write('go')
        time.sleep(OUT_MS / 1000); NO_KEEP or open(SCR, 'w').write('keep'); s.kept = True
        for m in ('x', '%d 1 3b 1 000fff40' % t.OUT): open(FLOOD + '_add', 'w').write(m)
        open(SCR, 'w').write('plug')                            # first: the driver takes one command at a time, the answers below block the next
        if PIN_MS:                                              # the Mac looks at port 10's pin again: go on answering "1"
            def pin():
                try:
                    open(FLOOD, 'w').write('%d 0' % PIN_MS)
                except OSError as e: s.log('  screen: pin NOT answered: %s' % e)
            s.spawn(pin)
        s.log('  screen: unplugged for %g ms, now plugged in: %s' % (OUT_MS, s.packets()))
    def ours(s, *commands):                                     # the chip is ours for a moment, so that Linux can write whole path entries; the Mac's
        X = s.x; a = s.now(); r = [X.read(SWITCH, 0, i) for i in (1, 2, 3)]     # tunnel goes on, only its register requests wait
        if None in r or t.upstream(r[0]) == 5: s.log('  screen: NOT ours for a moment: %s' % r); return
        X.write(SWITCH, 0, 2, 0); X.write(SWITCH, 0, 3, 0x80000000); X.write(SWITCH, 0, 1, t.HOME); e = []
        try:
            for c in commands:
                try: open(SCR, 'w').write(c)
                except OSError as x: e.append(str(x))
        finally:
            X.write(SWITCH, 0, 2, r[1]); X.write(SWITCH, 0, 3, r[2]); X.write(SWITCH, 0, 1, r[0])
        s.log('  screen: ours for %.1f ms, router %s, now %s %s' % ((s.now() - a) * 1000, ' '.join(map(h, r)), ' '.join(h(X.read(SWITCH, 0, i)) for i in (1, 2, 3)), e or 'ok'))
    stuck = None; way = None; last_check = 0
    # single reads get missed now and then (change(), 2026-12-22): once the picture is up, a reason to end it counts only when it
    # comes SAME_N times in a row, SAME_MS apart (still_up(), and the chip-reset read before again())
    SAME_N, SAME_MS = 3, 100; pending = None; reset_seen = None
    def spawn(s, job, *a):                                      # timed answers run beside the round; quiet_down() ends them
        j = threading.Thread(target=job, args=a, daemon=True); s.jobs.append(j); j.start()
    def quiet_down(s):                                          # before the driver goes: cable lanes off (the Mac must not wait for our answers),
        s.halting = True
        try:                                                    # the timed answers ended. False: one still runs, unloading would crash the iMac
            for p in s.lanes: s.change(p, 0, t.LANE_OFF)
        except t.Stop as e: s.log('lanes NOT off: %s' % e)
        try: open(DBG + 'halt', 'w').write('1')
        except OSError as e: s.log('timed answers NOT told to end: %s' % e)
        for j in s.jobs: j.join(8)
        return not any(j.is_alive() for j in s.jobs)
    def alive(s):                                               # a message stuck for a millisecond or not acknowledged: the cable lanes off at once,
        try: wait, lost, full, out, got = map(int, open(DBG + 'now').read().split())    # nothing before that. Two runs that went on crashed the MacBook
        except (OSError, ValueError): return True               # (2026-12-22 and 23). Whether this prevents it is not known
        if not lost and not full:
            if not wait: s.stuck = None; return True
            if s.stuck is None or s.stuck[0] != out - wait: s.stuck = (out - wait, s.now()); return True
            if s.now() - s.stuck[1] < .001: return True
        s.quiet = True; a = s.now()
        # read once, right before the cut, and only this decides (run H, 2026-12-23: a pulled cable gave QUIET in the same ms as
        # the chip's reset): router word 1 (reset: upstream back to 5 or depth 0) and 4 (reset: our version gone), and the cable
        # link state, which change() reads anyway just before it writes lane 1 off
        w1, w4 = s.x.read(SWITCH, 0, 1), s.x.read(SWITCH, 0, 4); was = []
        for p in s.lanes:
            try: was.append(s.change(p, 0, t.LANE_OFF))
            except t.Stop: was.append(None)
        cut = (s.now() - a) * 1000; st = None if was[0] is None else was[0] >> 26 & 15
        reset = w1 is not None and (t.upstream(w1) == 5 or not t.depth(w1)) or w4 is not None and s.ver_shown != 2 and w4 >> 24 != s.ver_shown
        gone = st is not None and st not in (2, 3, 4, 5, 6)
        s.cable_gone = bool(reset or gone)
        s.dark_quiet = not s.cable_gone and s.dark_now() == 1           # the driver's flag, not the chip: read after the cut
        s.log('  QUIET: the Mac no longer answers, cable lanes off in %.1f ms: waiting %d, unanswered %d, no room %d, out %d, in %d' % (cut, wait, lost, full, out, got))
        s.log('  QUIET read before the cut: router word 1 %s, word 4 %s, cable link state %s: %s' % (h(w1), h(w4), st,
              'CABLE GONE (%s)' % ' and '.join(w for w, c in (('chip reset', reset), ('link gone', gone)) if c) if s.cable_gone else
              'no reset, link up, but the display was OFF: ends like a pulled cable' if s.dark_quiet else 'no reset, link up or not readable: a real QUIET'))
        s.log('  screen: ' + s.packets()); return False
    def regs(s, label):                                         # router words 5-0x25 (time sync part), port 10's display words, cable port 1's
        a = s.now(); X = s.x                                    # time sync part: when the Mac accepts the display and at each SET_LINK
        r = ' '.join('%x:%s' % (i, h(X.read(SWITCH, 0, i))) for i in range(5, 0x26))
        p10 = ' '.join('%x:%s' % (i, h(X.read(PORT, t.OUT, i))) for i in range(t.DP, t.DP + 9))
        p1 = ' '.join('%x:%s' % (i, h(X.read(PORT, s.lanes[0], i))) for i in range(0x0a, 0x12))
        s.log('  REGS %s (read in %.1f ms): router %s | port 10 %s | port %d %s' % (label, (s.now() - a) * 1000, r, p10, s.lanes[0], p1))
    links = 0
    def link_started(s):                                        # a new SET_LINK with lanes: the driver counts them (debugfs "links")
        try: n = int(open(DBG + 'links').read())
        except (OSError, ValueError): return
        if n > s.links: s.links = n; s.regs('at SET_LINK %d' % n)
    def packets(s):                                             # the paths' packet counters (Linux: tb_regs_hop counter, 3 words each)
        return ' '.join('port %d counter %d: %s (dropped %s)' % (p, c, s.x.read(3, p, 3 * c), s.x.read(3, p, 3 * c + 2)) for p, c in ((s.lanes[0], 0), (s.lanes[0], 1), (t.OUT, 0), (5, 0)))
    kept = quiet = False
    # tb-display.py: endless = no time limit once the picture is up, it ends when still_up() gives a reason; early = a wrong source
    # ends the round as soon as the Mac switches port 11 or 12 on (4.9 s, not at the next cycle, 6.2 s); diag = the router snapshots
    # before and after (a few ms, only for the logs). Results: outcome, end_why, stopped.
    endless = early = False; diag = True; find_s = 25; outcome = end_why = stopped = keep_dir = show_pid = None
    hide_ms, plug_at, tmu_ms, retake, hide_ports = HIDE_MS, PLUG_AT, 0, False, HIDE_PORTS
    def __init__(s, *a, **k): super().__init__(*a, **k); s.jobs = []; s.last_bytes = None; s.checks = None; s.stop_asked = None
    def dark_now(s):                                            # the driver's "display off" (screen.c): 1, 0, or None (not known)
        try: return int(open(DBG + 'dark').read().split()[1])
        except (OSError, IndexError, ValueError): return None
    dark = 0; dark_end = None
    idle = False; k1 = k2 = None                                # idle: the Mac's display asleep without "dark" (run I: pmset displaysleepnow)
    def kinds(s):                                               # the driver's packet counts by kind (1 picture, 2 idle) and its bytes, or None
        try: w = open(DBG + 'count').read().split()
        except OSError: return None
        k = {}
        for i in range(len(w) - 2):
            if w[i] == 'kind' and w[i + 1].endswith(':') and w[i + 1][:-1].isdigit() and w[i + 2].isdigit(): k[int(w[i + 1][:-1])] = int(w[i + 2])
            if w[i] == 'bytes' and w[i + 1].isdigit(): k['bytes'] = int(w[i + 1])
        return k
    def idle_now(s):                                            # picture packets stopped for 1.5 s, idle packets still coming: the display is asleep
        k = s.kinds()
        if k is None: return s.idle
        n = s.now(); k1, k2 = k.get(1, 0), k.get(2, 0)
        moved1 = s.k1 is not None and k1 != s.k1[0]
        if s.k1 is None or moved1: s.k1 = (k1, n)
        if s.k2 is None or k2 != s.k2[0]: s.k2 = (k2, n)
        idle = n - s.k1[1] > 1.5 and s.k2[1] > s.k1[1] and n - s.k2[1] < 1.5
        if idle != s.idle:
            s.idle = idle
            if idle:
                s.log('  display OFF: picture packets stopped %.1f s ago, idle packets still coming (no "dark"): chip and connection kept, black on the screen' % (n - s.k1[1]))
                s.last_bytes = None
            elif moved1:
                s.log('  display ON again: picture packets are back')
                s.dark_end = n; s.last_bytes = None
            else:                                               # the idle packets stopped too: the normal checks, the 3 s counted from the last one
                s.log('  the idle packets stopped too (%.1f s ago), no picture packets' % (n - s.k2[1]))
                b = k.get('bytes')
                s.last_bytes = None if b is None else (b, s.k2[1], -1)
        return idle
    def still_up(s):                                            # endless: why the picture is over, or None
        d = s.dark_now() or 0
        if d != s.dark:
            s.log('  display %s (driver: %s)' % ('OFF: the Mac switched its display off; chip and connection kept, black on the screen' if d else 'ON again', open(DBG + 'dark').read().strip() if d is not None else '?'))
            s.dark = d; s.last_bytes = None
            if not d: s.dark_end = s.now()
        st = s.state(s.lanes[0])
        if st not in (2, 3, 4, 5, 6): return 'the cable link is gone (state %s): cable pulled or the Mac asleep' % st
        w = s.x.read(SWITCH, 0, 1)
        if w is None or t.upstream(w) == 5 or not t.depth(w): return 'the Mac let go of the chip (router word 1 %s)' % h(w)
        if s.dark: return s.checks() if s.checks else None          # display off: no picture expected, the chip and cable still checked
        if s.idle_now(): return s.checks() if s.checks else None    # the same while only idle packets come (display sleep, no "dark")
        if s.dark_end and s.now() - s.dark_end < 10: return s.checks() if s.checks else None   # 10 s for the picture to come back
        if not (s.x.read(PORT, t.OUT, t.DP) or 0) >> 30: return 'the Mac switched the picture off (port 10)'
        if s.show_pid and not os.path.exists('/proc/%d' % s.show_pid):
            return 'tb-show ended: ' + show_tail(os.path.join(s.keep_dir or '/nonexistent', 'tb-show.txt'), 1)
        try: b = int(open(DBG + 'count').read().split(' bytes ')[1].split()[0])
        except (OSError, IndexError, ValueError): b = None
        if b is not None:                                       # (bytes, since when, bytes at the first check)
            if s.last_bytes is None: s.last_bytes = (b, s.now(), b)
            if b != s.last_bytes[0]: s.last_bytes = (b, s.now(), s.last_bytes[2])
            elif b == s.last_bytes[2]:
                if s.now() - s.last_bytes[1] > 15: return 'no picture packets within 15 s'
            elif s.now() - s.last_bytes[1] > 3: return 'the picture stopped (no packets for 3 s)'
        return s.checks() if s.checks else None
    def router_all(s):
        t0 = s.now(); d = {}
        for i in range(5, 0x140):
            if s.now() - t0 > 2: break
            d[i] = s.x.read(SWITCH, 0, i)
        return d
    def inputs(s, busy):                                       # ports 11 and 12 (display inputs): marked in use, or as they were
        for p in t.INS:
            v = s.x.read(PORT, p, t.DP)
            if v is not None: s.x.write(PORT, p, t.DP, v | 3 << 30 if busy else v & ~(3 << 30))
    def prepare(s):                                             # the memory port's sending side for rings 8 and 9: only Linux can set its share,
        a = s.now(); L = s.lanes[0]                             # and only now: the chip forgets it when the cable link comes up. From the very
        for n, w in ((9, '80022808 01000501'), (8, '80022809 01000101')):    # numbers the Mac will use (control 9, picture 8): freed buffers are
            try: open(SCR, 'w').write('path %d %d %s' % (L, n, w))           # counted for the path that was set here
            except OSError as e: s.log('  screen: NOT prepared: %s' % e)
            s.x.write(HOPS, L, 2 * n, 0)
        try: v = [l.split()[-1] for l in open('/sys/kernel/debug/thunderbolt/0-0/port%d/path' % L) if l.split()[2:3] in (['0x08'], ['0x09'])]
        except OSError as e: v = [str(e)]
        s.log('  screen: prepared %s (%.0f ms)' % (' '.join(v), (s.now() - a) * 1000))
    sinks_were = None
    def take_back(s, *a, **k):
        super().take_back(*a, **k)
        if s.sinks_were is not None: s.x.write(SWITCH, 0, SINKS[0], s.sinks_were); s.log('display inputs owned by: %s again' % h(s.x.read(SWITCH, 0, SINKS[0])))
    def let_go(s):
        if SINKS:
            v = s.x.read(SWITCH, 0, SINKS[0])
            if s.sinks_were is None: s.sinks_were = v
            s.x.write(SWITCH, 0, SINKS[0], SINKS[1]); s.log('  display inputs owned by: %s, now %s' % (h(v), h(s.x.read(SWITCH, 0, SINKS[0]))))
        if SCREEN: s.prepare()
        if HIDE or FAKE or ROUTER_HIDE:                         # from the very start: the Mac reads its port list within ms
            s.spawn(s.hide, s.hide_ms); time.sleep(.001)
        if NO_CAPS:
            for p in t.INS:
                for i in (4, 5, 7): s.x.write(PORT, p, t.DP + i, 0)
            s.log('  inputs say: ' + ' '.join(h(s.x.read(PORT, p, t.DP + i)) for p in t.INS for i in (4, 5, 7)))
        if INPUT_ID:
            for p in t.INS: s.x.write(PORT, p, 0, int(INPUT_ID, 16))
        if MAX_PORT == t.HOME >> 14 & 0x3f:
            super().let_go()
            if STALL:
                p, i = map(int, STALL.split(':')); a = s.now(); v = s.x.read(HOPS, p, 2 * i)
                s.log('  empty path entry read: %s after %.0f ms' % (h(v), (s.now() - a) * 1000))
            return
        # fewer ports than the chip has: without 11 and 12, else the Mac takes the iMac's own display input as the picture source
        s.x.write(SWITCH, 0, 1, t.HOME & ~0xfff00 | s.lanes[0] << 8 | MAX_PORT << 14); s.x.write(SWITCH, 0, 2, 0); s.x.write(SWITCH, 0, 3, 0)
    ver_shown = 2; cable_gone = dark_quiet = False
    def quick_retake(s, number, ver):                           # RETAKE_QUICK: take_back() and hand_over() in one, without the
        X = s.x                                                 # lanes-on phase in between (tb-pin-test.py)
        for p in s.lanes: s.change(p, t.BOND, t.LANE_OFF)
        s.sleep(RETAKE_OFF_S)
        X.write(SWITCH, 0, 3, 0); X.write(SWITCH, 0, 1, t.HOME); X.write(SWITCH, 0, 2, 0)
        if s.word3 and s.word3 >> 31: X.write(SWITCH, 0, 3, s.word3)
        w = X.read(SWITCH, 0, 1)
        if w != t.HOME: raise t.Stop('chip not taken back (router word 1 %s)' % h(w))
        s.log('  router back, word 3 %s' % h(X.read(SWITCH, 0, 3)))
        s.show(number, ver)
        for p in s.lanes: s.change(p, 0x3f0 | t.LANE_OFF, 1 << 4)
        a = s.now()
        while s.state(s.lanes[0]) != 2:
            if s.now() - a > 4: raise t.Stop('the cable link did not come back')
            s.sleep(.0005)
        s.bond(); s.let_go()                                    # both lanes as one link, as in hand_over()
    def show(s, number, ver):
        s.ver_shown = ver; s.x.write(SWITCH, 0, 0, number)
        if ver != 2: s.x.write(SWITCH, 0, 4, ver << 24 | 0xff)
    def round(s, name, number, back, ver=2, sec=4):
        X = s.x; R1 = (SWITCH, 0, 1)
        watch = [(SWITCH, 0, i) for i in (0, 1, 2, 3, 4)] + [(PORT, p, i) for p in (*s.lanes, t.OUT, *t.INS) for i in (3, 4, 5)] + [(PORT, p, t.DP) for p in t.INS] \
              + [(PORT, t.OUT, t.DP + i) for i in range(9)] + [(PORT, s.lanes[0], s.cap[s.lanes[0]])]
        seen = {k: v for k in watch if k[0] == PORT and k[2] != s.cap.get(k[1]) for v in [X.read(*k)] if v is not None}   # before the Mac
        if s.base is None: s.base = dict(seen)                      # the chip's own values, before any Mac
        s.log('--- ' + name); before = s.router_all() if s.diag else {}
        if HIDE:                                                    # their own words, only the kind (word 2) says "nothing"
            s.hidden = []
            for q in HIDE:
                a, c = int(q.split(':')[0], 16), int(q.split(':')[1])
                for p in s.hide_ports: s.hidden.append('%d 1 %x %d %s' % (p, a, c, ' '.join('%08x' % (0x01000000 if a + i == 2 else number if a + i == 0 else X.read(PORT, p, a + i) or 0) for i in range(c))))
        if FAKE: s.hidden = (s.hidden if HIDE else []) + FAKE
        if ROUTER_HIDE:                                             # the words as the Mac will read them after letting go (let_go():
            if not (HIDE or FAKE): s.hidden = []                    # word 1 upstream = the cable port, words 2 and 3 = 0), word 1 with fewer ports
            w = {0: number, 1: t.HOME & ~0xfff00 | s.lanes[0] << 8 | ROUTER_PORTS << 14, 2: 0, 3: 0}
            if ver != 2: w[4] = ver << 24 | 0xff
            for q in ROUTER_HIDE:
                a, c = int(q.split(':')[0], 16), int(q.split(':')[1])
                s.hidden.append('0 2 %x %d %s' % (a, c, ' '.join('%08x' % (w[a + i] if a + i in w else X.read(SWITCH, 0, a + i) or 0) for i in range(c))))
            s.log('  router words answered: ' + ' | '.join(m for m in s.hidden if m.startswith('0 2 ')))
        s.word3 = X.read(SWITCH, 0, 3)                              # as iMac3's driver set it (80000000), for a second hand-over
        s.show(number, ver)
        try: s.hand_over()
        except t.Stop as e: s.log('  = round lost: %s' % e); s.outcome = 'lost: %s' % e; return
        s.mail_n, s.mail_seen, s.mail_last = 0, [], None
        t0 = let = s.now(); mac = None; done = back is None; resets = n = shakes = 0; paths = gone = False; ports = set(); shown = 0
        def again():                                                # the chip reset itself: the same once more
            nonlocal let, mac, done, resets, sec
            if s.found: s.log('  round over: the Mac dropped the chip'); s.end_why = s.end_why or 'the Mac dropped the chip'; sec = 0; return
            s.show(number, ver); s.let_go(); let = s.now(); mac = None; done = back is None; resets += 1
        cyc = None                                                  # CYCLE: plug, look which input the Mac took, unplug, again
        take_s = TAKE_S
        rw = {w: [X.read(SWITCH, 0, w), [], 0, None] for w in RW_WORDS} if RW_WATCH else {}   # value, first 6 changes, count, last change
        tmu = dict(v=X.read(SWITCH, 0, TMU_WORD), seen=[], armed=False, fired=None, retake_at=None) if (s.tmu_ms or s.retake) and HIDE else None
        if tmu: tmu['ours'] = tmu['v']                              # iMac3's own value (00208208): it goes to 0 when the Mac takes the chip
        if tmu: s.plug_at = 99
        plan = [(3, PLUG), (sec - 2, UNPLUG)] if DRIVER else []
        if CYCLE: plan = []
        if DRIVER and ANSWERS: plan = [q for i, a in enumerate(ANSWERS) for q in ((PLUG_AT + 3 * i, a), (PLUG_AT + 2 + 3 * i, UNPLUG))][:1 if len(ANSWERS) == 1 else None]
        while s.now() - t0 < sec:
            if s.stop_asked and s.stop_asked(): raise t.Stop('stopped from outside')   # also when the signal's own exception was lost
            if mac is None and take_s and s.now() - let > take_s:
                s.log('  round over: the Mac did not take the chip within %g s (cable link up %.1f ms after the lanes went on; lane states now %s)' % (take_s, getattr(s, 'up_ms', -1), ' '.join(str(s.state(p)) for p in s.lanes))); s.outcome = 'not taken'; break
            if s.endless and not s.found and s.now() - t0 > s.find_s:
                s.log('  round over: no picture source within %g s' % s.find_s); s.outcome = 'no source'; break
            if plan and mac and s.now() - t0 > plan[0][0]:
                m = plan.pop(0)[1]
                if ':' in m:
                    a, _, c = m.partition(':'); a, c = int(a, 16), int(c)
                    w = [X.read(PORT, t.OUT, a + i) or 0 for i in range(c)]; w[t.DP + 2 - a] |= 1 << 6
                    m = '120 %x %d %s' % (a, c, ' '.join('%08x' % v for v in w))
                    def send(m=m):
                        try: open(ANSWER, 'w').write(m)
                        except OSError as e: s.log('  answer NOT sent: %s' % e)
                    s.spawn(send); s.log('  %.3f message with the answer: %s' % (s.now() - t0, m)); continue
                try: open(TX, 'w').write(m); ok = 'sent'
                except OSError as e: ok = 'NOT sent: %s' % e
                s.log('  %.3f message %s: %s' % (s.now() - t0, 'plugged in' if m == PLUG else 'unplugged', ok))
            if INPUTS_OUT and done and mac and not gone and s.now() - t0 > PLUG_AT - 1:
                gone = True                                         # "unplugged" for the display inputs: off the Mac's list
                for q in ['%08x' % (1 << 31 | p) for p in t.INS]:
                    try: open(TX, 'w').write('5 80000000 00000001 ' + q)
                    except OSError as x: s.log('  inputs out NOT sent: %s' % x)
                s.log('  %.3f message: inputs 11 and 12 unplugged' % (s.now() - t0))
            if CYCLE and done and mac and s.now() - t0 > s.plug_at:
                e = s.now()
                if cyc is None or cyc['next'] < e and cyc['st'] == 'off':
                    c = cyc['c'] + 1 if cyc else 0; sq = SEQS[c % len(SEQS)]; shakes = 0
                    cyc = dict(st='on', next=e + CYCLE, c=c, sq=sq, win=cyc['win'] if cyc else {})
                    def go(sq=sq):
                        try:
                            open(FLOOD.replace('revive_flood', 'revive_seqs'), 'w').write(str(sq)); open(FLOOD + '_add', 'w').write('x')
                            open(FLOOD + '_add', 'w').write('%d 1 3b 1 000fff40' % t.OUT)
                            if DP_CAP: open(FLOOD + '_add', 'w').write('%d 1 %x 1 %s' % (t.OUT, t.DP + 4, DP_CAP))
                            if BUSY: open(FLOOD + '_add', 'w').write('0 2 1a 1 01000010')
                            open(FLOOD, 'w').write('%d 1' % (300 if BUSY else 120))
                        except OSError as x: s.log('  cycle NOT sent: %s' % x)
                    cyc['go'] = go; cyc['kick'] = 0; s.spawn(go)
                elif cyc['st'] == 'on' and cyc['next'] < e:
                    src = [p for p in t.INS if (X.read(PORT, p, t.DP) or 0) >> 30]; on10 = (X.read(PORT, t.OUT, t.DP) or 0) >> 30
                    if SINKS: s.log('  display inputs owned by: %s' % h(X.read(SWITCH, 0, SINKS[0])))
                    s.log('  cycle %d, sequence numbers %x: pin believed %s, port 10 on %s, source %s' % (cyc['c'], cyc['sq'], 'yes' if shakes else 'no', 'yes' if on10 else 'no', src or ('the Mac itself' if on10 else '-')))
                    if on10 and not src: s.log('  FOUND: the Mac uses its own picture source'); s.found = True; s.outcome = 'own'; cyc['st'] = 'keep'
                    elif on10 and src and KICK and cyc['kick'] < 8:          # that input "unplugged" while in use, the screen stays
                        cyc['kick'] += 1; shakes = 0; paths = False
                        try:
                            open(TX, 'w').write('5 80000000 00000001 800000%02x' % src[0]); s.log('  %.3f input %d unplugged while in use' % (s.now() - t0, src[0]))
                        except OSError as x: s.log('  kick NOT sent: %s' % x)
                        time.sleep(.15); s.spawn(cyc['go']); cyc['next'] = s.now() + max(CYCLE, 1.5)
                    elif KICK and cyc['kick'] and not on10 and cyc['kick'] < 8:     # between two sources: plug again
                        cyc['kick'] += 1; s.spawn(cyc['go']); cyc['next'] = s.now() + max(CYCLE, 1.5)
                    elif (shakes or on10) and not NO_READY: s.log('  round over: wrong source'); s.outcome = 'wrong source'; break    # unplugging now makes the Mac drop the link
                    else:
                        try: open(TX, 'w').write(UNPLUG)
                        except OSError as x: s.log('  unplug NOT sent: %s' % x)
                        cyc.update(st='off', next=e + 1.2)
            while not done and s.now() - t0 < sec:                  # the moment matters: nothing else until then
                if s.now() - let >= back:
                    X.write(SWITCH, 0, 0, t.CHIP); done = True
                    if resets < 3: s.log('  real number back %.2f ms after letting go' % ((s.now() - let) * 1000))
            for k in watch:
                if s.kept and not s.alive(): break
                v = X.read(*k)
                if v is None: continue
                if k == R1:
                    if t.upstream(v) == 5:
                        if s.found:                                 # the picture is up: a reset only after SAME_N such reads
                            if s.reset_seen is None: s.reset_seen = [1, s.now()]
                            elif s.now() - s.reset_seen[1] >= s.SAME_MS / 1000: s.reset_seen = [s.reset_seen[0] + 1, s.now()]
                            if s.reset_seen[0] < s.SAME_N: continue
                            s.log('  chip reset read %d times in a row' % s.SAME_N)
                        again(); break
                    s.reset_seen = None
                    if t.depth(v) and mac is None:
                        mac = s.now()
                        if resets < 3: s.log('  the Mac has it %.1f ms after letting go (cable link up %.1f ms after the lanes went on)' % ((mac - let) * 1000, getattr(s, 'up_ms', -1)))
                if (ANSWERS or CYCLE) and k == (PORT, t.OUT, t.DP + 6) and v >> 25 & 1:   # "ready?" (DP_STATUS_CTRL_CMHS): the output clears it
                    shakes += 1
                    if not NO_READY: X.write(PORT, t.OUT, t.DP + 6, v & ~(1 << 25))
                    if shakes < 4: s.log('  %.3f the Mac asks "ready?" (%s): answered' % (s.now() - t0, h(v)))
                    if DP_CAP and shakes == 1:                      # the Mac writes its own abilities to word 0x3e about 100 ms after this
                        w = [X.read(PORT, 10, t.DP + i) or 0 for i in range(9)]    # (2026-12-24, 20:28:18), so it reads ours (0x3d) in
                        w[2] |= 1 << 6; w[4] = int(DP_CAP, 16); w[6] = v & ~(1 << 25)   # between. Test 8: with only the pin and 0x3d
                        tab = ['x'] + ['10 1 %x %d %s' % (t.DP + i, c, ' '.join('%08x' % q for q in w[i:i + c])) for i, c in DP_SHAPES]   # answered, the Mac stood still for the
                        def cap(tab=tab):                           # 200 ms and read the chip's word after them: a read we do not answer
                            try:                                    # waits. So every word of the display part is answered, one word each,
                                for m in tab: open(FLOOD + '_add', 'w').write(m)   # as it is now (pin 1, "ready" taken, 0x3d = DP_CAP)
                                open(FLOOD, 'w').write('150 0')
                            except OSError as x: s.log('  DP_CAP NOT sent: %s' % x)
                        s.spawn(cap); s.log('  DP_CAP answers: ' + ' '.join('%08x' % x for x in w))
                if k in seen and seen[k] != v:
                    n += 1
                    if k in s.base and v != s.base[k]: ports.add(k[1])     # back to the chip's own value = its reset, not the Mac
                    if n <= 90 and k[2] != s.cap.get(k[1]): s.log('  %.3f %s %d word %x: %s -> %s' % (s.now() - t0, ('path in port', 'port', 'router')[k[0]], k[1], k[2], h(seen[k]), h(v)))
                seen[k] = v
            s.guard(); s.guard4()
            if rw and s.now() - let < RW_WATCH_S:
                e = s.now() - let
                for w, r in rw.items():
                    v = X.read(SWITCH, 0, w)
                    if v is not None and v != r[0]:
                        r[2] += 1; r[0] = v; r[3] = '%.3f %s' % (e, h(v))
                        if len(r[1]) < 6: r[1].append('%.3f %s' % (e, h(v)))
            if tmu and (tmu['fired'] is None or s.now() - let < 8):        # after the hiding began: only watched, for the log
                e = s.now() - let; v = X.read(SWITCH, 0, TMU_WORD)
                if v is not None and v != tmu['v']:
                    if len(tmu['seen']) < 12: tmu['seen'].append('%.3f %s' % (e, h(v)))
                    tmu['v'] = v
                    if mac and v and v != tmu['ours']: tmu['armed'] = True
                    if tmu['armed'] and tmu['fired'] is None and not v and s.retake and e < COLD_STEP_S:
                        tmu['fired'] = e; s.plug_at = max(PLUG_AT, s.now() - t0 + .3)
                        s.log('  %.3f time sync step over %.3f s after letting go: a warm Mac, no second hand-over, plug message at %.3f' % (s.now() - t0, e, s.plug_at))
                    elif tmu['armed'] and tmu['fired'] is None and not v and s.retake:
                        tmu['fired'] = e; tmu['retake_at'] = s.now() + RETAKE_AFTER_S
                        s.log('  %.3f time sync step over %.3f s after letting go (word %x back to 0): a cold Mac, second hand-over in %g s' % (s.now() - t0, e, TMU_WORD, RETAKE_AFTER_S))
                    elif tmu['armed'] and tmu['fired'] is None and not s.retake and (TMU_AT == 'start' or not v):
                        tmu['fired'] = e; s.spawn(s.hide, s.tmu_ms); s.plug_at = s.now() - t0 + s.tmu_ms / 1000 + .3
                        s.log('  %.3f time sync step %s (word %x %s): hiding for %d ms, plug message at %.3f' % (s.now() - t0, 'begins' if v else 'over',
                              TMU_WORD, h(v), s.tmu_ms, s.plug_at))
                if tmu['fired'] is None and mac and e > TMU_WAIT_S:
                    tmu['fired'] = -1; s.plug_at = s.now() - t0
                    s.log('  %.3f no time sync step within %g s: plug message at once (word %x: %s)' % (s.now() - t0, TMU_WAIT_S, TMU_WORD, ' | '.join(tmu['seen']) or 'no change'))
            if tmu and tmu['retake_at'] and s.now() >= tmu['retake_at']:
                tmu['retake_at'] = None; s.log('  %.3f second hand-over: %scable lanes off %g s, on, let go' % (s.now() - t0, 'chip taken back, ' if RETAKE_BACK else '', RETAKE_OFF_S))
                try:
                    if RETAKE_QUICK: s.quick_retake(number, ver)
                    else:
                        if RETAKE_BACK:
                            s.take_back(s.word3 if s.word3 and s.word3 >> 31 else 0); w = X.read(SWITCH, 0, 1)
                            if w != t.HOME: raise t.Stop('chip not taken back (router word 1 %s)' % h(w))
                            s.log('  router word 3 after taking it back: %s' % h(X.read(SWITCH, 0, 3)))
                        s.show(number, ver); s.hand_over(RETAKE_OFF_S)
                except t.Stop as e: s.log('  = round lost: %s' % e); s.outcome = 'lost: %s' % e; break
                let = s.now(); mac = None; done = back is None; s.plug_at = let - t0 + RETAKE_PLUG_S; take_s = RETAKE_TAKE_S
                s.log('  %.3f let go again, plug message at %.3f' % (let - t0, s.plug_at))
            if s.early and mac and not s.found:                     # the Mac has switched a display input on: it took that as the source
                src = [p for p in t.INS if seen.get((PORT, p, t.DP), 0) >> 30]
                if src: s.log('  %.3f round over: wrong source %s (early)' % (s.now() - t0, src)); s.outcome = 'wrong source'; break
            on = seen.get((PORT, t.OUT, t.DP), 0) >> 30                # video or AUX enabled: now its path entries exist
            if (ANSWERS or CYCLE and s.found) and on and not paths:
                paths = True; a = seen.get((PORT, t.OUT, t.DP + 1), 0); v9 = seen[PORT, t.OUT, t.DP] >> 16 & 0x7ff
                for p, i in ((t.OUT, a & 0x7ff), (s.lanes[0], 8), (s.lanes[0], 9), (s.lanes[0], 10), (s.lanes[0], 11)):
                    s.log('  %.3f path in port %d number %d: %s %s' % (s.now() - t0, p, i, h(X.read(HOPS, p, 2 * i)), h(X.read(HOPS, p, 2 * i + 1))))
                s.log('  port 10: video number %d, AUX word %s' % (v9, h(a)))
                if SCREEN and s.found: s.regs('the Mac accepts the display'); s.screen(a, v9)
            if s.quiet: s.outcome = 'quiet'; break
            if s.endless and s.found and s.kept and s.now() - s.last_check > (s.SAME_MS / 1000 if s.pending else 1):
                s.last_check = s.now(); why = s.still_up()
                if not why: s.pending = None
                else:
                    key = why.split(' (')[0]
                    s.pending = [key, s.pending[1] + 1] if s.pending and s.pending[0] == key else [key, 1]
                    if s.pending[1] == 1: s.log('  %.3f maybe over (1 of %d): %s' % (s.now() - t0, s.SAME_N, why))
                    if s.pending[1] >= s.SAME_N: s.end_why = why; s.log('  %.3f round over: %s' % (s.now() - t0, why)); break
            if SCREEN and s.kept: s.link_started()
            if SCREEN and s.found and s.now() - shown > (60 if s.endless and s.now() - t0 > 20 else .9):
                shown = s.now(); c = open(DBG + 'count').read().strip(); s.log('  %.3f %s' % (shown - t0, c)); s.log('  screen: ' + s.packets())
                if 'kind 1:' in c and not s.kept: s.kept = True; NO_KEEP or open(SCR, 'w').write('keep')
        if tmu and tmu['fired'] is not None and tmu['fired'] >= 0:
            s.log('  time sync word %x: %s' % (TMU_WORD, ' | '.join(tmu['seen'])))
        if s.mail_n:
            m = lambda a: '%.3f %s (byte %x)' % (a[0] - t0, h(a[1]), (a[1] >> 2 & 0x3fffff) << 2)
            s.log('  firmware mailbox: the Mac read the flash %d times: %s ... last %s' % (s.mail_n, ' | '.join(map(m, s.mail_seen)), m(s.mail_last)))
        if rw:
            s.log('  router words in the first %g s after letting go (seconds, new value; how many changes):' % RW_WATCH_S)
            for w, r in rw.items(): s.log('    word %x: %d: %s%s' % (w, r[2], ' | '.join(r[1]) or 'no change', ' ... last %s' % r[3] if r[2] > 6 else ''))
        if s.quiet: s.outcome = 'quiet'; return
        if s.found and not s.end_why: s.end_why = 'time limit'
        if not s.diag: s.log('  = Mac has it: %s, outcome %s, ended: %s' % ('yes' if mac else 'no', s.outcome, s.end_why)); return
        after = s.router_all(); d = [i for i in after if i in before and after[i] != before[i]]
        s.log('  router words changed: ' + (' '.join('%x:%s>%s' % (i, h(before[i]), h(after[i])) for i in d[:20]) or 'none'))
        s.log('  router word 1: ' + h(X.read(SWITCH, 0, 1)))
        s.log('  = Mac has it: %s, number now %s, resets %d, changes %d, ports it wrote to: %s' % ('yes' if mac else 'no', h(X.read(SWITCH, 0, 0)), resets, n, sorted(ports) or 'none'))

KEEP_DIR = '/var/log/revive-tb'                         # on iMac3's disk: survives the safe restart, unlike /run
# END_CTL="<message>;<message>;..." (iMac1, test 23): at the end, while the test driver is still loaded, the chip is taken back
# (words 1 to 3 over PCIe, as always) and then these control messages go from iMac1's own host interface to its router, each as
# "<type> <word> ..." in hex (revive_tx; 1 = read, 2 = write, 9 = reset, as in Linux ctl.c), "sleep <s>" waits. What comes back
# is read from the kernel's trace (tb_rx). Question: after the Mac had the router, registers set over PCIe don't make it answer
# its own host interface again (tests 21b, 22). Does it act on a write or a reset that arrives as a message?
END_CTL = os.environ.get('END_CTL', '')
# END_WATCH=<seconds> (iMac1, test 24): at the end, first every router and port word is saved as the Mac has them (on iMac1 only,
# /var/log/revive-tb/x/owned.txt: it holds the chip's UID, never into git), then, with the cable lanes off and nothing written
# yet, router words 1 to 3 and the cable port's lane word are read for this long: does the router go back by itself, as iMac3's?
END_WATCH = float(os.environ.get('END_WATCH', 0))
def end_watch(x, log, save):
    try:
        if save:
            r = t.sh('python3', os.path.join(os.path.dirname(os.path.abspath(__file__)), 'tbdump.py'), '/var/log/revive-tb/x/%s.txt' % save, '/var/log/revive-tb/x/fresh.txt')
            log('END_WATCH %s, against the state after boot: %s' % (save, (r.stdout.strip() or r.stderr.strip())[-3000:])); return
        a = time.time(); last = None
        while time.time() - a < END_WATCH:
            v = ' '.join(h(x.x.read(SWITCH, 0, i)) for i in (1, 2, 3)) + ' lanes ' + ' '.join(h(x.x.read(PORT, p, x.cap[p])) for p in x.lanes)
            if v != last: log('END_WATCH %.2f s after the lanes went off: router %s' % (time.time() - a, v)); last = v
            time.sleep(.05)
    except Exception as e: log('END_WATCH: stopped (%s)' % e)
def end_ctl(x, log):
    T = '/sys/kernel/tracing/'; R = lambda: ' '.join(h(x.x.read(SWITCH, 0, i)) for i in (1, 2, 3))
    try:
        x.take_back(BACK_WORD3 and getattr(x, 'word3', 0) or 0)
        for a, v in (('tracing_on', '0'), ('trace', ''), ('events/thunderbolt/tb_rx/enable', '1'), ('events/thunderbolt/tb_tx/enable', '1'), ('tracing_on', '1')): open(T + a, 'w').write(v)
        for m in END_CTL.split(';'):
            m = m.strip()
            if m.startswith('sleep'): time.sleep(float(m.split()[1])); continue
            try: open(TX, 'w').write(m); ok = 'sent'
            except OSError as e: ok = 'NOT sent: %s' % e
            time.sleep(.3); log('END_CTL %s: %s; router words 1 to 3 now %s' % (m, ok, R()))
        open(T + 'tracing_on', 'w').write('0')
        for l in open(T + 'trace').read().splitlines():
            if not l.startswith('#'): log('END_CTL trace: ' + l.strip()[-200:])
        for a in ('events/thunderbolt/tb_rx/enable', 'events/thunderbolt/tb_tx/enable'): open(T + a, 'w').write('0')
        open(T + 'trace', 'w').write('')
    except Exception as e: log('END_CTL: stopped (%s)' % e)
def keeper(stop, every=.2, d=None):                                 # the driver's message log, copied while the run goes on, so that nothing is lost
    d = d or os.path.join(KEEP_DIR, time.strftime('%Y-%m-%d-%H%M%S')); os.makedirs(d, exist_ok=True)
    last = {}
    def copy(names):
        for a in names:
            try:
                with open(DBG + a, 'rb') as f: b = f.read()
            except OSError: continue
            if a == 'log' and last.get(a) == len(b): continue        # the log only grows (to 4 MB, then it stops)
            last[a] = len(b)
            with open(os.path.join(d, a + '.tmp'), 'wb') as g: g.write(b); g.flush(); os.fsync(g.fileno())
            os.replace(os.path.join(d, a + '.tmp'), os.path.join(d, a + ('.bin' if a == 'picture' else '.txt')))
    def run():
        while not stop.wait(every): copy(('log', 'now', 'count'))
        copy(('log', 'now', 'count', 'picture') if KEEP_PICTURE else ('log', 'now', 'count'))
    th = threading.Thread(target=run, daemon=True); th.start(); return d, th

def parse_round(a):
    # with a number: only that round (ms). Better: after a few rounds in a row the cable link stops coming up
    # with :number that number instead of 15ef, e.g. 8:15d3
    ms, num, ver = (a.split(':') + ['', ''])[:3]; num = num or '15ef'     # :version too, e.g. 200:15d3:20 (hex, stays)
    return ('%s, back after %s ms, version %s' % (num, ms, ver or 'real'), int(num, 16) << 16 | 0x8086, float(ms) / 1000, int(ver or '2', 16))

def main():
    rounds = [parse_round(a) for a in sys.argv[1:]] or ROUNDS
    out = open('/run/tb-number.log', 'w', buffering=1)
    log = lambda m: print(time.strftime('%H:%M:%S'), m, file=out)
    def bye(*_): raise t.Stop('stopped from outside')
    signal.signal(signal.SIGTERM, bye); signal.signal(signal.SIGHUP, bye)
    session(rounds, log, float(os.environ.get('SECONDS_EACH', 4)))

# One load of the test driver: rounds, then everything back (stock driver, chip, normal screen). Returns the Number object with
# its results (outcome, end_why, stopped, quiet). setup(x) sets per-try things first (tb-display.py: endless, early, diag, ...).
# settle and pause: the waits before the first round and after each one (1 s and 2 s in the runs).
def session(rounds, log, sec, setup=None, show_wait=None, settle=1, pause=2, keep_every=.2, keep_dir=None):
    keep_stop, keep_th = threading.Event(), None
    x = Number(SourceFileLoader('tbchip', HERE + '/tb-chip.py').load_module().Cio(), log); touched = showing = False; freed = awake = None
    if setup: setup(x)
    try:
        if t.drives_open(): raise t.Stop('a Mac has a drive of this iMac open: eject first')
        if SHOW and not (SCREEN and os.access(TB_SHOW, os.X_OK)): raise t.Stop('SHOW=1 needs SCREEN=1 and ' + TB_SHOW)
        x.check(); x.mail = x.x.read(PORT, 5, MAIL_IN)
        if x.mail is None: raise t.Stop('cannot watch the firmware mailbox')
        log('firmware mailbox: ' + h(x.mail))
        os.makedirs('/run/modprobe.d', exist_ok=True)
        with open(t.BLOCK, 'w') as f: f.write('install thunderbolt_net /bin/false\n')
        touched = True
        for m in ('thunderbolt_net', 'thunderbolt'):
            r = t.sh('rmmod', m)
            if r.returncode: raise t.Stop('driver %s stays in: %s' % (m, r.stderr.strip()))
        if DRIVER:
            r = t.sh('insmod', DRIVER, 'xdomain=0', *(['revive_out=%d' % t.OUT] if t.OUT != 10 else []))
            if r.returncode: raise t.Stop('test driver: ' + r.stderr.strip())
            time.sleep(DRIVER_WAIT_S)
            if AWAKE: awake = {'fd': None, 'files': [], 'lnk': []}; awake_on(log, awake)
            if SCREEN:
                keep_dir, keep_th = keeper(keep_stop, keep_every, keep_dir); x.keep_dir = keep_dir; log('screen: message log kept in ' + keep_dir)
                if VID_FRAME: open(SCR, 'w').write('vidframe %s %s' % tuple(VID_FRAME.split(':'))); log('screen: ring 9 in frame mode ' + VID_FRAME)
                for m in ('start', 'train ' + TRAIN, 'edid ' + edid(*SIZES[SIZE]).hex()): open(SCR, 'w').write(m)
                log('screen: offers the Mac ' + SIZE)
                for a, v in DPCD: open(SCR, 'w').write('dpcd %s %s' % (a, v)); log('screen: capability bytes at %s: %s' % (a, v))
                log('screen: training answers: ' + TRAIN)
                if VID_FIFO: open(SCR, 'w').write('vid fifo'); log('screen: video thread real-time')
                if CPU_FREE: freed = cpus_free(log)
                if SHOW:
                    open(SCR, 'w').write('stream %d' % STREAM_MB); t.sh('systemctl', 'reset-failed', 'tb-show')
                    r = t.sh(*show_cmd(keep_dir, show_wait or sec * len(rounds) + 30, x.endless))
                    if r.returncode: raise t.Stop('tb-show did not start: ' + r.stderr.strip())
                    showing = True; log('tb-show started, log in %s/tb-show.txt' % keep_dir)
                    if x.endless:
                        p = t.sh('systemctl', 'show', '-p', 'MainPID', '--value', 'tb-show').stdout.strip()
                        x.show_pid = int(p) if p.isdigit() and int(p) else None
            if QUEUE: open(TX.replace('revive_tx', 'revive_max'), 'w').write(QUEUE)
        time.sleep(settle)
        for r in rounds: x.round(*r, sec=sec); x.quiet or time.sleep(pause)
    except Firmware as e: x.stopped = 'the Mac tried to change the firmware (%s)' % e; log('STOPPED: the Mac tried to change the firmware, link cut (%s)' % e)
    except Exception as e: x.stopped = str(e) or type(e).__name__; log('STOPPED: %s' % e)
    finally:
        signal.signal(signal.SIGTERM, signal.SIG_IGN); signal.signal(signal.SIGHUP, signal.SIG_IGN)
        if showing:                                         # first: the normal screen comes back (the unit's ExecStopPost)
            try: r = t.sh('systemctl', 'stop', 'tb-show'); log('tb-show stopped: %s' % (r.stderr.strip() or 'yes'))
            except Exception as e: log('tb-show NOT stopped: %s' % e)
            log('tb-show: ' + show_tail(keep_dir + '/tb-show.txt'))
        if touched:
            if keep_th: keep_stop.set(); keep_th.join(5)       # last copy, before the driver and its log are gone
            if END_WATCH: end_watch(x, log, 'owned')            # the chip as the Mac has it, before anything is switched off
            over = x.quiet_down() if SCREEN and os.path.exists(DBG + 'halt') else True; log('timed answers ended: %s' % ('yes' if over else 'NO'))
            if END_WATCH: end_watch(x, log, None)               # cable lanes off now, nothing written yet: does the router go back by itself?
            if SCREEN and os.path.exists(DBG + 'log'):
                for a in (('log', 'picture') if KEEP_PICTURE else ('log',)):
                    with open(DBG + a, 'rb') as f, open('/run/tb-screen.' + a, 'wb') as g:
                        while (b := f.read(1 << 20)): g.write(b)
            if not over: log('test driver NOT taken out: a timed answer still runs. Safe restart needed'); log('END'); os._exit(1)
            if END_CTL and DRIVER and os.path.exists(TX): end_ctl(x, log)
            if DRIVER and os.path.exists(TX): log('test driver out: %s' % (t.sh('rmmod', 'thunderbolt').stderr.strip() or 'yes'))
            try:
                if not os.path.isdir('/sys/module/thunderbolt'):
                    for p in t.INS: x.x.write(PORT, p, 0, t.CHIP)
                    x.x.write(SWITCH, 0, 0, t.CHIP); x.x.write(SWITCH, 0, 4, 0x020000ff); x.take_back(BACK_WORD3 and getattr(x, 'word3', 0) or 0); x.x.write(SWITCH, 0, 0, t.CHIP); x.x.write(SWITCH, 0, 4, 0x020000ff); x.inputs(False); log('inputs: %s %s' % tuple(h(x.x.read(PORT, p, t.DP)) for p in t.INS)); log('number: %s version: %s' % (h(x.x.read(SWITCH, 0, 0)), h(x.x.read(SWITCH, 0, 4))))
            except Exception as e: log('chip NOT taken back (%s): switch the iMac off and on' % e)
            os.path.exists(t.BLOCK) and os.remove(t.BLOCK)
            for m in ('thunderbolt', 'thunderbolt_net'): t.sh('modprobe', m)
            log('driver back: %s' % os.path.isdir('/sys/module/thunderbolt'))
            if BACK_WORD3: time.sleep(3); log('after the stock driver loaded: router %s, devices %s' % (' '.join(h(x.x.read(SWITCH, 0, i)) for i in (1, 2, 3)), ' '.join(sorted(os.listdir('/sys/bus/thunderbolt/devices')))))
        if freed is not None: cpus_back(freed, log)
        if awake is not None:
            try: awake_off(awake, log)
            except Exception as e: log('AWAKE: NOT put back (%s): a restart puts it back' % e)
        log('END')
    return x
if __name__ == '__main__': main()
