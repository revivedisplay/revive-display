#!/usr/bin/env python3
# tb-display-imac1: iMac1 (2017 27" 5K, Thunderbolt 3 chip 15d3) as the Mac's Thunderbolt display by itself, from its start on.
# Installed and started by test-driver/display-imac1.sh install (unit revive-tb-display-imac1). Log: /var/log/revive-tb/tb-display.log.
#
# It uses tb-display.py's one try (one session of tb-number-test.py with no time limit) with iMac1's settings (tests 5 to 24,
# runs/2026-12-24-imac1/diary.txt). What is different from iMac3:
#   - After the Mac has had iMac1's chip, iMac1's own Thunderbolt driver gets no answer from it any more (tests 21b to 23:
#     registers, control messages, PCI resets and D3hot don't change that), and after a hand-over the Mac did not take, the
#     Mac's end of the cable stays down (test 24). Only a restart of iMac1 brings both back. So: ONE try per start of iMac1,
#     and when it is over (Mac asleep, cable pulled, no picture) iMac1 restarts itself the safe way and waits for the Mac again.
#   - No second hand-over in a try (RETAKE=0) and no early end (FAST=0): the timing of the tests.
# What it does after iMac1 started:
#   1. Nothing at all if /var/lib/revive-tb/off exists, or if it stopped itself for good (see 5.).
#   2. Waits for a Mac on the cable (the stock driver lists it), no drive of iMac1 open on a Mac, no error in the kernel log.
#   3. After tries without a picture it first waits (WAITS below), so that a Mac that gives no picture doesn't make iMac1
#      restart again and again. A Mac that goes away and comes back (woken, plugged in again) ends the wait.
#   4. One try. The picture stays up with no time limit; the Mac's display going off and on is handled inside the try.
#   5. Stops for good (file STATE says why; delete it to start again) when messages got stuck (QUIET) without the cable or
#      the Mac's display as the reason, when the kernel logged an error, or when the cable link went twice within 10 minutes
#      less than a minute after the picture came: a Mac that crashes and restarts looks like that, and it must not be handed
#      the chip again and again.
#   6. Then, unless nothing was handed over: safe restart of iMac1 (sync, read-only, restart). After a stop for good too, once,
#      so that iMac1 is the normal Revive Display again.
# Settings: the environment of the unit (SIZE=2560x1440@55 is the default: 55 pictures a second, about 20 of 1440 lines a
# picture repaired; SIZE=2560x1440@60s: 60 a second, about 47 lines), everything else as tb-display.py / tb-number-test.py.
import json, os, signal, sys, time
from importlib.machinery import SourceFileLoader
sys.dont_write_bytecode = True
HERE = os.path.dirname(os.path.abspath(__file__))
OFF, STATE = '/var/lib/revive-tb/off', '/var/lib/revive-tb/imac1-state.json'
IMAC1 = dict(ROUND='200:15d3', CHIP='15d38086', HOME_WORD='0602c505', DP_OUT='11', DP_IN='9 10', HIDE_PORTS='9 10', LANES_OFF_S='.005',
             SINKS='10f:22', HIDE_MS='2500', PLUG_AT='4.5', SIZE='2560x1440@55', NO_KEEP='1', BACK_WORD3='1', TAKE_S='10', DRIVER_WAIT_S='3',
             RETAKE='0', FAST='0', WAKE_MSG='0', TEST_DRIVER='/var/lib/revive-tb/tb-screen.ko',
             # A Mac whose display has slept for some minutes takes the chip but does not answer the plug message (2026-12-24 22:08:
             # "no picture source within 25 s"; after 1.5 min of display sleep it still did). Ending the try there means a restart and
             # then tries further and further apart, and nothing tells iMac1 when the Mac's display wakes. So the try waits for the
             # source instead, with the plug message repeated as always, for up to FIND_S (12 hours); tb-show waits as long.
             FIND_S='43200', SHOW_ENV='TB_SHOW_TAKE=1')
