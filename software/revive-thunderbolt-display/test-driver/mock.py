import importlib.machinery as m,os,signal,sys
signal.alarm(60); sys.dont_write_bytecode=True
os.chdir('software/revive-thunderbolt-display')
n=m.SourceFileLoader('n','tb-number-test.py').load_module(); t=n.t
class F:
    def __init__(s):
        s.t=0.;s.go=None;s.bad=[];s.nums=set();s.r={(2,0,i):0 for i in range(0x140)}
        s.r.update({(2,0,0):t.CHIP,(2,0,1):t.HOME,(2,0,3):1<<31,(1,5,n.MAIL_IN):0})
        for p in range(1,5): s.r[1,p,1]=0x36;s.r[1,p,0x36]=0x100;s.r[1,p,0x37]=0x08180018 if p<3 else 0x1c180018
    def clock(s): s.t+=1e-6; return s.t
    def sleep(s,d): s.t+=d
    def step(s):
        s.t+=3e-5
        if s.r[1,1,0x37]>>14&1: s.go=None; s.r[2,0,1]=t.HOME
        elif s.go and s.t-s.go>9e-3: s.r[2,0,1]|=1<<20; s.r[2,0,0x20]=7; s.go=None
    def read(s,*k): s.step(); return s.r.get(k)
    def write(s,c,p,i,v):
        s.step(); s.r[c,p,i]=v
        if (c,p,i) not in [(2,0,j) for j in range(5)]+[(1,1,0x37),(1,2,0x37)]: s.bad.append((c,p,i))
        if (c,i)==(2,0): s.nums.add(hex(v))
        if (c,i)==(2,3) and t.upstream(s.r[2,0,1])!=5: s.go=s.t
        return True
f=F();L=[];x=n.Number(f,L.append,f.sleep,f.clock);x.check();x.mail=0
x.round('15d3',0x15d38086,.008,0x20); assert f.r[2,0,4]==0x200000ff; f.write(2,0,0,t.CHIP); x.take_back(); print(L[-3:],f.nums)
assert any('20:0000' in l for l in L) and not f.bad and f.r[2,0,0]==t.CHIP and f.r[2,0,1]==t.HOME
# a Mac that never takes the chip: the round ends TAKE_S after letting go, not after the whole round time
assert n.TAKE_S==10
class Never(F):
    def write(s,c,p,i,v): r=F.write(s,c,p,i,v); s.go=None; return r
n.TAKE_S=.3; f=Never();L=[];x=n.Number(f,L.append,f.sleep,f.clock);x.check();x.mail=0
a=f.t; x.round('0b26',0x0b268086,.2,0x20,sec=600); n.TAKE_S=10
assert any('did not take the chip within 0.3 s' in l for l in L) and f.t-a<5 and any('Mac has it: no' in l for l in L),(f.t-a,L[-4:])
assert not any('NOT taken' in l or 'STOPPED' in l or 'QUIET' in l for l in L)     # run-series goes on with the next try
# the stop: a message stuck for 1 ms, or one not acknowledged: both cable lanes off, nothing written or logged before that
import tempfile
with tempfile.TemporaryDirectory() as d:
    n.DBG=d+'/'
    def now(v): open(d+'/now','w').write(v)
    def case(first,second,cut):
        f=F();E=[];x=n.Number(f,lambda m:E.append(m),f.sleep,f.clock);x.check();E.clear();w=f.write
        f.write=lambda c,p,i,v:(E.append((c,p,i,v>>14&1)),w(c,p,i,v))[1]
        now(first); a=x.alive(); f.t+=.002; now(second); b=x.alive() if a else a
        assert b==(not cut) and x.quiet==cut,(first,second,a,b)
        assert (E[:2]==[(1,1,0x37,1),(1,2,0x37,1)] and 'QUIET' in E[2]) if cut else E==[],E
    case('0 0 0 5 5','0 0 0 6 6',False)             # all well
    case('1 0 0 6 5','1 0 0 7 6',False)             # one waiting, but they do go out
    case('3 0 0 67 64','3 0 0 67 64',True)          # stuck, as on 2026-12-23
    case('0 0 0 5 5','0 1 0 6 5',True)              # gone out, not acknowledged
    case('0 0 0 5 5','0 0 1 6 5',True)              # no room
# before unloading: lanes off, then the timed answers told to end, then waited for
import threading
with tempfile.TemporaryDirectory() as d:
    n.DBG=d+'/'; f=F();L=[];x=n.Number(f,L.append,f.sleep,f.clock);x.check(); seen=[]
    def job(what):
        while not os.path.exists(d+'/halt'): threading.Event().wait(.005)
        threading.Event().wait(.05); seen.append((what,f.r[1,1,0x37]>>14&1,f.r[1,2,0x37]>>14&1))
    x.spawn(job,'pin'); assert not seen and x.quiet_down() and seen==[('pin',1,1)],(seen,L)
# the message log is copied to disk during the run, and once more at the end with the picture
with tempfile.TemporaryDirectory() as d, tempfile.TemporaryDirectory() as k:
    n.DBG=d+'/'; n.KEEP_DIR=k; open(d+'/log','w').write('one\n'); stop=threading.Event(); kd,th=n.keeper(stop,.01)
    threading.Event().wait(.1); assert open(kd+'/log.txt').read()=='one\n'
    open(d+'/log','w').write('one\ntwo\n'); open(d+'/picture','wb').write(b'px'); stop.set(); th.join(2)
    assert not th.is_alive() and open(kd+'/log.txt').read()=='one\ntwo\n' and open(kd+'/picture.bin','rb').read()==b'px'
# register snapshots: one per new SET_LINK, none without one
with tempfile.TemporaryDirectory() as d:
    n.DBG=d+'/'; f=F();L=[];x=n.Number(f,L.append,f.sleep,f.clock);x.check()
    x.link_started(); assert not any('REGS' in l for l in L)
    open(d+'/links','w').write('1\n'); x.link_started(); x.link_started(); assert sum('REGS at SET_LINK 1' in l for l in L)==1
    open(d+'/links','w').write('2\n'); x.link_started(); r=[l for l in L if 'REGS' in l]
    assert len(r)==2 and ' 5:' in r[1] and ' 25:' in r[1] and ' 26:' not in r[1] and 'port 10 39:' in r[1] and 'port 1 a:' in r[1],r
