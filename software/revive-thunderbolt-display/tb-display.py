#!/usr/bin/env python3
# tb-display: iMac3 as the Mac's Thunderbolt display, on its own and with no time limit. ONLY STARTED BY HAND, never at boot:
#   test-driver/display.sh start          (from the Mac: copies this and the driver, starts the unit tb-display)
#   test-driver/display.sh stop           (ends it cleanly: picture off, stock driver and the normal screen back)
# Log: /var/log/revive-tb/tb-display.log (one line per event), each try's full log in its folder next to it.
#
# What it does, again and again:
#   1. Waits for a Mac on the cable (the stock driver sees it: /sys/bus/thunderbolt/devices/0-1 or 0-3), no drive of this iMac open over the cable,
#      no error in the kernel log, at least 2 GB free for the logs.
#   2. One try = one session of tb-number-test.py (test driver in, chip handed to the Mac, test driver out, chip back,
#      stock driver back, normal screen back), with the settings of the runs C to G.
#   3. Wrong source [11], Mac did not take the chip, no source within 25 s: the next try at once. After a try in which the Mac
#      built a path, the next one gets its own source (runs C to G: 9 of 9 within 56 s).
#   4. Own source: the picture stays up, no time limit, until the cable link goes, the Mac lets go of the chip, the Mac
#      switches the picture off, no packets come for 3 s, tb-show ends, a drive of this iMac is opened or the kernel logs an
#      error. Then everything is put back and it starts again at 1. when the Mac is (still or again) there.
#   5. At most MAX_TRIES tries in a row without a picture for a minute, then a pause of PAUSE_S.
# A QUIET while the picture is up counts as "cable gone" (end, wait for the Mac) when, read once right before the cut, the chip
# had reset or the cable link was gone; twice within 10 minutes = stop. Stops for good (everything put back first) on: stuck or
# unanswered messages (QUIET) otherwise, an error in the kernel log, the Mac
# writing the firmware, a timed answer that doesn't end (then it can't unload the driver: safe restart needed), or any
# other unexpected error. It never writes the chip's stored memory and never restarts the iMac.
#
# A QUIET that comes after "dark" (SET_POWER 2, then 0 lanes) is the Mac shutting down in order: it does not count for the
# twice-within-10-minutes stop (run I2).
# With ASLEEP_WATCH, a QUIET in a try made while the Mac sleeps is the Mac going into deeper sleep mid-try (run N, 2026-12-23):
# the cable lanes are cut as always, then back to the watch, not a stop. ASLEEP_QUIET_MAX of them within 10 minutes = stop.
# Settings (environment): MAX_TRIES=4 PAUSE_S=300 FIND_S=25 TAKE_S=3 HIDE_COLD_MS=0, and on since 2026-12-24 (each off with =0):
# RETAKE FAST ASLEEP_WATCH WAKE_MSG (see below), plus every switch of
# tb-number-test.py (AWAKE, TRAIN, ...), set before it is loaded.
import hashlib, os, signal, shutil, socket, subprocess, sys, time
from importlib.machinery import SourceFileLoader
sys.dont_write_bytecode = True
HERE = os.path.dirname(os.path.abspath(__file__))
# the settings of screen.sh / run-series.sh in runs C to G (TAKE_S 3 instead of 10: every try the Mac took, it took within 1.01 s)
RUN_G = dict(SCREEN='1', SHOW='1', HIDE='0:8', HIDE_MS='300', HIDE_PORTS=os.environ.get('DP_IN', '11 12'), QUEUE='128', CYCLE='1.5', PLUG_AT='2',
             TEST_DRIVER='/run/tb-screen.ko', TRAIN='link:10', AWAKE='1', TAKE_S='3', OUT_MS='30', PIN_MS='3000', EVERY='100', STREAM_MB='8')
