# after patch-fast.py: screen.c (next to this file) goes into nhi.c; revive_screen = its commands
import os,sys
here=os.path.dirname(os.path.abspath(__file__))
p=sys.argv[1]+"/nhi.c"; s=open(p).read(); s+=open(here+"/screen.c").read(); open(p,"w").write(s)
p=sys.argv[1]+"/tb.c"; s=open(p).read()
def r(a,b):
    global s
    assert s.count(a)==1,(s.count(a),a); s=s.replace(a,b)
r("static const struct kernel_param_ops revive_tx_ops =","""int revive_screen(struct tb_nhi *nhi, const char *val);
static int revive_screen_set(const char *val, const struct kernel_param *kp)
{
	unsigned int port, hop;
	u32 w[2];

	if (!revive_tb)
		return -ENODEV;
	/* "path <port> <number> <word> <word>": both words in one message, only that sets the sending side's share too */
	if (sscanf(val, "path %u %u %x %x", &port, &hop, &w[0], &w[1]) == 4) {
		guard(mutex)(&revive_tb->lock);
		if (!revive_tb->root_switch || port < 1 || port > revive_tb->root_switch->config.max_port_number || hop < 8 || hop > 15)
			return -EINVAL;
		return tb_port_write(&revive_tb->root_switch->ports[port], w, TB_CFG_HOPS, 2 * hop, 2);
	}
	return revive_screen(revive_tb->nhi, val);
}
static const struct kernel_param_ops revive_screen_ops = { .set = revive_screen_set };
module_param_cb(revive_screen, &revive_screen_ops, NULL, 0200);

static const struct kernel_param_ops revive_tx_ops =""")
# unloading: end the timed answers and wait until no command is running any more, else they go on without the chip (crash on 2026-12-23)
r("\trevive_tb = NULL;\n","\tWRITE_ONCE(revive_halt, true);\n\tkernel_param_lock(THIS_MODULE);\n\trevive_screen_stop();\n\trevive_tb = NULL;\n\tkernel_param_unlock(THIS_MODULE);\n")
a="while (ktime_ms_delta(ktime_get(), t0) < ms) {"; assert s.count(a)==2,s.count(a)
s=s.replace(a,"while (!READ_ONCE(revive_halt) && ktime_ms_delta(ktime_get(), t0) < ms) {")
i=s.index("static struct tb *revive_tb;"); s=s[:i]+"void revive_screen_stop(void);\nextern bool revive_halt;\n"+s[i:]
open(p,"w").write(s)