# the driver's training answers (screen.c, compiled with the machine's C compiler): which messages go out, and when
import subprocess,shutil
src=open('test-driver/screen.c').read()
def fn(a,b): i=src.index(a); return src[i:src.index(b,i)]
cc=shutil.which('cc') or shutil.which('clang') or shutil.which('gcc'); assert cc,'no C compiler for the training check'
prog=r"""#include <stdio.h>
#include <stdbool.h>
#include <stdint.h>
#include <assert.h>
typedef uint8_t u8; typedef uint32_t u32; typedef uint64_t u64; typedef long long ktime_t;
#define SCR_SYNC_PDF 5
#define SCR_SYNCS 9
static struct { u32 q[32]; u8 qpdf[32]; unsigned qh; u32 link, links; int train; bool sync, only_link, due, sync_wait; u64 sync_from, pdf[16], bytes; ktime_t due_at; u8 due_lanes, due_data; int dark; unsigned darks; bool power_down, log_all; ktime_t power_at; } scr;
static ktime_t T; static int acks;
#define READ_ONCE(x) (x)
#define WRITE_ONCE(x,v) ((x)=(v))
#define max(a,b) ((a)>(b)?(a):(b))
#define smp_wmb()
#define scr_log(...) ((void)0)
static ktime_t ktime_get(void){return T;} static ktime_t ktime_add_ms(ktime_t t,int m){return t+m*1000LL;} static bool ktime_before(ktime_t a,ktime_t b){return a<b;}
static void scr_tx32(u8 p,u32 v){assert(p==3&&!v);acks++;}
"""+fn("static void scr_queue(","static void scr_aux_reply(")+fn("static void scr_set_config(","static int scr_aux_thread(")+r"""
static void mode(int train,bool sync,bool only){scr.train=train;scr.sync=sync;scr.only_link=only;}
static int no1d(void){for(unsigned i=0;i<scr.qh;i++)if((scr.q[i%32]>>16&0x7f)==0x1d)return 0;return 1;}
int main(void){ const u32 L4=0x0001195a,L2=0x0001157e,OFF=0x00010015;
 mode(-1,0,0); scr_set_config(L4); T=500000; scr_trained(T); assert(acks==1&&!scr.qh&&scr.links==1);        /* none: only the ACK */
 mode(10,0,1); T=1000000; scr_set_config(L4); scr_trained(T+9999); assert(acks==2&&!scr.qh);             /* link:10 */
 scr_trained(T+10000); scr_trained(T+20000); assert(scr.qh==1&&scr.q[0]==0x00011900&&scr.qpdf[0]==2&&no1d());
 T+=126000; scr_set_config(L4); T+=5000; scr_set_config(L2); scr_trained(T+9999); assert(scr.qh==1);    /* a newer SET_LINK replaces */
 scr_trained(T+10000); assert(scr.qh==2&&scr.q[1]==0x00011500&&no1d()); scr_trained(T+99999); assert(scr.qh==2);
 T+=126000; scr_set_config(L4); scr_set_config(OFF); scr_trained(T+99999); assert(scr.qh==2&&acks==6&&scr.links==5); /* link off: nothing */
 mode(0,0,1); scr_set_config(L4); scr_trained(T); assert(scr.qh==3&&scr.q[2]==0x00011900&&no1d());       /* link:0 = at once */
 mode(0,0,0); scr_set_config(L4); scr_trained(T); assert(scr.qh==5&&scr.q[3]==0x0f1d1900&&scr.q[4]==0x00011900); /* the old way still there */
 /* display off: SET_POWER 2, then SET_LINK 0 lanes within 1 s (run H); a SET_LINK with lanes ends it */
 T=5000000; scr_set_config(0x02081931); assert(!scr.dark&&scr.power_down&&scr_own_ok()); T+=1200; scr_set_config(0x00010015);
 assert(scr.dark==1&&scr.darks==1&&!scr_own_ok()&&!scr_lost_counts(1)&&scr_lost_counts(2)&&scr.log_all);
 scr_set_config(0x00010015); assert(scr.dark==1&&scr.darks==1);                                   /* again 0 lanes: stays off, counted once */
 scr_set_config(0x0001195a); assert(!scr.dark&&scr_own_ok()&&scr_lost_counts(1)&&scr.log_all);    /* lanes again: on, still logging all */
 T+=2000000; scr_set_config(0x02081931); T+=1500000; scr_set_config(0x00010015); assert(!scr.dark); /* 1.5 s later: not display off */
 scr_set_config(0x00010015); assert(!scr.dark);                                                     /* 0 lanes without SET_POWER 2 */
 scr_set_config(0x02081931); scr_set_config(0x000971ed); scr_set_config(0x00010015); assert(!scr.dark); /* something in between */
 puts("TRAINING OK"); }"""
with tempfile.TemporaryDirectory() as d:
    open(d+'/t.c','w').write(prog); r=subprocess.run([cc,'-Wall','-Wno-unused','-o',d+'/t',d+'/t.c'],capture_output=True,text=True); assert not r.returncode,r.stderr
    r=subprocess.run([d+'/t'],capture_output=True,text=True,timeout=10); assert r.stdout.strip()=='TRAINING OK',(r.stdout,r.stderr)
# tb-show (SHOW=1): its unit runs beside the driver's threads, and whatever way it ends, the normal screen comes back
c=n.show_cmd('/var/log/revive-tb/x',80); a=' '.join(c)
assert c[:3]==['systemd-run','-q','--unit=tb-show'] and 'CPUAffinity=0 1' in c and 'RuntimeMaxSec=200' in c and c[-7:-2]==['/var/lib/revive-tb/tb-show','--size','1280x720','--wait','80'],c
assert 'StandardOutput=append:/var/log/revive-tb/x/tb-show.txt' in c and any(x.startswith('ExecStopPost=-/bin/sh -c "') for x in c),a
with tempfile.TemporaryDirectory() as d:
    for tool,code in (('pgrep','exit $PGREP'),('chvt','echo chvt $1 >> '+d+'/did'),('systemctl','echo systemctl "$@" >> '+d+'/did')):
        open(d+'/'+tool,'w').write('#!/bin/sh\n'+code+'\n'); os.chmod(d+'/'+tool,0o755)
    def back(pg):
        if os.path.exists(d+'/did'): os.remove(d+'/did')
        r=subprocess.run(['/bin/sh','-c',n.BACK],env={'PATH':d+':/usr/bin:/bin','PGREP':pg},capture_output=True,text=True); assert not r.returncode,r.stderr
        return open(d+'/did').read() if os.path.exists(d+'/did') else ''
    assert back('1')=='chvt 1\nsystemctl --no-block start revive-display.service\n'   # no network picture: the screen back
    assert back('0')==''                                                               # a network or HDMI picture shows: left alone
# CPU_FREE: other tasks, interrupts and unbound work onto CPUs 0-1, and everything put back afterwards
with tempfile.TemporaryDirectory() as d:
    for i,v in ((1,'0-3'),(9,'2'),(40,'3')): os.makedirs(d+'/proc/irq/%d'%i); open(d+'/proc/irq/%d/smp_affinity_list'%i,'w').write(v+'\n')
    os.makedirs(d+'/sys/devices/virtual/workqueue'); open(d+'/sys/devices/virtual/workqueue/cpumask','w').write('f\n')
    os.chmod(d+'/proc/irq/9/smp_affinity_list',0o444)                          # one that can't be moved
    calls=[]; sh=t.sh; t.sh=lambda *a:(calls.append(a),subprocess.CompletedProcess(a,0,'',''))[1]; n.ROOT=d; L=[]
    try:
        b=n.cpus_free(L.append)
        assert open(d+'/proc/irq/1/smp_affinity_list').read()=='0-1' and open(d+'/proc/irq/40/smp_affinity_list').read()=='0-1'
        assert open(d+'/sys/devices/virtual/workqueue/cpumask').read()=='3' and 'moved: 3, not movable: 1' in L[-1],L
        assert calls==[('systemctl','set-property','--runtime',sl,'AllowedCPUs=0-1') for sl in n.SLICES],calls
        calls.clear(); n.cpus_back(b,L.append)
        assert [open(d+'/proc/irq/%d/smp_affinity_list'%i).read() for i in (1,40)]==['0-3','3'] and open(d+'/sys/devices/virtual/workqueue/cpumask').read()=='f'
        assert calls==[('systemctl','set-property','--runtime',sl,'AllowedCPUs=') for sl in n.SLICES] and L[-1]=='CPU_FREE: put back (0 not)',(calls,L)
    finally: t.sh=sh; n.ROOT=''
