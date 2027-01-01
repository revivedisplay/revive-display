#!/usr/bin/env python3
# cleanup.py: ON iMac3, as root, only when tb-display (or a test) was killed and could not clean up itself (2026-12-24 14:28:
# systemd killed tb-display after 120 s, the picture still running). Does what the end of session() in tb-number-test.py does,
# with the same code: tb-show stopped (normal screen back), the driver's timed answers ended, test driver out, chip taken back,
# stock driver in, AWAKE's power setting put back. Needs /run/tb-number-test.py, tb-pin-test.py and tb-chip.py (display.sh start).
#   i 'python3 /run/cleanup.py'
import os, sys, time
from importlib.machinery import SourceFileLoader
sys.dont_write_bytecode = True
log = lambda m: print(time.strftime('%H:%M:%S'), m, flush=True)
h = lambda v: 'no answer' if v is None else '%08x' % v
if os.geteuid(): log('as root only'); sys.exit(2)
busy = [u for u in ('tb-display', 'tb-each') if os.system('systemctl is-active -q ' + u) == 0]
if busy: log('NOT done: %s still running (stop it first)' % ' '.join(busy)); sys.exit(2)
n = SourceFileLoader('tbnum', '/run/tb-number-test.py').load_module(); t = n.t
x = n.Number(SourceFileLoader('tbchip', '/run/tb-chip.py').load_module().Cio(), log)
x.cap = {p: x.link_word(p) for p in (1, 2, 3, 4)}
cable = [p for p in (1, 3) if x.state(p) in (2, 3, 4, 5, 6)] or [1]
x.lanes = (cable[0], cable[0] + 1)
log('router before: ' + ' '.join(map(h, x.router())) + '; cable port %d' % cable[0])
r = t.sh('systemctl', 'stop', 'tb-show'); log('tb-show stopped: %s' % (r.stderr.strip() or 'yes'))
over = x.quiet_down() if os.path.exists(n.DBG + 'halt') else True; log('timed answers ended: %s' % ('yes' if over else 'NO'))
if not over: log('test driver NOT taken out: a timed answer still runs. Safe restart needed'); sys.exit(1)
if os.path.exists(n.TX): log('test driver out: %s' % (t.sh('rmmod', 'thunderbolt').stderr.strip() or 'yes'))
try:
    if not os.path.isdir('/sys/module/thunderbolt'):
        for p in (11, 12): x.x.write(n.PORT, p, 0, t.CHIP)
        x.x.write(n.SWITCH, 0, 0, t.CHIP); x.x.write(n.SWITCH, 0, 4, 0x020000ff); x.take_back()
        x.x.write(n.SWITCH, 0, 0, t.CHIP); x.x.write(n.SWITCH, 0, 4, 0x020000ff); x.inputs(False)
        log('inputs: %s %s' % tuple(h(x.x.read(n.PORT, p, t.DP)) for p in (11, 12)))
    else: log('a thunderbolt driver is still loaded: chip left as it is')
except Exception as e: log('chip NOT taken back (%s): switch the iMac off and on' % e)
os.path.exists(t.BLOCK) and os.remove(t.BLOCK)
for m in ('thunderbolt', 'thunderbolt_net'): t.sh('modprobe', m)
log('driver back: %s' % os.path.isdir('/sys/module/thunderbolt'))
try:                                                        # AWAKE kept the host interface powered (power/control auto > on)
    with open('/sys/bus/pci/devices/0000:07:00.0/power/control', 'w') as f: f.write('auto')
    log('AWAKE: power/control back to auto')
except OSError as e: log('AWAKE: NOT put back (%s): a restart puts it back' % e)
log('router after: ' + ' '.join(map(h, x.router())))