for k, v in IMAC1.items(): os.environ.setdefault(k, v)
os.environ.setdefault('RETAKE_PLUG_S', os.environ['PLUG_AT'])
D = SourceFileLoader('tbdisplay', HERE + '/tb-display.py').load_module()
WAITS = (0, 0, 60, 300, 900, 3600)                         # seconds before a try, by the number of tries in a row without a picture
GOOD_S, TWICE_S = 60, 600
MIN_UP_S = 30                                               # no try earlier after iMac1's start (the tests began 30 s or more after it)

# While the Mac's picture is up, the screen is tb-show's. The Mac's app, reaching iMac1 over the network, would take it three ways:
#  - its picture "always wins" on Revive Display (seen 2026-12-24 21:57: the app's stream of 3 frames ended the Thunderbolt picture);
#  - its "screen asleep" puts a black picture of iMac1's own on the panel (revive-blank). Seen 2026-12-24 21:25: that one was up
#    when the Mac's first frame came, so tb-show left the panel alone and only counted frames;
#  - its "screen awake" then starts iMac1's picture session (the lock screen), which was on the panel for 50 min (Mike saw it).
# So from FOUND on these units cannot start: each has a drop-in "ConditionPathExists=!/run/revive-tb/hold" (display-imac1.sh
# install; "systemctl mask --runtime" does nothing for units in /etc), the ones running are stopped, the stream's port is closed,
# and tb-show takes the panel again by itself (TB_SHOW_TAKE=1). Keyboard, mouse, camera and sound for the Mac go on as before.
HOLD_FLAG = '/run/revive-tb/hold'
HELD = ('revive-display-rx.socket', 'revive-capture.service', 'revive-blank.service', 'revive-cover.service', 'revive-screen-deep.timer')
def hold(on):
    if on:
        os.makedirs(os.path.dirname(HOLD_FLAG), exist_ok=True); open(HOLD_FLAG, 'w').close()
        D.t.sh('systemctl', 'stop', *HELD)
        D.t.sh('systemctl', 'kill', '--signal=SIGTERM', 'revive-display-rx@*.service')
    else:
        try: os.remove(HOLD_FLAG)
        except OSError: pass
        D.t.sh('systemctl', 'start', HELD[0]); D.t.sh('sh', '-c', D.n.BACK)     # the picture session again, as after tb-show
def panel():                                                # who has the panel (the kernel's list of screen users): the truth, where
    try:                                                    # tb-show's count of frames is not (it also counts with no screen)
        m = [l.split()[0] for l in open('/sys/kernel/debug/dri/0/clients') if len(l.split()) > 3 and l.split()[3] == 'y']
    except OSError: return None
    m = [c for c in m if c != 'systemd-logind'] or m
    return m[0] if m else 'nobody'
def cable_drive():                                          # a drive (disk image) of iMac1 open from a Mac on the cable's network
    r = D.t.sh('smbstatus', '-L')                           # (10.47.0.x): only that one is cut by a hand-over. One opened over
    if r.returncode: raise D.t.Stop('cannot tell whether a drive is open: ' + r.stderr.strip())     # Ethernet or Wi-Fi stays.
    pids = {l.split()[0] for l in r.stdout.splitlines() if '.dmg' in l and l.split()[0].isdigit()}
    if not pids: return False
    return any(l.split() and l.split()[0] in pids and '10.47.0.' in l for l in D.t.sh('smbstatus', '-p').stdout.splitlines())
def kept_level():                                           # revive-brightness keeps the level here (never 0)
    try: v = int(open('/var/lib/reviveos/brightness').read().strip())
    except (OSError, ValueError): v = 0
    return v if 0 < v <= 100 else 75