assert n.show_cmd('/k',80)[-2:]==['--keep','/k']
for v,want in ((None,True),('',True),('1',True),('0',False)):        # AWAKE: on unless AWAKE=0
    e=dict(os.environ); e.pop('AWAKE',None)
    if v is not None: e['AWAKE']=v
    o=subprocess.run([sys.executable,'-c','import os;from importlib.machinery import SourceFileLoader as L;print(L("n","tb-number-test.py").load_module().AWAKE)'],env=e,capture_output=True,text=True)
    assert o.stdout.strip()==str(want),(v,o.stdout,o.stderr[-300:])
# AWAKE: cpu_dma_latency 0 held, ASPM off and runtime PM on along the path to the NHI, all put back (also what a half-done start changed)
with tempfile.TemporaryDirectory() as d:
    os.makedirs(d+'/dev'); open(d+'/dev/cpu_dma_latency','wb').close()
    devs=['0000:00:1c.4','0000:05:00.0','0000:06:00.0','0000:07:00.0']; p=d+'/sys/devices/pci0000:00'
    for i,x in enumerate(devs):
        p+='/'+x; os.makedirs(p+'/power'); open(p+'/power/control','w').write('auto\n' if i==3 else 'on\n')
        c=bytearray(256); c[0x34]=0x40; c[0x40]=0x01; c[0x41]=0x60; c[0x60]=0x10; c[0x70]=0x43 if i==1 else 0x40; open(p+'/config','wb').write(bytes(c))
        if i==2: os.makedirs(p+'/link'); open(p+'/link/l1_aspm','w').write('1\n'); open(p+'/link/l0s_aspm','w').write('0\n')
    os.makedirs(d+'/sys/bus/pci/devices')
    for i,x in enumerate(devs): os.symlink(d+'/sys/devices/pci0000:00/'+'/'.join(devs[:i+1]),d+'/sys/bus/pci/devices/'+x)
    P=lambda i:d+'/sys/devices/pci0000:00/'+'/'.join(devs[:i+1])
    n.ROOT=d; L=[]
    try:
        assert n.pci_path()==devs,n.pci_path()
        b={'fd':None,'files':[],'lnk':[]}; n.awake_on(L.append,b)
        assert open(d+'/dev/cpu_dma_latency','rb').read()==b'\0\0\0\0' and b['fd'] is not None
        assert open(P(3)+'/power/control').read()=='on' and open(P(2)+'/link/l1_aspm').read()=='0' and open(P(2)+'/link/l0s_aspm').read()=='0\n'
        assert open(P(1)+'/config','rb').read()[0x70]==0x40 and len(b['lnk'])==1 and 'ASPM bits cleared directly: 1' in L[-1] and '0000:00:1c.4 > ' in L[-1],L
        n.awake_off(b,L.append)
        assert open(P(3)+'/power/control').read()=='auto' and open(P(2)+'/link/l1_aspm').read()=='1' and open(P(1)+'/config','rb').read()[0x70]==0x43
        assert L[-1]=='AWAKE: put back (0 not)',L
        try: os.fstat(b['fd']); raise AssertionError('cpu_dma_latency still open')
        except OSError: pass
    finally: n.ROOT=''
# tb-show's log can't break the clean-up: bad bytes or no file give a line, never an exception
with tempfile.TemporaryDirectory() as d:
    open(d+'/s.txt','wb').write(b'one\ntwo \x86\xff\nthree\n'); assert n.show_tail(d+'/s.txt')=='one | two \ufffd\ufffd | three'
    assert n.show_tail(d+'/none.txt').startswith('not readable')
# tb-display.py, the parts in tb-number-test.py: an early wrong source ends the round when the Mac switches port 11 on
class Wrong(F):
    took=None
    def step(s):
        F.step(s)
        if s.r[2,0,1]>>20&7 and s.took is None: s.took=s.t
        if s.took is not None and s.t-s.took>.5: s.r[1,11,0x39]=0xc009044f
f=Wrong(); f.r.update({(1,p,0x39):0x44f for p in (10,11,12)}); L=[]; x=n.Number(f,L.append,f.sleep,f.clock); x.check(); x.mail=0
x.early=True; x.diag=False; a=f.t; x.round('0b26',0x0b268086,.2,0x20,sec=600)
assert x.outcome=='wrong source' and f.t-a<5 and any('wrong source [11] (early)' in l for l in L),(x.outcome,f.t-a,L[-3:])
# endless: the picture stays until a reason comes (here: the cable link goes away after 30 s), no time limit
class Pull(Wrong):
    def step(s):
        F.step(s)
        if s.r[2,0,1]>>20&7 and s.took is None: s.took=s.t
        if s.took is not None and s.t-s.took>30: s.r[1,1,0x37]&=~(15<<26)
f=Pull(); f.r.update({(1,10,0x39):0xc009044f,(1,11,0x39):0x44f,(1,12,0x39):0x44f}); L=[]; x=n.Number(f,L.append,f.sleep,f.clock); x.check(); x.mail=0
x.endless=x.early=True; x.diag=False; x.found=x.kept=True; a=f.t; x.round('0b26',0x0b268086,.2,0x20,sec=float('inf'))
assert 'cable link is gone' in (x.end_why or '') and 30<f.t-a<33,(x.end_why,f.t-a,L[-3:])
# still_up's other reasons: the Mac lets go, port 10 off, tb-show gone, no packets for 3 s, none at all for 15 s, the extra checks
with tempfile.TemporaryDirectory() as d:
    n.DBG=d+'/'; f=F(); f.r.update({(1,10,0x39):0xc009044f}); x=n.Number(f,[].append,f.sleep,f.clock); x.check(); f.r[2,0,1]=t.HOME&~0x3f00|1<<8|1<<20
    cnt=lambda b: open(d+'/count','w').write('kind 1: 5 messages out 7 in 7 no room 0 unanswered 0  bytes %d bad 0 kept 0'%b)
    cnt(0); assert x.still_up() is None; f.t+=14; assert x.still_up() is None; f.t+=2; assert x.still_up()=='no picture packets within 15 s'
    x.last_bytes=None; cnt(0); x.still_up(); cnt(100); assert x.still_up() is None; f.t+=2.9; assert x.still_up() is None; f.t+=.2
    assert x.still_up()=='the picture stopped (no packets for 3 s)'
    x.last_bytes=None; x.checks=lambda:'a Mac has a drive of this iMac open'; assert x.still_up()=='a Mac has a drive of this iMac open'; x.checks=None
    x.show_pid=999999999; x.keep_dir=d; open(d+'/tb-show.txt','w').write('end: the packets stopped\n'); assert x.still_up()=='tb-show ended: end: the packets stopped'; x.show_pid=None
    f.r[1,10,0x39]=0x44f; assert x.still_up()=='the Mac switched the picture off (port 10)'
    f.r[2,0,1]=t.HOME; assert x.still_up().startswith('the Mac let go of the chip')