for k, v in RUN_G.items(): os.environ.setdefault(k, v)
# since 2026-12-24 (8 of 9 cold starts got the Mac's picture in the first try, 14 s after its start): the plug message 1 s after the
# second let-go (not 2) and 1 s after loading the test driver (not 3). The old timing: RETAKE_PLUG_S=2 DRIVER_WAIT_S=3.
# SIZE: 1920x1080 since 2026-12-24 18:04 (60 frames a second shown, single lost packets repaired by tb-show); before: 1280x720.
for k, v in dict(RETAKE_PLUG_S='1', DRIVER_WAIT_S='1', SIZE='1920x1080').items(): os.environ.setdefault(k, v)
n = SourceFileLoader('tbnumber', HERE + '/tb-number-test.py').load_module(); t = n.t
ROUND = os.environ.get("ROUND", "200:0b26:20")              # iMac1: 200:15d3 (tb-display-imac1.py). Default: the Mac takes it as a USB4 router with a NonLegacy display output
MAX_TRIES, PAUSE_S = int(os.environ.get('MAX_TRIES', 4)), float(os.environ.get('PAUSE_S', 300))
FIND_S = float(os.environ.get('FIND_S', 25))                # no own and no wrong source this long after letting go: the try ends
GOOD_S = 60                                                 # a picture this long: the count of tries in a row starts again
START_RELOAD_EVERY_S = 10
START_S, START_RELOAD_S, START_PAUSE_S = 300, 3, 10         # for START_S after a shut-down Mac's cable link came up: reload after 3 s, pause 10 s
# START_HOLD_S: what happens when a Mac that was off comes back (its cable link was down for OFF_S and comes up).
#  - No try until the Mac says a word (its app or helper runs, so somebody has logged in). 2026-12-24 23:40: the first try
#    8 s after the link came up crashed the MacBook Pro (its Thunderbolt controller, "ACIO0 Recoverable Panic
#    assert_id=1506"); it restarted by itself.
#  - No word for START_HOLD_S (nobody logged in yet, or a Mac without the app): one try, and after a try without a picture
#    the next one START_HOLD_S later. 2026-12-25 00:02: at its login window the Mac did not take the chip, twice; tries it
#    does not take are the ones after which it crashed (2 of 35 on 12-24, none of 130 it took), so not one after the other.
#  - The word came: the app gets APP_START_S to connect by itself (Connect at Login) before any try. 2026-12-25 00:03: the
#    tries made the cable's network link come and go every 10 s, the app's connections timed out, and display plus took 50 s.
#    Without tries the cable is a network link and the app is there in seconds, with no hand-over of the chip at all.
# 60 s is a guess on the safe side, not a measured limit. START_HOLD_S=0 = tries at once, as before.
START_HOLD_S = float(os.environ.get('START_HOLD_S', 60)); APP_START_S = float(os.environ.get('APP_START_S', 15)); OFF_S = 5
CABLE_MARK = '/run/revive-tb-cable'                         # exists while a Mac is on the Thunderbolt cable (for revive-cable-busy)
RELOAD_S = 20                                               # cable link up this long and the stock driver still doesn't list the Mac: reload it once
GONE_TWICE_S = 600                                          # two "cable gone" QUIETs within this: stop for good
ASLEEP_QUIET_MAX = 3                                        # QUIETs in tries while the Mac sleeps (ASLEEP_WATCH): this many within GONE_TWICE_S = stop
# HIDE_COLD_MS=4000: for a try more than COLD_S after the last path (the first try), the "nothing here" answers for ports 11
# and 12 run this long instead of 300 ms, and the plug message comes after them. Not tried yet: 0 = off (runs-start-source.txt 7).
HIDE_COLD_MS, COLD_S = int(os.environ.get('HIDE_COLD_MS', 0)), 50
# TMU_HIDE_MS=1000: for a cold try, the hiding starts when the Mac's time sync step is over (tb-number-test.py, TMU_HIDE_MS) and
# the plug message comes after it. 0 = off. Did not work (2026-12-24 11:04 and 11:08: the Mac reads its port list before the step).
TMU_HIDE_MS = int(os.environ.get('TMU_HIDE_MS', 0))
# RETAKE=1: THE FIX for the first try after a wake (2026-12-24 14:12, 3 of 3): in every try the round watches the Mac's time sync
# step; later than COLD_STEP_S (1.5 s) = a cold Mac: the chip is taken back (router word 3 as iMac3's driver had it) and handed
# over again in the same round, now warm, so the hiding works: the Mac's own picture 18 s after the try started instead of two
# tries (about 34 s). A warm take (step at 0.4 s) goes on as usual. On by default since 2026-12-24; RETAKE=0 = off (the way before).
RETAKE = os.environ.get('RETAKE', '1') == '1'
# NO_HIDE_COLD=1 (a test, off by default): a cold try without any hiding (no fake answers at all). Question: does the flood
# itself cause a cold Mac's pause of 2.5 s, or is the pause there anyway? Answer (13:43): there anyway (step at 2.29 s).
NO_HIDE_COLD = os.environ.get('NO_HIDE_COLD', '') == '1'
# COLD_HIDE_PORTS=6,7,8,9,11,12 (a test, off by default): in a cold try "nothing here" also for the PCIe adapters 6 to 9. A cold
# Mac lists 6 of iMac3's ports (up to port 6, the first PCIe adapter), then pauses 2.4 s (2026-12-24 13:43, with and without the
# flood) and only then reads ports 7 to 12, after the 300 ms of hiding. Question: is the pause its PCIe side waking up?
COLD_HIDE_PORTS = [int(x) for x in os.environ.get('COLD_HIDE_PORTS', '').replace(',', ' ').split()]
# FAST=1: a wrong source ends the try when the Mac switches port 11 on (4.9 s) instead of at cycle 1 (6.2 s), and the waits of the
# runs (1 s before the round, 2 s after it) and the router snapshots go (start-source.txt 8). On by default since 2026-12-24;
# FAST=0: the timing of run G.
FAST = os.environ.get('FAST', '1') == '1'
# ASLEEP_WATCH=1: the Mac drops the chip while its display is off ("dark" or idle packets, run I2: 11 s after display sleep): put
# back as always, but no new try. Every 0.5 s, read only: the cable port's link state and whether the Mac is listed (in the try's
# folder, asleep-watch.txt; changes in the main log). The next try WOKEN_S (setting, 60) after the Mac is listed again (not listed
# -> listed, from the start of the watch; already listed at the start counts too; run K: listed again 5.5 s after the drop and
# nothing changed at the wake), or after a cable link goes from down to up (after WATCH_SETTLE_S). Going down doesn't count.
# Off: the next try at once, as in run I2.
# With ASLEEP_WATCH, while the Mac sleeps (run L, 2026-12-23): the iMac's screen is dark (backlight 0) from "display OFF" until
# the first frame is on the screen again, the picture packets are back, the Mac is gone (GONE_S) or the program ends; the iMac's
# own picture session (its lock screen copy of the last Mac on the app) stays hidden behind it. And the tries while asleep don't
# count for MAX_TRIES (each watch starts the count again), and the pause while asleep is WOKEN_S, not PAUSE_S: run L, the Mac woke
# in a 300 s pause after 4 tries during sleep, the picture came 1 min 50 s after the wake.
# On by default since 2026-12-24 (real use: the Mac's display off for 2 h 21 min, the iMac dark, no tries); ASLEEP_WATCH=0 = off.
ASLEEP_WATCH = os.environ.get('ASLEEP_WATCH', '1') == '1'
WATCH_EVERY, WATCH_SETTLE_S = .5, 10
# WAKE_MSG=1: the Mac's helper (mac-wake/revive-wake) says by UDP (WAKE_PORT) when its screens wake or sleep (run O, 2026-12-24:
# nothing on the cable and nothing clear on the network shows the wake; the picture came 74 s after the wake). "asleep": no tries
# (the iMac dark with ASLEEP_WATCH) until "awake"; "awake" after "asleep": the next try at once, also in a watch or a pause.
# No message ever heard (no helper): everything as without it. On by default since 2026-12-24 (the picture 17 s after the Mac's
# display turned on); WAKE_MSG=0 = off.
WAKE_MSG = os.environ.get('WAKE_MSG', '1') == '1'; WAKE_PORT = 47811
WOKEN_S = float(os.environ.get('WOKEN_S', 60))
BL = '/run/reviveos/backlight/brightness'; SAVED_BL = '/run/tb-display-saved-bl'    # revive-brightness: 0-100, 0 = off
DROPS = ('the Mac dropped the chip', 'the cable link is gone', 'the Mac let go of the chip')
LOG_DIR = n.KEEP_DIR; LOG = LOG_DIR + '/tb-display.log'; KEEP = 8      # folders of this program's tries kept (about 300 MB each with a picture)
# a check() refusal that only means "no Mac on the cable right now": back to waiting, not a stop
WAITING = 'waiting for a Mac on the cable'
GONE_S = 20                                                 # the stock driver sees the Mac 5.3 to 5.5 s after it is back: gone longer = really gone
NOT_HERE = ('needs exactly one Thunderbolt cable', 'the cable link did not come back', 'not the chip or state')

