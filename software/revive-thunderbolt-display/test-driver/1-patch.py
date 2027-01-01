import re,sys
p=sys.argv[1]+"/tb.c"; s=open(p).read()
code='''
/*
 * Revive Display experiment: let go of this computer's own router so that the computer at the other end of the cable can
 * enumerate it as a device. Only router/port registers, nothing in the NVM; loading the normal driver takes the router back.
 * revive_release: 1 = clear the "enumerated" mark, 2 = clear the link controller's host-to-host marks,
 * 4 = make the cable port the upstream port, 8 = retrain the cable port afterwards,
 * 16 = drop the link first (both lanes off for a second, on again just before the mark is cleared),
 * 32 = with 16: wait until the link is up again before letting go (the router resets when its link comes up),
 * 64 = keep watch afterwards: back on our side = set again at once; without 1 or 4: only log the link's states.
 */
static struct tb *revive_tb;
static unsigned int revive_port = 1;
module_param(revive_port, uint, 0644);

static void revive_show(struct tb_switch *sw, const char *when)
{
	u32 v[5] = {};
	int ret = tb_sw_read(sw, v, TB_CFG_SWITCH, 0, 5);

	pr_info("revive: %s: ret %d, %08x %08x %08x %08x %08x\\n", when, ret, v[0], v[1], v[2], v[3], v[4]);
}

static int revive_release_set(const char *val, const struct kernel_param *kp)
{
	struct tb *tb = revive_tb;
	struct tb_port *port, *cable;
	struct tb_xdomain *gone = NULL;
	struct tb_switch *sw;
	unsigned int how;
	int ret;

	ret = kstrtouint(val, 0, &how);
	if (ret)
		return ret;
	if (!tb || !how)
		return -ENODEV;

	/* the other computer goes first, all the way (its handshake keeps talking otherwise) */
	mutex_lock(&tb->lock);
	sw = tb->root_switch;
	((struct tb_cm *)tb_priv(tb))->hotplug_active = false;
	if (sw) {
		tb_switch_for_each_port(sw, port) {
			if (!port->xdomain)
				continue;
			port->xdomain->is_unplugged = true;
			gone = port->xdomain;
			tb_xdomain_remove(gone);
			port->xdomain = NULL;
		}
	}
	mutex_unlock(&tb->lock);
	if (gone && device_is_registered(&gone->dev))
		tb_xdomain_unregister(gone);

	guard(mutex)(&tb->lock);
	sw = tb->root_switch;
	if (!sw || revive_port < 1 || revive_port > sw->config.max_port_number)
		return -EINVAL;
	cable = &sw->ports[revive_port];
	if (!tb_port_is_null(cable))
		return -EINVAL;

	revive_show(sw, "before");
	if (how & 2) {
		tb_lc_unconfigure_xdomain(cable);
		tb_lc_unconfigure_port(cable);
	}
	if (how & 16) {
		ret = tb_port_disable(cable);
		if (cable->dual_link_port)
			tb_port_disable(cable->dual_link_port);
		pr_info("revive: lanes off: %d, state %d\\n", ret, tb_port_state(cable));
		msleep(1000);
		pr_info("revive: state after a second: %d\\n", tb_port_state(cable));
		if (cable->dual_link_port)
			tb_port_enable(cable->dual_link_port);
		ret = tb_port_enable(cable);
		pr_info("revive: lanes on: %d\\n", ret);
	}
	if (how & 32) {
		ktime_t t0 = ktime_get();
		int state = -1, last = -1, i;

		for (i = 0; i < 80000; i++) {
			state = tb_port_state(cable);
			if (state != last)
				pr_info("revive: link state %d after %lld us\\n", state, ktime_us_delta(ktime_get(), t0));
			last = state;
			if (state == TB_PORT_UP)
				break;
			usleep_range(50, 100);
		}
	}
	if (how & 5) {
		u32 w[3];

		memcpy(w, (u32 *)&sw->config + 1, sizeof(w));
		if (how & 4)
			w[0] = (w[0] & ~GENMASK(13, 8)) | (revive_port << 8);
		if (how & 1) {
			w[1] = 0;
			w[2] = 0;
		}
		ret = tb_sw_write(sw, w, TB_CFG_SWITCH, ROUTER_CS_1, 3);
		pr_info("revive: let go (%08x %08x %08x): %d\\n", w[0], w[1], w[2], ret);
	}
	if (how & 64) {
		ktime_t t0 = ktime_get();
		int last = -100, again = 0;

		while (ktime_ms_delta(ktime_get(), t0) < 11000) {
			u32 v[5] = {};
			struct tb_cfg_result res;
			int now;

			if (!(how & 5)) {
				now = tb_port_state(cable);
				if (now != last)
					pr_info("revive: link state %d at %lld us\\n", now, ktime_us_delta(ktime_get(), t0));
				last = now;
				usleep_range(100, 200);
				continue;
			}
			res = tb_cfg_read_raw(tb->ctl, v, 0, 0, TB_CFG_SWITCH, 0, 5, 20);
			now = res.err ? res.err * 100 - res.tb_error : (int)(v[1] >> 8 & 0x3f);
			if (now != last)
				pr_info("revive: at %lld us: err %d tb_error %d: %08x %08x %08x %08x\\n", ktime_us_delta(ktime_get(), t0), res.err, res.tb_error, v[1], v[2], v[3], v[4]);
			last = now;
			if (!res.err && (v[1] >> 8 & 0x3f) != revive_port) {
				u32 w[3] = { (v[1] & ~GENMASK(13, 8)) | (revive_port << 8), 0, 0 };

				ret = tb_sw_write(sw, w, TB_CFG_SWITCH, ROUTER_CS_1, 3);
				if (again++ < 25)
					pr_info("revive: set again (%d): %d at %lld us\\n", again, ret, ktime_us_delta(ktime_get(), t0));
				last = -100;
			}
			usleep_range(300, 600);
		}
		pr_info("revive: set again %d times in all\\n", again);
	}
	if (how & 8) {
		ret = tb_lc_reset_port(cable);
		pr_info("revive: retrain port %u: %d\\n", revive_port, ret);
	}
	return 0;
}

static const struct kernel_param_ops revive_release_ops = { .set = revive_release_set };
module_param_cb(revive_release, &revive_release_ops, NULL, 0200);

static void tb_stop(struct tb *tb)
{
'''
a="\nstatic void tb_stop(struct tb *tb)\n{\n"; assert s.count(a)==1; s=s.replace(a,code)
a="\tcancel_delayed_work(&tcm->remove_work);\n\t/* tunnels are only present"; assert s.count(a)==1; s=s.replace(a,"\trevive_tb = NULL;\n"+a)
i=s.index("static int tb_start("); j=s.index("\ttcm->hotplug_active = true;\n",i); s=s[:j]+"\trevive_tb = tb;\n"+s[j:]
open(p,"w").write(s)