assert 'RuntimeMaxSec=infinity' in n.show_cmd('/k',60,True) and 'RuntimeMaxSec=180' in n.show_cmd('/k',60)
# tb-display.py's loop, with a fake session and clock: retries at once, picture without a time limit, the limit of tries in a row,
# the stock driver's 5.3 s before it sees the Mac again (does not count as "gone"), and the stops
os.environ['TAKE_S']='3'; os.environ.update(RETAKE='0',FAST='0',ASLEEP_WATCH='0',WAKE_MSG='0')   # on by default since 2026-12-24; the checks below switch each on themselves
D=m.SourceFileLoader('d','tb-display.py').load_module()
assert D.n.TAKE_S==3 and D.n.HIDE_MS==300 and D.n.CYCLE==1.5 and D.n.SCREEN and D.n.SHOW and D.n.AWAKE and D.n.TRAIN=='link:10' and D.n.DRIVER=='/run/tb-screen.ko'
STARTS=[]; BLS=[]
class FX:
    def __init__(s,**k): s.outcome=s.end_why=s.stopped=None; s.quiet=s.cable_gone=s.dark_quiet=s.found=False; s.hide_ms=300; s.plug_at=2; s.__dict__.update(k)
RELOADS=[]
def play(results, mac=lambda T:True, stop_at=None, fatal_at=None, cable=lambda T:(6,7), watch_dir=None, msgs=None):
    with tempfile.TemporaryDirectory() as d:
        for p_ in ('run/reviveos/backlight','var/log/revive-tb','var/lib/revive-tb'): os.makedirs(d+'/'+p_)
        open(d+D.BL,'w').write('75\n')
        open(d+'/run/tb-screen.ko','w').close(); open(d+'/var/lib/revive-tb/tb-show','w').close(); os.chmod(d+'/var/lib/revive-tb/tb-show',0o755)
        T=[0.]; seen=[]; back=[-99.]
        def sess(rounds,log,sec,setup=None,**k):
            x=FX(); setup(x); seen.append((x.endless,x.early,x.diag,x.hide_ms,k['keep_dir'],sec)); STARTS.append(T[0])
            r=dict(results.pop(0)) if results else {'outcome':'not taken','took':8}
            if r.pop('frame_before',False):                     # the picture was up before the display went off (run M)
                open(d+k['keep_dir']+'/tb-show.txt','a').write('12:00:00 first frame 1280 x 720: on the screen\n'); x.checks()
            for m_ in r.pop('logs',()): log(m_)
            if r.get('frame_before_seen'): r.pop('frame_before_seen'); x.checks(); BLS.append(open(d+D.BL).read().strip())                 # e.g. "display OFF" from tb-number-test.py during the try
            BLS.append(open(d+D.BL).read().strip())
            if r.pop('frame',False):                            # tb-show puts the first frame up, the next check sees it
                open(d+k['keep_dir']+'/tb-show.txt','a').write('12:00:00 first frame 1280 x 720: on the screen\n'); x.checks(); BLS.append(open(d+D.BL).read().strip())
            T[0]+=r.pop('took'); back[0]=T[0]; x.__dict__.update(r)
            if fatal_at is not None and len(seen)==fatal_at: x_.fatal='error in the kernel log: BUG: test'
            log('  round over: '+str(x.outcome)); return x
        class Dsp(D.Display):
            def mac_here(s): return mac(T[0]) and T[0]-back[0]>5.3
            def kernel_error(s): return None
            def drive_open(s): return None
            def disk_free_mb(s): return 9999
            def cable_state(s): return cable(T[0])
            def link_up(s): return any(v in (2,3,4,5,6) for v in cable(T[0]))
            def reload(s): RELOADS.append(T[0]); return True     # never the real rmmod / modprobe
            def wake_msgs(s):                                   # msgs: [(time, 'awake'|'asleep')], each heard once from its time on
                out=[]
                while msgs and msgs[0][0]<=T[0]: out.append(['revive-mac',msgs.pop(0)[1]])
                return out
        def slp(v):
            T[0]+=v
            if stop_at and T[0]>=stop_at: x_.stopping=True
        x_=Dsp(session=sess,sleep=slp,now=lambda:T[0],root=d)
        sh=t.sh; t.sh=lambda *a:subprocess.CompletedProcess(a,0,'inactive\ninactive\n','')
        try: code=x_.run()
        finally: t.sh=sh
        BLS.append(open(d+D.BL).read().strip()); BLS.append(os.path.exists(d+D.SAVED_BL))
        if watch_dir is not None:
            import glob; watch_dir[:]=[open(f).read() for f in sorted(glob.glob(d+'/var/log/revive-tb/*/asleep-watch.txt'))]
        return code,open(d+'/var/log/revive-tb/tb-display.log').read(),seen
code,log,seen=play([{'outcome':'wrong source','took':9},{'outcome':'own','end_why':'the Mac let go of the chip (router word 1 00030505)','took':3600}],
                   mac=lambda T:not 3620<T<3700,stop_at=3780)
assert code==0 and 'try 1 of 4 (first try' in log and 'wrong source after 9 s: next try at once' in log,log
assert 'try 2 of 4 (6 s since the last path' in log and 'picture was up for 3600 s, ended: the Mac let go' in log,log
assert log.count('waiting for a Mac on the cable')==1 and 'try 1 of 4 (' in log.split('waiting for a Mac')[1],log   # gone for 80 s: count from 1
assert all(e and not ea and dg and s_==float('inf') for e,ea,dg,h_,k_,s_ in seen) and seen[0][4].startswith('/var/log/revive-tb/'),seen   # FAST off: run G's timing
assert all(h_==300 for *_,h_,k_,s_ in seen)                     # long hiding off by default
code,log,seen=play([],stop_at=200)                              # the Mac never takes it: 4 tries, then the pause, not a 5th try
assert 'try 4 of 4' in log and 'try 5' not in log and '4 tries without a picture: pause of 300 s' in log and 'END (code 0)' in log,log
code,log,_=play([{'outcome':'quiet','quiet':True,'took':5}])
assert code==3 and 'STOP: QUIET' in log and 'try 2' not in log,log
code,log,_=play([{'stopped':'needs exactly one Thunderbolt cable to a Mac, found 0','took':1},{'stopped':'the Mac tried to change the firmware (mailbox 30000000)','took':4}])
assert code==3 and 'not handed over: needs exactly one' in log and 'STOP: the Mac tried to change the firmware' in log,log
# 2026-12-24 22:00: the Mac shut down out of display plus and stayed listed: "found 0" does not count as a try (no 300 s pause),
# and the stock driver is reloaded once to clear the stale listing (cable link down)
NO={'stopped':'needs exactly one Thunderbolt cable to a Mac, found 0','took':1}
del RELOADS[:]
code,log,_=play([dict(NO) for _ in range(6)]+[{'outcome':'own','end_why':'x','took':30}],mac=lambda T:True,cable=lambda T:(7,7),stop_at=60)
assert log.count('not handed over')==6 and log.count('try 1 of 4')==7 and 'pause of' not in log.split('round over: own')[0],log   # none of the six counted
code,log,_=play([{'outcome':'own','end_why':'error in the kernel log: BUG: test','took':50}],fatal_at=1)
assert code==3 and 'STOP: error in the kernel log' in log and 'try 2' not in log,log
D.HIDE_COLD_MS=4000; code,log,seen=play([{'outcome':'wrong source','took':9},{'outcome':'wrong source','took':9}],stop_at=60)
assert [h_ for *_,h_,k_,s_ in seen][:2]==[4000,300] and 'long hiding' in log.split('\n')[1],(seen,log); D.HIDE_COLD_MS=0
D.FAST=True; code,log,seen=play([{'outcome':'wrong source','took':9}],stop_at=30); D.FAST=False
assert seen[0][1] and not seen[0][2] and 'FAST on' in log,(seen,log)
# one missed read (None) and one odd read of router word 1 (a chip reset) while the picture is up: it stays up; only the cable
# pull (the same reason 3 times in a row, 100 ms apart) ends it
class Miss(Pull):
    odd=None
    def read(s,*k):
        v=F.read(s,*k)
        if s.took is not None and s.t-s.took>10:
            if s.odd is None: s.odd=[(1,1,0x37),(2,0,1),'reset']
            if s.odd and s.odd[0]==k: s.odd.pop(0); return None
            if s.odd and s.odd[0]=='reset' and k==(2,0,1): s.odd.pop(0); return t.HOME
        return v