# APP_FIRST (on; off with APP_FIRST=0), Mike 2026-12-24: over Thunderbolt the iMac shows the Mac at 1920 x 1080 without any
# app (start, login window, wake). As soon as the Revive Display app on a Mac connects for its picture (sharper: compressed,
# over the network or the cable as a network), that picture comes first: the Thunderbolt picture ends, the chip goes back to
# the stock driver (so the cable can carry the app's picture), and no try is made while the app is connected. When the
# app goes, the next try starts by itself. revive-display-rx stops tb-show itself before it takes the screen.
APP_FIRST = os.environ.get('APP_FIRST', '1') == '1'
# 21:04 to 21:06: with only the picture connection counted and no wait, the two chased each other four times in 90 s: the
# app's picture connection drops for a few seconds whenever the Mac's screens change, display only came back at once, and
# that changed the Mac's screens again. So display only waits APP_HOLD_S after the app's picture connection was last seen.
# The settings connection (port 47840) does not count by default (APP_PORTS=47810,47840 makes it count): the app on the
# MacBook Pro keeps one in standby without sending a picture (21:08), and the iMac would then show neither.
APP_PORTS = tuple('%04X' % int(x) for x in os.environ.get('APP_PORTS', '47810,47811').replace(',', ' ').split())
APP_UP, APP_HOLD_S = 'the Revive Display app shows its picture (display plus)', float(os.environ.get('APP_HOLD_S', 20))
MAC_STATE = '/run/revive-tb-mac'                               # the Mac's last word (awake / asleep), its time = the file's time
class Display:
    def __init__(s, session=n.session, sleep=time.sleep, now=time.monotonic, root=''):
        s.session, s.sleep, s.now, s.root = session, sleep, now, root
        s.stopping = False; s.in_session = False; s.last_path = None; s.tries = 0; s.own = []; s.said = None
        s.checked = 0; s.gone = None; s.last_during = None; s.gone_ends = []; s.asleep_quiets = []; s.mac_said = None; s.mac_addr = None; s.mac_ids = []; s.prev_ids = []; s.id_word = False; s.strangers = set(); s.app_seen = None; s.awake_news = False; s.sock = None; s.link_since = None; s.reloaded = False; s.chip = None
        s.dimmed = None; s.asleep = False; s.show_seen = (None, 0); s.started = None; s.heard_at = -1e9; s.holding = False; s.mac_on = s.hold_from = s.word_at = s.down_since = None; s.was_off = False; s.away = False; s.stale_at = -1e9; s.reload_at = -1e9
    def say(s, m, once=False):                                  # once: a waiting message only when it changes
        if once and m == s.said: return
        s.said = m if once else None
        line = '%s %s' % (time.strftime('%F %T'), m)
        print(line, flush=True)
        try:
            with open(s.root + LOG, 'a') as f: f.write(line + '\n')
        except OSError: pass
    # --- what the waiting and the picture check (the safety checks of run-series.sh, on iMac3 itself)
    def mac_here(s):                                            # the stock driver lists a Mac on either cable port (0-1 or 0-3)
        return any(os.path.isdir(s.root + '/sys/bus/thunderbolt/devices/0-%d' % p) for p in (1, 3))
    def link_up(s):                                             # a cable link on port 1 or 3 (read over PCIe, no process started)
        try:
            if s.chip is None:
                s.chip = t.Test(SourceFileLoader('tbchip', HERE + '/tb-chip.py').load_module().Cio(), lambda m: None)
                s.chip.cap = {p: s.chip.link_word(p) for p in (1, 3)}
            return any(s.chip.state(p) in (2, 3, 4, 5, 6) for p in (1, 3))
        except Exception: s.chip = None; return False
    def cable_state(s):                                         # the link state of ports 1 and 3 (read only), None for a failed read
        try:
            if s.chip is None:
                s.chip = t.Test(SourceFileLoader('tbchip', HERE + '/tb-chip.py').load_module().Cio(), lambda m: None)
                s.chip.cap = {p: s.chip.link_word(p) for p in (1, 3)}
            return tuple(s.chip.state(p) for p in (1, 3))
        except Exception: s.chip = None; return None
    def wake_msgs(s):                                           # the helper's messages waiting on WAKE_PORT (words), never blocks
        if s.sock is None:
            try:
                s.sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM); s.sock.setblocking(False); s.sock.bind(('', WAKE_PORT))
            except OSError as e: s.say('wake messages NOT heard: %s' % e); s.sock = False
        out = []
        while s.sock:
            try:
                m, frm = s.sock.recvfrom(512); m = m.decode(errors='replace').split()
                if len(m) in (2, 3) and m[0] == 'revive-mac':
                    if not s.word_counts(m, frm[0]): continue
                    s.mac_addr = frm[0]; m = m[:2]                # the Mac on the cable, as the network sees it
                out.append(m)
            except OSError: break
        return out
    # Whose word is it? (Mike, 2026-12-25: the MacBook Pro, no longer on the cable, kept saying "awake" / "asleep", and the
    # iMac took it for the MacBook Air on the cable.) The app adds the first 16 characters of the SHA-256 of each of the
    # Mac's Thunderbolt ids: "revive-mac awake <h>,<h>" ("-": it cannot read them; the test helper Revive Wake and apps
    # before that say none). The iMac sees the id of the Mac on its cable (cable_ids). A word with ids counts only from
    # that Mac. A word without ids counts as before, until the Mac on the cable has said one with its id: from then on a
    # word without one is from some other Mac's helper.
    def cable_ids(s):                                           # the ids of the Macs the stock driver lists on the cable now
        out = []
        for p in (1, 3):
            try:
                with open(s.root + '/sys/bus/thunderbolt/devices/0-%d/unique_id' % p) as f: i = f.read().strip().lower()
            except OSError: continue
            if i: out.append(i)
        return out
    def word_counts(s, m, frm):
        said = [h for h in m[2].split(',') if h] if len(m) == 3 and m[2] != '-' else []
        if said:
            if not s.mac_ids: return True                       # the Mac on the cable is not listed yet: nothing to compare with
            mine = [hashlib.sha256(i.replace('-', '').encode()).hexdigest()[:16] for i in s.mac_ids]
            if any(h in mine for h in said):
                if not s.id_word: s.id_word = True; s.say('  the Mac on the cable says its Thunderbolt id with its words: words without one no longer count')
                return True
            if frm not in s.strangers: s.strangers.add(frm); s.say('  a word from a Mac that is not on the Thunderbolt cable: ignored (said once per Mac)')
            return False
        if s.id_word:
            if frm not in s.strangers: s.strangers.add(frm); s.say('  a word without a Thunderbolt id, while the Mac on the cable says its own: ignored (said once per Mac)')
            return False
        return True
    def heard(s):                                               # WAKE_MSG: the Mac's last word, awake / asleep / None (no helper)
        if not WAKE_MSG: return None
        for m in s.wake_msgs():
            if len(m) != 2 or m[0] != 'revive-mac' or m[1] not in ('awake', 'asleep'): continue
            s.heard_at = s.now()
            if m[1] != s.mac_said:
                s.say('  the Mac says: %s' % m[1])
                if m[1] == 'awake' and s.mac_said == 'asleep': s.awake_news = True
            s.mac_said = m[1]
            try:                                                # for revive-lock-valid: the iMac's own lock screen only while the Mac
                with open(MAC_STATE + '.new', 'w') as f: f.write(m[1] + '\n')     # is locked or asleep (Mike, 2026-12-24), never
                os.replace(MAC_STATE + '.new', MAC_STATE)       # while it says awake. Written at every message (one every 30 s)
                if s.mac_addr:                                  # for revive-cable-busy: this Mac's app may connect over the
                    with open(MAC_STATE + '-addr.new', 'w') as f: f.write(s.mac_addr.replace('::ffff:', '') + '\n')   # network (display
                    os.replace(MAC_STATE + '-addr.new', MAC_STATE + '-addr')     # plus), every other Mac is told "busy"
            except OSError: pass
        return s.mac_said
    def woke_msg(s):                                            # an "awake" after "asleep" came (once)
        s.heard(); w = s.awake_news; s.awake_news = False; return w
    def wait_awake(s):                                          # the Mac said "asleep": no tries until it says "awake" (or goes)
        s.say('  the Mac is asleep: no tries until it says it is awake')
        s.asleep = True; a = s.now()
        while not s.stopping and s.heard() == 'asleep' and s.mac_here(): s.dim(); s.sleep(WATCH_EVERY)
        s.awake_news = False; s.tries = 0
        s.say('  waited %.0f s: %s' % (s.now() - a, 'stop' if s.stopping else 'the Mac is awake: next try at once' if s.mac_said != 'asleep' else 'the Mac is gone'))
    def asleep_watch(s, d):                                     # ASLEEP_WATCH: read only, until a change (woken) + WOKEN_S, or a stop
        s.say('  the Mac dropped the chip while its display was off: no new try, watching the cable link and the listing every %.1f s' % WATCH_EVERY)
        a = s.now(); last = None; woken = None; wait = WOKEN_S
        up = lambda v: (tuple(x in (2, 3, 4, 5, 6) for x in v[0]) if v[0] else None, v[1])   # (link up per port, listed)
        try: f = open(s.root + d + '/asleep-watch.txt', 'a', buffering=1)
        except OSError: f = None
        s.asleep = True; s.dim()
        while not s.stopping:
            s.dim()
            v = (s.cable_state(), s.mac_here()); w = s.now() - a
            line = '%s %6.1f link state port 1 %s port 3 %s, Mac listed %s' % (time.strftime('%T'), w, *(v[0] or ('?', '?')), 'yes' if v[1] else 'no')
            if f: print(line, file=f)
            if v != last: s.say('  watch %.1f s: link state port 1 %s port 3 %s, Mac listed %s' % (w, *(v[0] or ('?', '?')), 'yes' if v[1] else 'no'))
            if woken is None and s.heard() != 'asleep':     # listed again means nothing while the Mac says it sleeps
                (l0, m0), (l1, m1) = up(last) if last is not None else (None, False), up(v)
                rose = [p for p, b, c in zip((1, 3), l0 or (), l1 or ()) if not b and c] if w >= WATCH_SETTLE_S else []
                if rose or (not m0 and m1):
                    # the helper was heard and never said "asleep": the Mac did not sleep, it was shut down and starts now
                    # (2026-12-24 21:45: 60 s waited here, the picture came after the login). Then the try at once.
                    woken = s.now(); start = s.mac_said == 'awake'; wait = 0 if start else WOKEN_S
                    if start: s.mac_started()                   # START_HOLD_S: "at once" now means after the wait of a start
                    if start: s.started = woken
                    s.say('  watch: %s after %.1f s: next try %s'
                          % (' and '.join(['cable link up on port %d' % p for p in rose] + (['Mac listed again'] if not m0 and m1 else [])), w,
                             'at once (the Mac never said asleep: it starts)' if start else 'in %g s' % wait))
            last = v
            if woken is not None and s.now() - woken >= wait: break
            if s.woke_msg(): woken = s.now(); s.say('  watch: the Mac says it is awake after %.1f s: next try at once' % w); break
            s.sleep(WATCH_EVERY)
        if f: f.close()
        s.tries = 0                                             # the tries while asleep don't count for MAX_TRIES
        s.say('  watch over after %.0f s (%s)' % (s.now() - a, 'stop' if s.stopping else 'woken %.0f s ago' % (s.now() - woken)))
    # --- the iMac's screen dark while the Mac sleeps (ASLEEP_WATCH)
    def bl(s, v=None):
        try:
            if v is None: return int(open(s.root + BL).read().strip() or 0)
            with open(s.root + BL, 'w') as f: f.write('%d\n' % v)
        except (OSError, ValueError): return None
    def dim(s):
        if not ASLEEP_WATCH: return
        if s.dimmed is not None:
            if s.bl() not in (0, None): s.bl(0)                 # something lit it again (the picture session starting): dark again
            return
        v = s.bl()
        if v is None: return
        s.dimmed = v
        d = s.show_seen[0]                                      # only a first frame after this counts (run M: the one from
        if d:                                                   # before the sleep lit the screen again at once)
            try: s.show_seen = (d, os.path.getsize(s.root + d + '/tb-show.txt'))
            except OSError: pass
        try: open(s.root + SAVED_BL, 'w').write('%d\n' % v)
        except OSError: pass
        s.bl(0); s.say("  the Mac's display is off: the iMac's screen dark too (backlight 0, was %d)" % v)
    def undim(s, why):
        if s.dimmed is None: return
        v = s.dimmed; s.dimmed = None; s.asleep = False
        if s.bl() == 0: s.bl(v)
        try: os.remove(s.root + SAVED_BL)
        except OSError: pass
        s.say("  the iMac's screen lit again (backlight %d): %s" % (v, why))
    def first_frame(s):                                         # tb-show of this try: "first frame ... on the screen" (read on from where it was)
        d, at = s.show_seen
        if d is None: return False
        try:
            with open(s.root + d + '/tb-show.txt') as f: f.seek(at); new = f.read()
        except OSError: return False
        s.show_seen = (d, at + len(new))
        return 'first frame' in new and 'on the screen' in new
    def reload(s):                                              # the stock driver out and in, as between two tries
        for m in ('thunderbolt_net', 'thunderbolt'): t.sh('rmmod', m)
        for m in ('thunderbolt', 'thunderbolt_net'): t.sh('modprobe', m)
        return os.path.isdir(s.root + '/sys/module/thunderbolt')
    def mac_started(s):                                         # START_HOLD_S: a Mac that was off is back on the cable
        s.mac_on = s.hold_from = s.now(); s.word_at = None; s.holding = False
    def start_hold(s):                                          # True = no try now (see START_HOLD_S)
        if not START_HOLD_S or s.mac_on is None: return False
        s.heard()
        if s.heard_at >= s.mac_on:                              # a word since its start: its app or helper runs
            if s.word_at is None:
                s.word_at = s.now(); s.say('  the Mac said a word, it has started: its app gets %d s to connect by itself, then tries' % APP_START_S)
            if s.now() - s.word_at < APP_START_S: return True
            s.mac_on = None; s.say('  the app has not connected: tries from now'); return False
        if s.hold_from is None: return False                    # the one try after a wait is due
        if s.now() - s.hold_from >= START_HOLD_S:
            s.hold_from = None; s.say('  no word from the Mac for %d s (nobody logged in, or no app): one try' % START_HOLD_S); return False
        if not s.holding: s.holding = True; s.say('the Mac starts: no try for %d s, or until it says a word' % START_HOLD_S)
        return True
    def start_rehold(s):                                        # a try without a picture, the Mac still silent since its start
        if not START_HOLD_S or s.mac_on is None or s.heard_at >= s.mac_on: return
        s.hold_from = s.now(); s.holding = True; s.say('  still no word from the Mac since its start: the try after this one comes %d s later' % START_HOLD_S)
    def cable_mark(s, on):                                      # CABLE_MARK: a Mac is on the Thunderbolt cable, whatever the cable is used
        try:                                                    # for at this second (between display only and display plus it is neither
            if on:                                              # a screen nor a network link for a few seconds, and revive-cable-busy
                # told the Mac's own app "only with a cable"). In it: the Thunderbolt ids of that Mac, for revive-tb-id (the
                # Mac on the cable is known by its id, not by an address). They are only listed while the stock driver has
                # the chip, so they are kept from the last time they were.
                ids = s.cable_ids()
                if ids and ids != s.mac_ids:
                    other = bool(s.prev_ids) and not set(ids) & set(s.prev_ids)
                    s.mac_ids = s.prev_ids = ids
                    with open(CABLE_MARK + '.new', 'w') as f: f.write('\n'.join(ids) + '\n')
                    os.replace(CABLE_MARK + '.new', CABLE_MARK)
                    if other: s.other_mac()
                elif not os.path.exists(CABLE_MARK):
                    with open(CABLE_MARK + '.new', 'w') as f: f.write(''.join(i + '\n' for i in s.mac_ids))
                    os.replace(CABLE_MARK + '.new', CABLE_MARK)
            else:                                               # the Mac is gone: the next one may be another, so its ids are
                s.mac_ids = []; s.id_word = False               # read again before anything is believed (prev_ids: to tell)
                if os.path.exists(CABLE_MARK): os.remove(CABLE_MARK)
        except OSError: pass
    def other_mac(s):                                           # another Mac than before is on the cable: what the Mac before said
        s.say('another Mac than before is on the Thunderbolt cable: what the Mac before said (awake / asleep, its address) is forgotten')
        s.mac_said = None; s.mac_addr = None; s.id_word = False; s.strangers = set(); s.awake_news = False
        for f in (MAC_STATE, MAC_STATE + '-addr'):              # (a Mac that is only gone keeps its last word: a Mac that is
            try: os.remove(f)                                   # shut down is not locked, revive-lock-valid)
            except OSError: pass
    def starting(s): return s.started is not None and s.now() - s.started < START_S     # the Mac was shut down and is starting
    def plugged_unseen(s):                                      # run H 2026-12-23: a Mac plugged in after the stock driver loaded is never listed
        if not s.link_up():
            s.link_since = None; s.reloaded = False; s.down_since = s.down_since or s.now()
            if s.now() - s.down_since > OFF_S: s.was_off = True  # really off or unplugged, not the blink after a try
            return
        s.down_since = None
        if s.link_since is None and s.away:                     # the Mac was away (shut down, unplugged) and its cable link comes up:
            s.away = False; s.started = s.now()                 # it starts: reload after 3 s, short pauses
            s.say('the cable link is up after the Mac was away: it starts')
        if s.was_off: s.was_off = False; s.mac_started()        # (also after a restart shorter than GONE_S)
        s.link_since = s.link_since or s.now()
        after = START_RELOAD_S if s.starting() else RELOAD_S
        # while the Mac starts: again every START_RELOAD_EVERY_S until it is listed (early in its start it may not answer yet)
        again = s.reloaded and s.starting() and s.now() - s.reload_at > START_RELOAD_EVERY_S
        if (not s.reloaded and s.now() - s.link_since > after) or again:
            s.reloaded = True; s.reload_at = s.now()
            s.say('cable link up for %d s, but the stock driver does not list the Mac: stock driver reloaded (%s)' % (after, 'ok' if s.reload() else 'NOT back'))
    def kernel_error(s):
        r = t.sh('dmesg')
        return next((l for l in r.stdout.splitlines() if 'Oops:' in l or 'BUG:' in l), None)
    def drive_open(s):
        try: return 'a Mac has a drive of this iMac open over the Thunderbolt cable' if t.drives_open_on_cable() else None
        except t.Stop as e:
            if s.stopping: raise                                # a stop from outside, not an answer of smbstatus
            return str(e)
    def app_stream(s):                                          # display plus: the Revive Display app (Mac) is connected, for its picture
        try:                                                    # (revive-display-rx, port 47810; APP_PORTS),                           
            for f in ('/proc/net/tcp', '/proc/net/tcp6'):       # or was until APP_HOLD_S ago. Read from /proc, no process started: asked
                with open(f) as h:                              # every second while the picture is up.
                    for l in h.read().split('\n')[1:]:
                        c = l.split()
                        if len(c) > 3 and c[3] == '01' and c[1].rsplit(':', 1)[-1].upper() in APP_PORTS: s.app_seen = s.now(); return APP_UP
        except OSError: pass
        return APP_UP if s.app_seen is not None and s.now() - s.app_seen < APP_HOLD_S else None
    def disk_free_mb(s): return shutil.disk_usage(s.root + LOG_DIR).free >> 20
    def blocked(s):                                             # why no try may start now, or None (no process started while no Mac is there)
        if not s.mac_here(): return WAITING
        e = s.kernel_error()
        if e: s.fatal = 'error in the kernel log: ' + e.strip()[:160]; return s.fatal
        d = s.drive_open()
        if d: return d + ': no try'
        if APP_FIRST and s.app_stream(): return APP_UP + ': no try'
        if s.disk_free_mb() < 2048: return 'less than 2 GB free in %s: no try' % LOG_DIR
        return None
    def during(s):                                              # while the picture is up, every 10 s (each check starts a process);
        if s.dimmed is not None:
            if s.first_frame(): s.undim('the first frame is on the screen')
            else: s.dim()
        if APP_FIRST and s.app_stream(): s.last_during = APP_UP; return APP_UP
        if s.now() - s.checked < 10: return s.last_during       # in between the last answer (the 3-in-a-row rule asks again soon)
        s.checked = s.now()
        s.heard()                                               # keeps /run/revive-tb-mac fresh while the picture is up (revive-lock-valid)
        e = s.kernel_error()
        if e: s.fatal = 'error in the kernel log: ' + e.strip()[:160]; s.last_during = s.fatal; return s.fatal
        s.last_during = s.drive_open(); return s.last_during
    # --- one try
    def setup(s, cold):
        def it(x):
            x.endless = True; x.early = FAST; x.diag = not FAST; x.find_s = FIND_S; x.checks = s.during; x.stop_asked = lambda: s.stopping
            if cold and HIDE_COLD_MS: x.hide_ms = HIDE_COLD_MS; x.plug_at = max(n.PLUG_AT, HIDE_COLD_MS / 1000 + .5)
            if cold and TMU_HIDE_MS: x.tmu_ms = TMU_HIDE_MS
            if RETAKE: x.retake = True                            # every try: the round itself tells cold from warm (COLD_STEP_S)
            if cold and NO_HIDE_COLD: x.hide_ms = 0
            if cold and COLD_HIDE_PORTS: x.hide_ports = COLD_HIDE_PORTS
        return it
    def prune(s):
        while len(s.own) > KEEP:
            d = s.own.pop(0)
            if d.startswith(LOG_DIR + '/'): shutil.rmtree(s.root + d, ignore_errors=True)
        # Folders of earlier starts (2026-12-24: 161 of them, 7.3 GB, "less than 2 GB free: no try"): their picture recordings go,
        # all but the newest KEEP; the text logs stay.
        try: old = sorted(f for f in os.listdir(s.root + LOG_DIR) if os.path.isfile(s.root + LOG_DIR + '/' + f + '/picture.bin'))
        except OSError: old = []
        for f in old[:-KEEP]:
            try: os.remove(s.root + LOG_DIR + '/' + f + '/picture.bin')
            except OSError: pass
        if not n.KEEP_PICTURE:                                  # the installed system: the text logs of the newest 40 tries, this log 2 MB twice
            try: dirs = sorted(f for f in os.listdir(s.root + LOG_DIR) if f[:2] == '20' and os.path.isdir(s.root + LOG_DIR + '/' + f))
            except OSError: dirs = []
            for f in dirs[:-40]: shutil.rmtree(s.root + LOG_DIR + '/' + f, ignore_errors=True)
            try:
                if os.path.getsize(s.root + LOG) > 2 << 20: os.replace(s.root + LOG, s.root + LOG + '.1')
            except OSError: pass
    def one_try(s):
        cold = s.last_path is None or s.now() - s.last_path > COLD_S
        since = 'first try' if s.last_path is None else '%.0f s since the last path' % (s.now() - s.last_path)
        s.tries += 1; d = os.path.join(LOG_DIR, time.strftime('%Y-%m-%d-%H%M%S')); s.own.append(d); s.prune()
        os.makedirs(s.root + d, exist_ok=True)
        s.say('try %d of %d (%s%s), log in %s' % (s.tries, MAX_TRIES, since, ', long hiding' if cold and HIDE_COLD_MS else ', second hand-over if the time sync step says cold' if RETAKE else ', no hiding' if cold and NO_HIDE_COLD else ', hiding ports %s' % ' '.join(map(str, COLD_HIDE_PORTS)) if cold and COLD_HIDE_PORTS else ', hiding after the time sync' if cold and TMU_HIDE_MS else '', d))
        out = open(s.root + '/run/tb-number.log', 'w', buffering=1)
        def log(m):
            print(time.strftime('%H:%M:%S'), m, file=out)
            if 'display OFF' in m: s.dim()
            elif 'display ON again' in m: s.undim('the picture packets are back')
            if any(w in m for w in ('STOPPED', 'QUIET', 'NOT ', 'FOUND', 'round over', 'tb-show: ', 'Safe restart')): s.say('  ' + m.strip())
        s.fatal = s.last_during = None; s.checked = s.now(); a = s.now(); s.in_session = True; s.show_seen = (d, 0)
        try: x = s.session([n.parse_round(ROUND)], log, float('inf'), setup=s.setup(cold), show_wait=60, settle=0 if FAST else 1, pause=0 if FAST else 2, keep_every=2, keep_dir=d)
        finally:
            s.in_session = False; s.handlers(); out.close()
            try: shutil.copy(s.root + '/run/tb-number.log', s.root + d + '/tb-number.txt')
            except OSError: pass
        took = s.now() - a
        if x.outcome in ('wrong source', 'own') or x.found: s.last_path = s.now()      # found: also when a QUIET ended it (run H)
        return x, took
    # --- the loop
    def handlers(s):
        def bye(*_):
            s.stopping = True
            if s.in_session: raise t.Stop('stopped from outside')
        for g in (signal.SIGTERM, signal.SIGHUP, signal.SIGINT): signal.signal(g, bye)
    def wait(s, sec, until=None):                               # sleeps, but wakes for a stop (and when until() says so)
        end = s.now() + sec
        while not s.stopping and s.now() < end and not (until and until()): s.sleep(min(1, end - s.now()))
    def run(s):
        s.handlers(); s.fatal = None
        if not os.path.exists(s.root + os.environ['TEST_DRIVER']): s.say('NOT started: no test driver at %s (put.sh)' % os.environ['TEST_DRIVER']); return 2
        if not os.access(s.root + n.TB_SHOW, os.X_OK): s.say('NOT started: no %s (put.sh)' % n.TB_SHOW); return 2
        busy = t.sh('systemctl', 'is-active', 'tb-each', 'tb-show').stdout.split()
        if 'active' in busy: s.say('NOT started: a test (tb-each or tb-show) is running'); return 2
        s.say('START: tries in a row at most %d, then %g s pause; Mac must take the chip within %s s; source within %g s; AWAKE=%s TRAIN=%s, long hiding %s, FAST %s, ASLEEP_WATCH %s'
              % (MAX_TRIES, PAUSE_S, os.environ['TAKE_S'], FIND_S, os.environ['AWAKE'], os.environ['TRAIN'], '%d ms' % HIDE_COLD_MS if HIDE_COLD_MS else 'off', 'on' if FAST else 'off', 'on' if ASLEEP_WATCH else 'off'))
        code = 0
        try: code = s.loop()
        finally: s.cable_mark(False); s.undim('the program ends')
        s.say('END (code %d)' % code)
        return code
    def loop(s):
        code = 0
        while not s.stopping:
            why = s.blocked()
            if s.fatal: s.say('STOP: ' + s.fatal); code = 3; break
            if why == WAITING:
                s.plugged_unseen()
                s.gone = s.gone or s.now()
                if s.now() - s.gone > GONE_S: s.tries = 0; s.away = True; s.cable_mark(False); s.undim('the Mac is gone'); s.say(why, once=True)
                s.wait(.5); continue
            s.gone = None; s.link_since = None; s.reloaded = False; s.cable_mark(True)
            if why:
                if s.mac_on is not None and APP_UP in why: s.mac_on = None     # the app connected: the start is over
                s.heard(); s.say(why, once=True); s.wait(5); continue     # heard(): the Mac's word stays fresh in display plus too
            if s.start_hold(): s.wait(1); continue
            if s.heard() == 'asleep': s.wait_awake(); continue
            if s.tries >= MAX_TRIES:
                p = START_PAUSE_S if s.starting() else WOKEN_S if s.asleep else PAUSE_S     # while the Mac sleeps: the pause of a watch, not 5 minutes;
                                                                    # while it starts: short, the login window must not be missed
                s.say('%d tries without a picture: pause of %g s%s (ends early when the Mac goes away)' % (s.tries, p, ', the Mac asleep' if s.asleep else ''))
                s.wait(p, lambda: not s.mac_here() or s.woke_msg()); s.tries = 0; continue
            x, took = s.one_try()
            if s.stopping: s.say('stopped from outside, everything put back'); break
            if x.quiet and (x.cable_gone or x.dark_quiet) and x.found:     # QUIET from a pulled cable, or while the Mac's display was off: not a stop
                if not x.dark_quiet: s.gone_ends = [g for g in s.gone_ends if s.now() - g < GONE_TWICE_S] + [s.now()]   # after "dark": an orderly shut-down, not counted
                if len(s.gone_ends) >= 2: s.say('STOP: QUIET with the cable gone twice within %d min (a Mac that keeps restarting looks the same)' % (GONE_TWICE_S // 60)); code = 3; break
                s.say('  picture was up for %.0f s, ended: QUIET, but %s: cable gone, waiting for the Mac' % (took, 'the chip reset or the cable link was gone' if x.cable_gone else 'the Mac\'s display was off'))
                if took > GOOD_S: s.tries = 0
                if ASLEEP_WATCH and x.dark_quiet: s.asleep_watch(s.own[-1]); continue
                s.wait(5); continue
            if x.quiet and ASLEEP_WATCH and s.asleep:            # a try while the Mac sleeps: it went into deeper sleep mid-try (run N,
                s.asleep_quiets = [g for g in s.asleep_quiets if s.now() - g < GONE_TWICE_S] + [s.now()]    # 20:56:46: Maintenance Sleep, QUIET 3 s later)
                if len(s.asleep_quiets) >= ASLEEP_QUIET_MAX: s.say('STOP: QUIET %d times within %d min while the Mac sleeps' % (ASLEEP_QUIET_MAX, GONE_TWICE_S // 60)); code = 3; break
                s.say('  QUIET while the Mac sleeps (%d of %d within %d min): the Mac went into deeper sleep, not a stop' % (len(s.asleep_quiets), ASLEEP_QUIET_MAX, GONE_TWICE_S // 60))
                s.asleep_watch(s.own[-1]); continue
            if x.quiet: s.say('STOP: QUIET, messages stuck or not answered (the stop of the runs)'); code = 3; break
            if s.fatal: s.say('STOP: ' + s.fatal); code = 3; break
            if x.stopped:
                if any(w in x.stopped for w in NOT_HERE):
                    # no Mac there: not a try that counts. 2026-12-24 22:00: the Mac shut down out of display plus, the stock
                    # driver kept listing it, four of these in 16 s, and the 300 s pause slept through the Mac's start.
                    s.say('  not handed over: %s' % x.stopped)
                    if NOT_HERE[0] in x.stopped: s.tries -= 1; s.away = True
                    if s.mac_here() and not s.link_up() and s.now() - s.stale_at > 60:
                        s.stale_at = s.now()
                        s.say('  the Mac is still listed, but the cable link is down: stock driver reloaded (%s)' % ('ok' if s.reload() else 'NOT back'))
                    s.wait(5); continue
                s.say('STOP: %s' % x.stopped); code = 3; break
            if x.outcome == 'own':
                s.say('  picture was up for %.0f s, ended: %s' % (took, x.end_why))
                if took > GOOD_S: s.tries = 0
                if ASLEEP_WATCH and (getattr(x, 'dark', 0) or getattr(x, 'idle', False)) and any(str(x.end_why).startswith(w) for w in DROPS):
                    s.asleep_watch(s.own[-1]); continue
                s.wait(5)                                      # then again if the Mac is still or again there
            else:
                s.say('  %s after %.0f s: next try at once' % (x.outcome or 'no result', took))
                s.start_rehold()
        return code

if __name__ == '__main__':
    if os.geteuid(): print('as root only'); sys.exit(2)
    sys.exit(Display().run())
