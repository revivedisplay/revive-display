# after patch.py: revive_answer = "<ms> <offset> <length> <hex word> ..." sends read answers for port 10, all four sequence
# numbers in turn, as fast as the ring takes them (at most 8 waiting), and the plug message 3 ms in
import sys
p=sys.argv[1]+"/ctl.c"; s=open(p).read()
def r(a,b):
    global s
    assert s.count(a)==1,(s.count(a),a); s=s.replace(a,b)
r("static void tb_ctl_tx_callback(","atomic_t revive_inflight = ATOMIC_INIT(0);\nstatic void revive_tx_callback(struct tb_ring *ring, struct ring_frame *frame, bool canceled)\n{\n\tatomic_dec(&revive_inflight);\n\ttb_ctl_pkg_free(container_of(frame, struct ctl_pkg, frame));\n}\n\nstatic void tb_ctl_tx_callback(")
r("int revive_ctl_tx(struct tb_ctl *ctl, const void *data, size_t len, unsigned int type);\nint revive_ctl_tx(","""int revive_ctl_answer(struct tb_ctl *ctl, const u32 *data, size_t len);
int revive_ctl_answer(struct tb_ctl *ctl, const u32 *data, size_t len)
{
	struct ctl_pkg *pkg = tb_ctl_pkg_alloc(ctl);
	int res;

	if (!pkg)
		return -ENOMEM;
	pkg->frame.callback = revive_tx_callback;
	pkg->frame.size = len + 4;
	pkg->frame.sof = TB_CFG_PKG_READ;
	pkg->frame.eof = TB_CFG_PKG_READ;
	cpu_to_be32_array(pkg->buffer, data, len / 4);
	*(__be32 *)(pkg->buffer + len) = tb_crc(pkg->buffer, len);
	atomic_inc(&revive_inflight);
	res = tb_ring_tx(ctl->tx, &pkg->frame);
	if (res) {
		atomic_dec(&revive_inflight);
		tb_ctl_pkg_free(pkg);
	}
	return res;
}

int revive_ctl_tx(struct tb_ctl *ctl, const void *data, size_t len, unsigned int type);
int revive_ctl_tx(""")
open(p,"w").write(s)
p=sys.argv[1]+"/tb.c"; s=open(p).read()
r("static const struct kernel_param_ops revive_tx_ops =","""extern atomic_t revive_inflight;
/* the display output the Mac is told about: 10 on iMac3, 8 or 11 on iMac1 (2017) */
static unsigned int revive_out = 10;
module_param(revive_out, uint, 0644);
int revive_ctl_answer(struct tb_ctl *ctl, const u32 *data, size_t len);
static int revive_answer_set(const char *val, const struct kernel_param *kp)
{
	u32 plug[3] = { 0x80000000, 1, revive_out };
	unsigned int ms, off, len, n = 0, sent = 0, seq = 0;
	bool plugged = false;
	u32 w[3 + 16];
	ktime_t t0;
	int used, ret = 0;

	if (!revive_tb)
		return -ENODEV;
	if (sscanf(val, "%u %x %u%n", &ms, &off, &len, &used) != 3 || !len || len > 16 || ms > 5000 || off > 0x1fff)
		return -EINVAL;
	val += used;
	while (n < len && sscanf(val, "%x%n", &w[3 + n], &used) == 1) {
		val += used;
		n++;
	}
	if (n != len)
		return -EINVAL;
	w[0] = 0x80000000;
	w[1] = 1;
	t0 = ktime_get();
	while (ktime_ms_delta(ktime_get(), t0) < ms) {
		if (!plugged && ktime_ms_delta(ktime_get(), t0) >= 3) {
			revive_ctl_tx(revive_tb->ctl, plug, sizeof(plug), 5);
			plugged = true;
		}
		if (atomic_read(&revive_inflight) >= 8) {
			cond_resched();
			cpu_relax();
			continue;
		}
		w[2] = off | len << 13 | revive_out << 19 | 1 << 25 | seq << 27;
		seq = (seq + 1) & 3;
		ret = revive_ctl_answer(revive_tb->ctl, w, (3 + len) * 4);
		if (ret)
			break;
		sent++;
	}
	pr_info("revive: %u answers in %u ms (word %x, %u long): %d\\n", sent, ms, off, len, ret);
	return ret;
}
static const struct kernel_param_ops revive_answer_ops = { .set = revive_answer_set };
module_param_cb(revive_answer, &revive_answer_ops, NULL, 0200);

static const struct kernel_param_ops revive_tx_ops =""")
open(p,"w").write(s)