f=Miss(); f.r.update({(1,10,0x39):0xc009044f,(1,11,0x39):0x44f,(1,12,0x39):0x44f}); L=[]; x=n.Number(f,L.append,f.sleep,f.clock); x.check(); x.mail=0
x.endless=True; x.diag=False; x.found=x.kept=True; a=f.t; su=x.still_up; once=[0]
def still_up():                                                 # and once a missed read inside still_up() itself, at about 12 s
    if f.took is not None and f.t-f.took>12 and not once[0]: once[0]=1; return 'the Mac let go of the chip (router word 1 no answer)'
    return su()
x.still_up=still_up; x.round('0b26',0x0b268086,.2,0x20,sec=float('inf'))
assert any('maybe over (1 of 3): the Mac let go of the chip (router word 1 no answer)' in l for l in L),L
assert f.odd==[] and 'cable link is gone' in (x.end_why or '') and 30<f.t-a<32 and not any('dropped the chip' in l for l in L),(f.odd,x.end_why,f.t-a,L[-6:])
assert sum('maybe over (1 of 3)' in l for l in L)>=1 and not any('round over' in l and 'cable' not in l for l in L),L[-6:]
# QUIET with a pulled cable (run H, 2026-12-23 11:51:58, the exact sequence of its log): port 10 cleared, router words 2, 3, 4 and
# word 1 back to the chip's own (reset), one message unanswered: "cable gone"; the lanes are still the first thing written
with tempfile.TemporaryDirectory() as d:
    n.DBG=d+'/'; open(d+'/now','w').write('0 0 0 3530 3530')
    class H(Pull):
        def step(s):
            F.step(s)
            if s.r[2,0,1]>>20&7 and s.took is None: s.took=s.t
            if s.took is not None and s.t-s.took>20 and not getattr(s,'pulled',0):
                s.pulled=1; s.r.update({(1,10,0x39):0x44f,(1,10,0x3a):0,(1,10,0x3c):5,(1,10,0x3e):0,(1,10,0x3f):0,(2,0,2):0,(2,0,3):0,(2,0,4):0x0200000a,(2,0,1):t.HOME,(1,1,4):0x03c00000})
                open(d+'/now','w').write('0 1 0 3552 3532')
    f=H(); f.r.update({(1,10,0x39):0xc009044f,(1,11,0x39):0x44f,(1,12,0x39):0x44f,(1,1,4):0x03c0000e}); E=[]
    x=n.Number(f,E.append,f.sleep,f.clock); x.check(); x.mail=0; w=f.write
    x.endless=True; x.diag=False; x.found=x.kept=True; x.round('0b26',0x0b268086,.2,0x20,sec=float('inf'))
    q=[l for l in E if 'QUIET read before the cut' in l]
    assert x.quiet and x.cable_gone and x.outcome=='quiet' and q and 'CABLE GONE (chip reset)' in q[0] and 'word 1 00030505, word 4 0200000a, cable link state 2' in q[0],(E[-4:])
    # the other three cases straight on alive(): link gone only; no reset and link up; nothing readable
    def quiet(setup):
        f=F(); x=n.Number(f,[].append,f.sleep,f.clock); x.check(); x.show('0b26',0x20) if False else None; x.ver_shown=0x20
        f.r[2,0,1]=t.HOME&~0x3f00|1<<8|1<<20; f.r[2,0,4]=0x200000ff; open(d+'/now','w').write('0 0 0 5 5'); x.alive()
        setup(f); W=[]; ww=f.write; f.write=lambda c,p,i,v:(W.append((c,p,i)),ww(c,p,i,v))[1]
        open(d+'/now','w').write('0 1 0 6 5'); L=[]; x.log=L.append; assert x.alive() is False and x.quiet
        assert W[:2]==[(1,1,0x37),(1,2,0x37)] and f.r[1,1,0x37]>>14&1,W       # cut as before: the lanes are the first writes
        return x.cable_gone,[l for l in L if 'read before' in l][0]
    g,l=quiet(lambda f:f.r.__setitem__((1,1,0x37),f.r[1,1,0x37]&~(15<<26)|1<<26)); assert g and 'CABLE GONE (link gone)' in l and 'state 1' in l,l
    g,l=quiet(lambda f:None); assert not g and 'a real QUIET' in l and 'state 2' in l,l
    class Dead(F):
        def read(s,*k): return None if s.dead and k in ((2,0,1),(2,0,4),(1,1,0x37)) else F.read(s,*k)
    f=Dead(); f.dead=False; x=n.Number(f,[].append,f.sleep,f.clock); x.check(); x.ver_shown=0x20; f.dead=True; L=[]; x.log=L.append
    open(d+'/now','w').write('0 1 0 6 5'); assert x.alive() is False and not x.cable_gone and 'word 1 no answer, word 4 no answer, cable link state None: no reset' in [l for l in L if 'read before' in l][0],L
# the program: one "cable gone" QUIET = the picture ends and it waits; a second within 10 min = stop for good; 10 min apart = goes on
G={'outcome':'quiet','quiet':True,'cable_gone':True,'found':True}
code,log,_=play([dict(G,took=120),{'outcome':'own','end_why':'x','took':30}],stop_at=400)
assert code==0 and 'cable gone, waiting for the Mac' in log and 'try 2 of 4' in log,log
code,log,_=play([dict(G,took=120),dict(G,took=200)])
assert code==3 and 'STOP: QUIET with the cable gone twice within 10 min' in log,log
code,log,_=play([dict(G,took=120),dict(G,took=700),{'outcome':'own','end_why':'x','took':30}],stop_at=1200)
assert code==0 and log.count('cable gone, waiting for the Mac')==2 and 'STOP' not in log,log
code,log,_=play([{'outcome':'quiet','quiet':True,'cable_gone':False,'found':True,'took':120}])
assert code==3 and 'STOP: QUIET, messages stuck' in log,log
# a Mac plugged in after the stock driver loaded (run H): the link is up but it isn't listed; after 20 s one reload, then found
with tempfile.TemporaryDirectory() as d:
    for p_ in ('run','var/log/revive-tb','var/lib/revive-tb'): os.makedirs(d+'/'+p_)
    open(d+'/run/tb-screen.ko','w').close(); open(d+'/var/lib/revive-tb/tb-show','w').close(); os.chmod(d+'/var/lib/revive-tb/tb-show',0o755)
    T=[0.]; R=[]
    class Dsp(D.Display):
        def mac_here(s): return bool(R) and T[0]-R[0]>5.3
        def link_up(s): return T[0]>10
        def reload(s): R.append(T[0]); return True
        def kernel_error(s): return None
        def drive_open(s): return None
        def disk_free_mb(s): return 9999
    def sess(rounds,log,sec,setup=None,**k): x=FX(); setup(x); x.outcome='own'; x.end_why='x'; T[0]+=30; x_.stopping=True; return x
    x_=Dsp(session=sess,sleep=lambda v:T.__setitem__(0,T[0]+v),now=lambda:T[0],root=d)
    sh=t.sh; t.sh=lambda *a:subprocess.CompletedProcess(a,0,'inactive\ninactive\n','')
    try: x_.run()
    finally: t.sh=sh
    log=open(d+'/var/log/revive-tb/tb-display.log').read()
    assert len(R)==1 and 30<R[0]<32 and 'stock driver reloaded (ok)' in log and 'try 1 of 4' in log,(R,log)
