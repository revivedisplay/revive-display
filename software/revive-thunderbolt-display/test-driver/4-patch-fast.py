# after patch-flood.py: a send queue of 512 instead of 10, so that the answers are not held up by the interrupt pause (128 us).
# revive_max = how many may wait in it (8 = as before)
import sys
p=sys.argv[1]+"/ctl.c"; s=open(p).read()
a="tb_ring_alloc_tx(nhi, 0, 10,"; assert s.count(a)==1; s=s.replace(a,"tb_ring_alloc_tx(nhi, 0, 512,"); open(p,"w").write(s)
p=sys.argv[1]+"/tb.c"; s=open(p).read()
a="atomic_read(&revive_inflight) >= 8"; assert s.count(a)==2; s=s.replace(a,"atomic_read(&revive_inflight) >= revive_max")
a="static int revive_answer_set("; assert s.count(a)==1; s=s.replace(a,"static int revive_max = 8;\nmodule_param(revive_max, int, 0644);\n"+a); open(p,"w").write(s)
