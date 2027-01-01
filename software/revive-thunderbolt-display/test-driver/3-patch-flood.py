# after patch-answer.py: revive_seqs = which sequence numbers (bits, 15 = all four)
# revive_flood_add = "<port> <space: 1 port, 2 router> <offset hex> <length> <hex words>" fills a table (empty string clears it),
# revive_flood = "<ms> <1 = plug message on port 10 3 ms in>" sends all of it, four sequence numbers each, for that long
import sys
p=sys.argv[1]+"/tb.c"; s=open(p).read()
a="static const struct kernel_param_ops revive_tx_ops ="
assert s.count(a)==1
s=s.replace(a,"""static unsigned int revive_seqs = 15;
module_param(revive_seqs, uint, 0644);
static u32 revive_table[12][3 + 16];
static unsigned int revive_table_len[12], revive_table_n;
static int revive_flood_add_set(const char *val, const struct kernel_param *kp)
{
	unsigned int port, space, off, len, n = 0;
	int used;
	u32 *w;

	if (*val == 'x') {
		revive_table_n = 0;
		return 0;
	}
	if (revive_table_n >= ARRAY_SIZE(revive_table))
		return -ENOSPC;
	if (sscanf(val, "%u %u %x %u%n", &port, &space, &off, &len, &used) != 4 || space > 3 || port > 63 || off > 0x1fff || !len || len > 16)
		return -EINVAL;
	w = revive_table[revive_table_n];
	val += used;
	while (n < len && sscanf(val, "%x%n", &w[3 + n], &used) == 1) {
		val += used;
		n++;
	}
	if (n != len)
		return -EINVAL;
	w[0] = 0x80000000;
	w[1] = 1;
	w[2] = off | len << 13 | port << 19 | space << 25;
	revive_table_len[revive_table_n++] = (3 + len) * 4;
	return 0;
}
static const struct kernel_param_ops revive_flood_add_ops = { .set = revive_flood_add_set };
module_param_cb(revive_flood_add, &revive_flood_add_ops, NULL, 0200);

static int revive_flood_set(const char *val, const struct kernel_param *kp)
{
	u32 plug[3] = { 0x80000000, 1, revive_out };
	unsigned int ms, with_plug, i = 0, seq = 0, sent = 0;
	ktime_t t0 = ktime_get();
	u32 w[3 + 16];
	int ret = 0;

	if (!revive_tb)
		return -ENODEV;
	if (sscanf(val, "%u %u", &ms, &with_plug) != 2 || ms > 5000 || !revive_table_n || !(revive_seqs & 15))
		return -EINVAL;
	while (!(revive_seqs & 1 << seq))
		seq++;
	while (ktime_ms_delta(ktime_get(), t0) < ms) {
		if (with_plug && ktime_ms_delta(ktime_get(), t0) >= 3) {
			revive_ctl_tx(revive_tb->ctl, plug, sizeof(plug), 5);
			with_plug = 0;
		}
		if (atomic_read(&revive_inflight) >= 8) {
			cond_resched();
			cpu_relax();
			continue;
		}
		memcpy(w, revive_table[i], revive_table_len[i]);
		w[2] |= seq << 27;
		ret = revive_ctl_answer(revive_tb->ctl, w, revive_table_len[i]);
		if (ret)
			break;
		sent++;
		if (++i >= revive_table_n) {
			i = 0;
			do {
				seq = (seq + 1) & 3;
			} while (!(revive_seqs & 1 << seq));
		}
	}
	pr_info("revive: flood %u in %u ms, %u kinds: %d\\n", sent, ms, revive_table_n, ret);
	return ret;
}
static const struct kernel_param_ops revive_flood_ops = { .set = revive_flood_set };
module_param_cb(revive_flood, &revive_flood_ops, NULL, 0200);

"""+a); open(p,"w").write(s)