# display off (the driver's "dark", run H's sleep): the picture checks wait, the chip and cable checks don't; QUIET then ends it like a
# pulled cable; without "dark" before it a QUIET stays a stop
with tempfile.TemporaryDirectory() as d:
    n.DBG=d+'/'; f=F(); f.r.update({(1,10,0x39):0xc009044f}); x=n.Number(f,[].append,f.sleep,f.clock); x.check(); f.r[2,0,1]=t.HOME&~0x3f00|1<<8|1<<20
    L=[]; x.log=L.append; dk=lambda v:open(d+'/dark','w').write('dark %d times 1\n'%v)
    cnt=lambda b: open(d+'/count','w').write('kind 1: 5 messages out 7 in 7 no room 0 unanswered 0  bytes %d bad 0 kept 0'%b)
    cnt(100); x.still_up(); cnt(200); assert x.still_up() is None
    dk(1); f.r[1,10,0x39]=0x44f; assert x.still_up() is None and any('display OFF' in l for l in L),L    # port 10 off, no packets: fine
    f.t+=600; assert x.still_up() is None                                        # ten minutes dark, no time limit
    dk(0); assert x.still_up() is None and any('display ON again' in l for l in L); f.t+=9; assert x.still_up() is None
    f.t+=1.5; assert x.still_up()=='the Mac switched the picture off (port 10)'  # 10 s after "on" without a picture: as before
    dk(1); x.still_up(); f.r[1,1,0x37]&=~(15<<26); assert x.still_up().startswith('the cable link is gone')   # cable pulled while dark
    f.r[1,1,0x37]|=2<<26; f.r[2,0,1]=t.HOME; assert x.still_up().startswith('the Mac let go of the chip')     # chip reset while dark
    def q(dark):
        f=F(); x=n.Number(f,[].append,f.sleep,f.clock); x.check(); x.ver_shown=0x20; f.r[2,0,1]=t.HOME&~0x3f00|1<<8|1<<20; f.r[2,0,4]=0x200000ff
        open(d+'/now','w').write('0 0 0 5 5'); x.alive(); dk(dark); open(d+'/now','w').write('0 1 0 6 5'); L=[]; x.log=L.append
        assert x.alive() is False and x.quiet and f.r[1,1,0x37]>>14&1; return x,[l for l in L if 'read before' in l][0]
    x,l=q(1); assert x.dark_quiet and not x.cable_gone and 'display was OFF' in l,l
    x,l=q(0); assert not x.dark_quiet and not x.cable_gone and 'a real QUIET' in l,l
# display asleep without "dark" (run I, pmset displaysleepnow): picture packets (kind 1) stop, idle packets (kind 2) go on: the picture
# checks wait, no time limit; picture packets back: on again, 10 s grace; the idle packets stop too: the normal end; cable still checked
with tempfile.TemporaryDirectory() as d:
    n.DBG=d+'/'; f=F(); f.r.update({(1,10,0x39):0xc009044f}); x=n.Number(f,[].append,f.sleep,f.clock); x.check(); f.r[2,0,1]=t.HOME&~0x3f00|1<<8|1<<20
    L=[]; x.log=L.append; open(d+'/dark','w').write('dark 0 times 0\n'); K=[10,1,100]
    def cnt(a=0,b=0):
        K[0]+=a; K[1]+=b; K[2]+=a*100+b*16
        open(d+'/count','w').write('kind 1: %d  kind 2: %d  kind 3: 4  messages out 7 in 7 no room 0 unanswered 0  bytes %d bad 0 kept 0'%tuple(K))
    def step(a=0,b=0,dt=1): f.t+=dt; cnt(a,b); return x.still_up()
    cnt(); x.still_up(); assert step(5,1) is None and step(5,1) is None                 # the picture
    f.r[1,10,0x39]=0x44f                                                                 # port 10 off: the Mac's display asleep
    assert step(0,900,.3)=='the Mac switched the picture off (port 10)'                  # (picture packets 0.3 s ago: not idle yet)
    assert step(0,900)=='the Mac switched the picture off (port 10)'                     # 1.3 s: not yet
    assert step(0,900) is None and any('display OFF: picture packets stopped' in l for l in L),L   # 2.3 s: idle
    for i in range(600): assert step(0,900) is None                                       # ten minutes idle, no time limit
    f.r[1,1,0x37]&=~(15<<26); assert step(0,900).startswith('the cable link is gone'); f.r[1,1,0x37]|=2<<26   # cable still checked
    f.r[2,0,1]=t.HOME; assert step(0,900).startswith('the Mac let go of the chip'); f.r[2,0,1]=t.HOME&~0x3f00|1<<8|1<<20   # chip too
    assert step(5,1) is None and any('display ON again: picture packets are back' in l for l in L),L
    assert step(0,0,8) is None and step(0,0,2.5)=='the Mac switched the picture off (port 10)'   # 10 s grace, then as before
    f.r[1,10,0x39]=0xc009044f; assert step(5,1) is None
    for i in range(3): assert step(0,900) is None                                         # idle again
    assert x.idle and step(0,0) is None and step(0,0) is None and not x.idle and any('idle packets stopped too' in l for l in L),L
    assert step(0,0,1.2)=='the picture stopped (no packets for 3 s)'                       # 3.2 s after the last idle packet
    x.idle=False; x.k1=x.k2=None; x.last_bytes=None; L.clear(); cnt(); x.still_up()      # idle packets alone, the picture packets standing:
    assert step(0,0) is None and step(0,0) is None and not any('display OFF' in l for l in L)   # nothing moves: not idle