# one control message by hand: echo "<type> <word> <word> ..." (hex) > /sys/module/thunderbolt/parameters/revive_tx
p=sys.argv[1]+"/ctl.c"; s=open(p).read()
a="/*\n * tb_ctl_handle_event() - acknowledge a plug event"; assert s.count(a)==1
s=s.replace(a,"""int revive_ctl_tx(struct tb_ctl *ctl, const void *data, size_t len, unsigned int type);
int revive_ctl_tx(struct tb_ctl *ctl, const void *data, size_t len, unsigned int type)
{
	return tb_ctl_tx(ctl, data, len, type);
}

"""+a); open(p,"w").write(s)
p=sys.argv[1]+"/tb.c"; s=open(p).read()
a="static const struct kernel_param_ops revive_release_ops"; assert s.count(a)==1
s=s.replace(a,"""int revive_ctl_tx(struct tb_ctl *ctl, const void *data, size_t len, unsigned int type);
static int revive_tx_set(const char *val, const struct kernel_param *kp)
{
	u32 w[16];
	unsigned int type, n = 0;
	int used, ret;

	if (!revive_tb)
		return -ENODEV;
	if (sscanf(val, "%x%n", &type, &used) != 1)
		return -EINVAL;
	val += used;
	while (n < ARRAY_SIZE(w) && sscanf(val, "%x%n", &w[n], &used) == 1) {
		val += used;
		n++;
	}
	if (!n)
		return -EINVAL;
	ret = revive_ctl_tx(revive_tb->ctl, w, n * 4, type);
	pr_info("revive: sent type %u, %u words, first %08x %08x: %d\\n", type, n, w[0], n > 1 ? w[1] : 0, ret);
	return ret;
}
static const struct kernel_param_ops revive_tx_ops = { .set = revive_tx_set };
module_param_cb(revive_tx, &revive_tx_ops, NULL, 0200);

"""+a); open(p,"w").write(s)
