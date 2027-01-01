#!/usr/bin/env python3
# tb-chip.py: reads and writes the Thunderbolt chip's own registers over PCIe (Intel's PCIe2CIO window, see icm.c in Linux),
# without the Thunderbolt driver. For experiments on a test iMac only, as root. Never write the router's EEPROM or pin parts.
import os,struct,time,sys
HOPS,PORT,SWITCH,COUNTERS=0,1,2,3
class Cio:
    def __init__(s,dev='0000:05:00.0',cap=0x500):
        s.f=os.open('/sys/bus/pci/devices/%s/config'%dev,os.O_RDWR); s.c=cap
    def r32(s,o): return struct.unpack('<I',os.pread(s.f,4,s.c+o))[0]
    def w32(s,o,v): os.pwrite(s.f,struct.pack('<I',v),s.c+o)
    def go(s,cmd):
        s.w32(0x30,cmd|1<<30); t=time.time()
        while time.time()-t<1:
            v=s.r32(0x30)
            if not v&1<<30: return None if v&1<<31 else True
        return None
    def read(s,cs,port,idx):
        return s.r32(0x38) if s.go(idx|port<<13|cs<<19) else None
    def write(s,cs,port,idx,v):
        s.w32(0x34,v); return s.go(idx|port<<13|cs<<19|1<<21)
if __name__=='__main__':
    x=Cio(); h=lambda v:'no answer' if v is None else '%08x'%v
    print('router :',*[h(x.read(SWITCH,0,i)) for i in range(5)])
    print('port 10:',*[h(x.read(PORT,10,i)) for i in range(8)])
    print('port 10 display part:',*[h(x.read(PORT,10,i)) for i in range(0x39,0x42)])
    print('port 1 :',*[h(x.read(PORT,1,i)) for i in range(8)])
    print('port 1 path 8:',*[h(x.read(HOPS,1,16+i)) for i in range(2)])
    print('window :',hex(x.r32(0x30)),hex(x.r32(0x38)))