code,log,_=play([{'outcome':'quiet','quiet':True,'dark_quiet':True,'found':True,'took':300},{'outcome':'own','end_why':'x','took':30}],stop_at=500)
assert code==0 and "the Mac's display was off: cable gone, waiting for the Mac" in log and 'try 2 of 4 (6 s since the last path' in log,log
code,log,_=play([{'outcome':'quiet','quiet':True,'cable_gone':True,'found':True,'took':100},{'outcome':'quiet','quiet':True,'dark_quiet':True,'cable_gone':True,'found':True,'took':100}],stop_at=400)
assert code==0 and 'twice within 10 min' not in log and log.count('cable gone, waiting for the Mac')==2,log   # after "dark": not counted
code,log,_=play([{'outcome':'quiet','quiet':True,'dark_quiet':True,'found':True,'took':100}]*3+[{'outcome':'own','end_why':'x','took':30}],stop_at=800)
assert code==0 and 'twice within 10 min' not in log and log.count("the Mac's display was off: cable gone")==3,log   # three in 10 min: goes on
code,log,_=play([{'outcome':'quiet','quiet':True,'cable_gone':True,'found':True,'took':100},{'outcome':'quiet','quiet':True,'cable_gone':True,'found':True,'took':100}])
assert code==3 and 'twice within 10 min' in log,log                   # without "dark": counted as before
# ASLEEP_WATCH (run J): the Mac drops the chip while its display is off: no new try, read-only watch every 0.5 s, the next try 60 s
# after the first change (after 10 s of settling); off: the next try at once
DROP={'outcome':'own','end_why':'the Mac dropped the chip','dark':1,'found':True,'took':100}
D.ASLEEP_WATCH=True
try:
    del STARTS[:]; W=[]                                                  # the drop at 100; the stock driver lists the Mac again at 105.5
    code,log,_=play([DROP,{'outcome':'own','end_why':'x','took':30}],cable=lambda T:(7,7),stop_at=300,watch_dir=W)
    assert code==0 and 'no new try, watching' in log and 'Mac listed again after 5.5 s' in log and 'next try in 60 s' in log and 'woken 60 s ago' in log,log
    assert len(STARTS)>=2 and 165<STARTS[1]<167,STARTS                  # listed again, then 60 s: the next try
    assert len(W)==1 and 125<W[0].count('\n')<140 and 'Mac listed no' in W[0] and 'Mac listed yes' in W[0],W   # every 0.5 s
    del STARTS[:]
    code,log,_=play([DROP],mac=lambda T:T<100,cable=lambda T:(7,7),stop_at=900)   # never listed again, no link up: watches until the stop
    assert code==0 and len(STARTS)==1 and 'watch over after' in log and '(stop)' in log,(STARTS,log)
    del STARTS[:]
    code,log,_=play([DROP,{'outcome':'own','end_why':'x','took':30}],mac=lambda T:not 100<=T<300,cable=lambda T:(7,7) if T<150 else (2,7),stop_at=400)
    assert 'cable link up on port 1 after' in log and 'woken 60 s ago' in log and len(STARTS)>=2 and STARTS[1]>=300,(STARTS,log)   # link up counts too
    del STARTS[:]
    code,log,_=play([DROP],mac=lambda T:not 100<=T<1000,cable=lambda T:(6,7) if T<150 else (7,7),stop_at=400)   # a link going down: no try
    assert len(STARTS)==1 and 'next try in' not in log,(STARTS,log)
    del STARTS[:]
    code,log,_=play([dict(DROP,dark=0,idle=True,end_why='the cable link is gone (state 7): cable pulled or the Mac asleep')],cable=lambda T:(7,7),stop_at=300)
    assert len(STARTS)>=2 and STARTS[1]>165 and 'no new try' in log,(STARTS,log)    # idle counts as display off too
    del STARTS[:]
    code,log,_=play([dict(DROP,dark=0)],cable=lambda T:(7,7),stop_at=300)
    assert len(STARTS)>1 and STARTS[1]<120 and 'no new try' not in log,log          # the display was on: the next try as always
    del STARTS[:]
    code,log,_=play([{'outcome':'quiet','quiet':True,'dark_quiet':True,'found':True,'took':100}],cable=lambda T:(7,7),stop_at=300)
    assert code==0 and len(STARTS)>=2 and STARTS[1]>165 and 'no new try' in log,log   # a QUIET after "dark": watched as well
    # run L: the iMac's screen dark while the Mac sleeps, lit at the first frame; the tries while asleep don't use up MAX_TRIES
    OFF='  display OFF: picture packets stopped 2.0 s ago, idle packets still coming (no "dark"): chip and connection kept, black on the screen'
    del STARTS[:]; del BLS[:]
    SLEPT=dict(DROP,dark=0,idle=True,logs=[OFF])
    code,log,_=play([SLEPT,{'outcome':'wrong source','took':18},SLEPT,{'outcome':'wrong source','took':18},SLEPT,
                     {'outcome':'wrong source','took':18},{'outcome':'own','end_why':'x','frame':True,'took':30}],cable=lambda T:(7,7),stop_at=700)
    assert "the iMac's screen dark too (backlight 0, was 75)" in log and log.count('screen dark too')==1,log
    assert "screen lit again (backlight 75): the first frame is on the screen" in log and 'pause of' not in log.split('lit again')[0],log
    assert BLS[:8]==['0']*7+['75'] and BLS[-2:]==['75',False],BLS   # dark from the first "display OFF" to the first frame, lit at the end
    del STARTS[:]; del BLS[:]
    code,log,_=play([dict(SLEPT,frame_before=True,frame_before_seen=True)],cable=lambda T:(7,7),stop_at=130)   # run M: a first
    assert BLS[:2]==['0','0'] and 'the first frame is on the screen' not in log,(BLS,log)                       # frame from before: stays dark
    del STARTS[:]; del BLS[:]
    code,log,_=play([SLEPT],cable=lambda T:(7,7),stop_at=130)            # stopped while asleep: lit again, the saved value gone
    assert "lit again (backlight 75): the program ends" in log and BLS[-2:]==['75',False],(BLS,log)
    del STARTS[:]; del BLS[:]
    code,log,_=play([SLEPT],mac=lambda T:T<100,cable=lambda T:(7,7),stop_at=900)   # the Mac never back: still dark (the watch)
    assert BLS[-2:]==['75',False] and 'lit again' in log,(BLS,log)
    del STARTS[:]; del BLS[:]
    ON='  display ON again: picture packets are back'
    code,log,_=play([dict(DROP,dark=0,idle=False,logs=[OFF,ON],end_why='x')],stop_at=200)   # display on again in the same try
    assert 'lit again (backlight 75): the picture packets are back' in log,log
    del STARTS[:]
    code,log,_=play([SLEPT],cable=lambda T:(7,7),stop_at=1000)          # asleep, the Mac takes none of the tries: pause of 60 s, not 300
    assert 'pause of 60 s, the Mac asleep' in log and 'pause of 300' not in log,log
    del STARTS[:]; del BLS[:]                                            # run N: a QUIET in a try while the Mac sleeps (it went
    Q={'outcome':'quiet','quiet':True,'found':True,'took':20}            # into deeper sleep): back to the watch, still dark
    code,log,_=play([SLEPT,Q,{'outcome':'own','end_why':'x','frame':True,'took':30}],cable=lambda T:(7,7),stop_at=500)
    assert code==0 and 'QUIET while the Mac sleeps (1 of 3 within 10 min)' in log and 'STOP' not in log,log
    assert log.count('no new try')==2 and 'the first frame is on the screen' in log and set(BLS[:3])=={'0'},(BLS,log)
    del STARTS[:]; del BLS[:]
    code,log,_=play([SLEPT,Q,Q,Q],cable=lambda T:(7,7),stop_at=900)   # three within 10 min: stop, screen lit
    assert code==3 and 'STOP: QUIET 3 times within 10 min while the Mac sleeps' in log and BLS[-2:]==['75',False],(BLS,log)
    del STARTS[:]
    code,log,_=play([Q],stop_at=300)                                     # not asleep: still the stop of the runs
    assert code==3 and 'STOP: QUIET, messages stuck' in log,log
    # run O: the Mac's helper says asleep / awake (WAKE_MSG)
    D.WAKE_MSG=True
    del STARTS[:]; del BLS[:]
    code,log,_=play([dict(SLEPT),{'outcome':'own','end_why':'x','frame':True,'took':30}],cable=lambda T:(7,7),
                    msgs=[(50,'asleep'),(400,'awake')],stop_at=600)
    assert 'the Mac says: asleep' in log and 'the Mac says it is awake after' in log and 'next try in 60 s' not in log and 400<=STARTS[1]<402,(STARTS,log)
    assert 'the first frame is on the screen' in log and set(BLS[:2])=={'0'},(BLS,log)                   # dark until the frame
    del STARTS[:]
    code,log,_=play([{'outcome':'wrong source','took':18}],msgs=[(0,'asleep'),(300,'awake')],stop_at=400)   # asleep from the start:
    assert 'no tries until it says it is awake' in log and len(STARTS)>=2 and STARTS[0]>=300,(STARTS,log)    # no try before "awake"
    del STARTS[:]
    code,log,_=play([],cable=lambda T:(7,7),msgs=[(5,'asleep'),(150,'awake')],stop_at=400)   # "asleep" while trying, "awake" in a
    assert 'pause of' not in log.split('the Mac says: awake')[1].split('try 1')[0],log                       # pause or wait: try at once
    del STARTS[:]
    code,log,_=play([SLEPT,{'outcome':'own','end_why':'x','took':30}],cable=lambda T:(7,7),stop_at=300)    # no helper: as before
    assert 'the Mac says' not in log and 'next try in 60 s' in log,log
    del STARTS[:]                                                        # the helper said awake and never asleep: a shutdown, the Mac
    code,log,_=play([SLEPT,{'outcome':'own','end_why':'x','took':30}],cable=lambda T:(7,7),msgs=[(5,'awake')],stop_at=300)   # starts:
    assert 'next try at once (the Mac never said asleep: it starts)' in log and 'next try in 60 s' not in log,log          # no 60 s
    # START_HOLD_S (2026-12-24 23:40, a try 8 s into the Mac's start crashed it): no try for 60 s after the start was seen,
    # then one; after a try without a picture, still without a word from the Mac, the next one 60 s later (not at once)
    assert 'the Mac starts: no try for 60 s' in log and 'no word from the Mac for 60 s (nobody logged in, or no app): one try' in log,log
    assert len(STARTS)>=4 and STARTS[0]+100+60<=STARTS[1]<STARTS[0]+100+20+60,(STARTS,log)
    assert 'still no word from the Mac since its start: the try after this one comes 60 s later' in log and STARTS[3]-STARTS[2]>=60,(STARTS,log)
    del STARTS[:]                          # the Mac says a word after its start (here at 120 s): its app gets 15 s, then the tries
    code,log,_=play([SLEPT,{'outcome':'own','end_why':'x','took':30}],cable=lambda T:(7,7),msgs=[(5,'awake'),(120,'awake')],stop_at=300)
    assert 'the Mac said a word, it has started: its app gets 15 s to connect by itself' in log and 'the app has not connected: tries from now' in log,log
    assert len(STARTS)>=4 and 135<=STARTS[1]<140 and STARTS[3]-STARTS[2]<30,(STARTS,log)        # and then one after the other again
    D.START_HOLD_S=0; del STARTS[:]                                      # START_HOLD_S=0: at once, as before
    code,log,_=play([SLEPT,{'outcome':'own','end_why':'x','took':30}],cable=lambda T:(7,7),msgs=[(5,'awake')],stop_at=300)
    assert 'the Mac starts: no try' not in log and len(STARTS)>=2 and STARTS[1]<STARTS[0]+100+20,(STARTS,log)
    D.START_HOLD_S=60
    D.WAKE_MSG=False
    D.WOKEN_S=0; del STARTS[:]
    code,log,_=play([DROP,{'outcome':'own','end_why':'x','took':30}],cable=lambda T:(7,7),stop_at=300)
    assert 'next try in 0 s' in log and 105<=STARTS[1]<107,(STARTS,log)            # WOKEN_S=0: at once