class Imac1(D.Display):
    held = False; found_at = None; panel_at = 0; panel_is = ''
    def say(s, m, once=False):
        super().say(m, once)
        if 'FOUND' in m and not s.held: s.held = True; s.found_at = s.now(); hold(True); super().say("  the app's network picture and the HDMI fallback held off while the Mac's picture is up")
    def during(s):                                          # the picture path has been up for a minute: the count of tries without a picture
        if s.found_at is not None and s.now() - s.found_at > GOOD_S:    # starts again (kept at once: the try may end in a restart from outside)
            s.found_at = None; st = load(); st['fails'] = 0; save(st)
        if s.held and s.now() - s.panel_at >= 5:            # every 5 s: who has the panel, said when it changes
            s.panel_at = s.now(); p = panel()
            if p != s.panel_is:
                s.panel_is = p
                D.Display.say(s, "  PANEL: the Mac's picture is on it (tb-show has the panel)" if p == 'tb-show' else
                              "  PANEL: the Mac's picture is NOT on it: %s has the panel (no frame yet with the Mac's display off, or it was taken)" % p)
        return super().during()
    def dim(s):                                             # dark already when the Mac's display goes off (the app told iMac1 that the Mac
        first = s.dimmed is None                            # sleeps, seen 2026-12-24 22:02: "was 0"): light it at the kept level afterwards,
        super().dim()                                       # not at 0, or the Mac's picture would come back onto a dark screen
        if first and s.dimmed == 0: s.dimmed = kept_level()
    def drive_open(s):
        try: return 'a Mac has a drive of this iMac open over the cable' if cable_drive() else None
        except D.t.Stop as e:
            if s.stopping: raise
            return str(e)

# The cable link on one lane (ONE_LANE, tb-pin-test.py). 2026-12-24 23:24: from one hand-over on, the second lane never came up
# again; the link dropped and started again every 2 s, through restarts of iMac1, and the Mac was never listed. So while iMac1
# waits for a Mac: after 12 s the lanes are watched for 3 s, and where the first lane comes up and drops and the second never
# comes up, the second is switched off (its lane-off bit, gone with the next restart) and the try runs on the first lane alone.
# With ONE_LANE set from outside (imac1.env) the second lane goes off at once, at every start.
LANE = dict(at=None, done=False)
def one_lane_watch(d):
    if LANE['done']: return
    LANE['at'] = LANE['at'] or d.now()
    forced = bool(os.environ.get('ONE_LANE'))
    if not forced and d.now() - LANE['at'] < 12: return
    try:
        c = D.t.Test(SourceFileLoader('tbchip', HERE + '/tb-chip.py').load_module().Cio(), lambda m: None)
        c.cap = {p: c.link_word(p) for p in (1, 2, 3, 4)}
        if forced:
            c.second_off(); LANE['done'] = True; d.say('  ONE_LANE: the second cable lane is off, the link runs on the first lane alone'); return
        seen = {p: set() for p in (1, 2, 3, 4)}; a = time.monotonic()
        while time.monotonic() - a < 3:
            for p in seen: seen[p].add(c.state(p))
            time.sleep(.05)
        for p in (1, 3):
            if 2 in seen[p] and 7 in seen[p] and not seen[p + 1] & {2, 3, 4, 5, 6}:
                c.change(p + 1, 0, D.t.LANE_OFF); os.environ['ONE_LANE'] = '1'; LANE['done'] = True
                d.say('  the cable link keeps dropping: lane %d comes up, lane %d never does. Lane %d off: the link runs on lane %d alone (ONE_LANE)' % (p, p + 1, p + 1, p))
                return
        LANE['at'] = d.now() + 18                           # nothing found: again in 30 s
    except Exception as e:
        d.say('  the lanes could not be watched: %s' % e, once=True); LANE['at'] = d.now() + 18

def load():
    try: return json.load(open(STATE))
    except (OSError, ValueError): return {}
def save(st):
    with open(STATE + '.tmp', 'w') as f: json.dump(st, f)
    os.replace(STATE + '.tmp', STATE)
def restart(d, why):
    d.say('RESTART of iMac1 (%s)' % why)
    os.sync()
    for c in 'ub':
        try: open('/proc/sysrq-trigger', 'w').write(c)
        except OSError as e: d.say('restart NOT done: %s' % e); return
        time.sleep(1)