finally: D.ASLEEP_WATCH=False; D.WOKEN_S=60; D.WAKE_MSG=False
del STARTS[:]; del BLS[:]
code,log,_=play([dict(DROP,logs=['  display OFF: x'])],cable=lambda T:(7,7),stop_at=300)
assert 'screen dark' not in log and set(BLS[:-1])=={'75'},(BLS,log)            # off: the backlight never touched
assert len(STARTS)>1 and 'no new try' not in log and 'ASLEEP_WATCH off' in log,log   # with ASLEEP_WATCH=0: as in run I2
# --- the Mac on the cable is known by its Thunderbolt id (Mike, 2026-12-25): the mark holds the ids, words count only from that Mac
import hashlib, tempfile
with tempfile.TemporaryDirectory() as d:
    A='11111111-2222-3333-4444-555555555555'; B='aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee'          # made-up ids
    h=lambda i:hashlib.sha256(i.replace('-','').encode()).hexdigest()[:16]
    os.makedirs(d+'/var/log/revive-tb'); os.makedirs(d+'/sys/bus/thunderbolt/devices/0-3')
    def listed(i):
        f=d+'/sys/bus/thunderbolt/devices/0-3/unique_id'
        if i is None: os.path.exists(f) and os.remove(f)
        else: open(f,'w').write(i.upper()+'\n')
    keep=(D.CABLE_MARK,D.MAC_STATE); D.CABLE_MARK=d+'/mark'; D.MAC_STATE=d+'/mac'
    try:
        x=D.Display(root=d); mark=lambda:open(D.CABLE_MARK).read().split()
        x.cable_mark(True); assert mark()==[],mark()                                 # a Mac is there, not listed yet: no id
        assert x.word_counts(['revive-mac','awake',h(B)],'9.9.9.9')                  # nothing to compare with yet: as before
        listed(A); x.cable_mark(True); assert mark()==[A],mark()                     # listed: its id is in the mark
        listed(None); x.cable_mark(True); assert mark()==[A]                         # the Mac has the chip (picture): the id stays
        assert x.word_counts(['revive-mac','awake'],'1.1.1.1')                       # the old helper, no id word yet: counts
        assert not x.word_counts(['revive-mac','awake',h(B)+',0000'],'2.2.2.2')      # another Mac's word: ignored
        assert x.word_counts(['revive-mac','asleep','0000,'+h(A)],'1.1.1.1') and x.id_word   # the Mac on the cable, by its id
        assert not x.word_counts(['revive-mac','awake'],'3.3.3.3')                   # from now on a word without an id: ignored
        assert not x.word_counts(['revive-mac','awake','-'],'3.3.3.3')
        open(D.MAC_STATE,'w').write('asleep\n'); open(D.MAC_STATE+'-addr','w').write('1.1.1.1\n'); x.mac_said='asleep'
        x.cable_mark(False); assert not os.path.exists(D.CABLE_MARK) and os.path.exists(D.MAC_STATE)   # gone: its last word stays
        x.cable_mark(True); assert mark()==[]                                        # someone is back, not listed: the old id is NOT believed
        listed(A); x.cable_mark(True); assert mark()==[A] and os.path.exists(D.MAC_STATE) and x.mac_said=='asleep'   # the same Mac
        x.cable_mark(False); listed(B); x.cable_mark(True)                           # another Mac
        assert mark()==[B] and not os.path.exists(D.MAC_STATE) and not os.path.exists(D.MAC_STATE+'-addr') and x.mac_said is None
        assert not x.word_counts(['revive-mac','awake',h(A)],'1.1.1.1') and x.word_counts(['revive-mac','awake',h(B)],'4.4.4.4')
        log=open(d+'/var/log/revive-tb/tb-display.log').read()
        assert 'another Mac than before is on the Thunderbolt cable' in log and log.count('not on the Thunderbolt cable: ignored')==2,log
    finally: D.CABLE_MARK,D.MAC_STATE=keep
print('CHECK OK')