def main():
    d = Imac1(session=lambda *a, **k: D.n.session(*a, **dict(k, show_wait=float(os.environ['FIND_S']) + 60))); st = load(); d.handlers(); d.fatal = None
    if os.path.exists(OFF): d.say('imac1: switched off (%s is there): nothing done' % OFF); return 0
    if st.get('stopped'): d.say('imac1: stopped for good earlier (%s): nothing done. Delete %s to start again' % (st['stopped'], STATE)); return 0
    if not os.path.exists(os.environ['TEST_DRIVER']): d.say('imac1: NOT started: no test driver at %s' % os.environ['TEST_DRIVER']); return 2
    if not os.access(D.n.TB_SHOW, os.X_OK): d.say('imac1: NOT started: no %s' % D.n.TB_SHOW); return 2
    fails = int(st.get('fails', 0)); wait = WAITS[min(fails, len(WAITS) - 1)]
    d.say('imac1 START: %s, tries in a row without a picture so far: %d, so %d s before the try' % (os.environ['SIZE'], fails, wait))
    a = d.now(); seen = away = False
    while not d.stopping:                                   # 2. and 3.
        if os.path.exists(OFF): d.say('imac1: switched off now: nothing done'); return 0
        why = d.blocked()
        if d.fatal: st['stopped'] = d.fatal; save(st); d.say('imac1 STOP for good: ' + d.fatal); return 3
        if why == D.WAITING:
            if seen and not away: away = True; d.say('  the Mac went away')
            one_lane_watch(d)
            d.plugged_unseen(); d.say(why, once=True); d.wait(.5); continue
        d.link_since = None; d.reloaded = False
        if why: d.say(why, once=True); d.wait(5); continue
        if away: d.say('  the Mac is back: the try now'); break
        seen = True
        if d.now() - a >= wait and float(open('/proc/uptime').read().split()[0]) >= MIN_UP_S: break
        d.say('waiting %d s before the try (a Mac that goes away and comes back ends the wait)' % wait, once=True); d.wait(1)
    if d.stopping: d.say('imac1: stopped from outside before a try: nothing was handed over'); return 0
    try: x, took = d.one_try()
    finally:
        d.undim('the try is over')
        if d.held: hold(False)
    good = bool(x.found) and took > GOOD_S
    st['fails'] = 0 if good else fails + 1
    why = x.end_why or x.outcome or x.stopped or 'no result'
    d.say('imac1: the try is over after %.0f s: %s%s' % (took, why, ', QUIET' if x.quiet else ''))
    cable = bool(x.cable_gone) or str(x.end_why or '').startswith('the cable link is gone')
    if x.found and not good and cable:
        st['short'] = [g for g in st.get('short', []) if time.time() - g < TWICE_S] + [time.time()]
        if len(st['short']) >= 2: st['stopped'] = 'the cable link went twice within %d min, each time less than %d s after the picture came' % (TWICE_S // 60, GOOD_S)
    if x.quiet and not (x.found and (x.cable_gone or x.dark_quiet)): st['stopped'] = 'QUIET: messages stuck or not answered'
    if d.fatal: st['stopped'] = d.fatal
    if x.stopped and not any(w in x.stopped for w in D.NOT_HERE) and not d.stopping: st['stopped'] = str(x.stopped)[:200]
    save(st)
    if st.get('stopped'): d.say('imac1 STOP for good: %s. Delete %s to start again' % (st['stopped'], STATE))
    if d.stopping: d.say('imac1: stopped from outside. If the Mac had the chip, iMac1 needs a restart before its own Thunderbolt works again'); return 0
    d.wait(6)                                               # the stock driver lists a Mac about 5.5 s after it is back
    if os.path.isdir('/sys/bus/thunderbolt/devices/0-0') and d.mac_here() and not x.found and x.outcome != 'not taken':
        d.say('imac1: nothing was handed over and the Mac is still listed: no restart, the unit starts again'); return 75
    restart(d, 'after a try the chip and the cable link only come back with a restart')
    return 0

if __name__ == '__main__':
    if os.geteuid(): print('as root only'); sys.exit(2)
    sys.exit(main())
