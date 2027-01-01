
/*
 * Revive Display experiment: the iMac as a screen on the Mac's DisplayPort tunnel, in software. The Mac's paths for the
 * chip's display output are pointed at the memory port (5) from outside (PCIe2CIO); here: control messages (AUX path,
 * USB4 spec 10.3.4.2) on ring 8, answered as a screen, picture packets on ring 9 (USB4 spec 10.5.1), counted and kept on demand,
 * and passed on to tb-show (debugfs "stream") without ever waiting for it.
 */
#include <linux/kthread.h>
#include <linux/debugfs.h>
#include <linux/vmalloc.h>
#include <linux/crc32c.h>
#include <linux/unaligned.h>
#include <linux/hex.h>
#include <linux/log2.h>

#define SCR_USER __user
#define SCR_COPY_OUT(to, from, n) copy_to_user(to, from, n)

/* stream: begin. Ring 9's packets for tb-show (decoder/tb-show.c), as they come. The video thread never waits for the reader:
 * without room, packets are thrown away and counted, until a frame starts again once the reader has caught up (at most an
 * eighth of the room still waiting: an older backlog would only add delay). Records as in the
 * "picture" file: the descriptor word (length bits 11:0, kind bits 15:12), then the data, padded to 4 bytes. Two of our own:
 * kind 15 (8 bytes): CLOCK_MONOTONIC in ns, just before each frame start (the first blank start packet with VB-ID bit 0);
 * kind 14 (4 bytes): the lane count of the Mac's SET_LINK, whenever it changes;
 * kind 13 (12 bytes): a note from the video thread where it happened: its pause in us, how full ring 9 was, bit 0 = ring 9 overflow.
 * decoder/tb-show-sim.c compiles this part in user space for the test. */
#define SCR_STAMP_PDF 15
#define SCR_LANES_PDF 14
#define SCR_NOTE_PDF 13
struct scr_stream {
	u8 *b; u64 size;		/* a power of two */
	u64 head, tail;			/* bytes written by the video thread, bytes taken by the reader, from the start */
	u64 dropped, stamps;
	u32 lanes;
	bool dropping, in_vb;
};

static void scr_stream_in(struct scr_stream *s, u64 at, const void *p, u32 n)
{
	u64 o = at & (s->size - 1), first = min_t(u64, n, s->size - o);

	memcpy(s->b + o, p, first);
	memcpy(s->b, (const u8 *)p + first, n - first);
}

static u64 scr_stream_rec(struct scr_stream *s, u64 h, u32 kind, const void *p, u32 len)
{
	u32 mark = kind << 12 | len;

	scr_stream_in(s, h, &mark, 4);
	scr_stream_in(s, h + 4, p, len);
	return h + 4 + len;
}

/* a record of our own, now (not while dropping: it would be lost with the frame anyway) */
static void scr_stream_note(struct scr_stream *s, u32 kind, const void *p, u32 len)
{
	u64 h = s->head;

	if (s->dropping || s->size - (h - smp_load_acquire(&s->tail)) < 4 + len)
		return;
	smp_store_release(&s->head, scr_stream_rec(s, h, kind, p, len));
}

/* one packet from ring 9: w = its descriptor word, p its data (len bytes, readable up to the next 4), now = ns */
static void scr_stream_put(struct scr_stream *s, u32 w, const u8 *p, u32 len, u32 lanes, u64 now)
{
	u32 pdf = w >> 12 & 15, rec = 4 + ALIGN(len, 4);
	bool vb = pdf == 2 && len >= 5 && (p[4] & 1), start = vb && !s->in_vb;
	u64 h = s->head, room = s->size - (h - smp_load_acquire(&s->tail));

	if (pdf == 1 || (pdf == 2 && !vb))
		s->in_vb = false;
	else if (vb)
		s->in_vb = true;
	if (s->dropping) {
		if (!start || room < s->size - s->size / 8) {
			s->dropped++;
			return;
		}
		s->dropping = false;
	}
	if (room < rec + 20) {			/* 20: a time stamp and a lane count may go before it */
		s->dropping = true;
		s->dropped++;
		return;
	}
	if (lanes != s->lanes) {
		h = scr_stream_rec(s, h, SCR_LANES_PDF, &lanes, 4);
		s->lanes = lanes;
	}
	if (start) {
		h = scr_stream_rec(s, h, SCR_STAMP_PDF, &now, 8);
		s->stamps++;
	}
	w = (w & ~0xfffu) | len;
	scr_stream_in(s, h, &w, 4);
	scr_stream_in(s, h + 4, p, ALIGN(len, 4));
	smp_store_release(&s->head, h + rec);
}

/* up to n bytes for the reader: how many, or -EFAULT */
static long scr_stream_take(struct scr_stream *s, u8 SCR_USER *to, u64 n)
{
	u64 t = s->tail, o, first;

	n = min_t(u64, n, smp_load_acquire(&s->head) - t);
	if (!n)
		return 0;
	o = t & (s->size - 1);
	first = min_t(u64, n, s->size - o);
	if (SCR_COPY_OUT(to, s->b + o, first) || SCR_COPY_OUT(to + first, s->b, n - first))
		return -EFAULT;
	smp_store_release(&s->tail, t + n);
	return n;
}
/* stream: end */

#define SCR_AUX_N 1024
#define SCR_VID_N 8192
#define SCR_BUF 256
struct scr_ring { struct tb_ring *r; void *buf; dma_addr_t dma; int n, head, tail, bsz; };	/* bsz: bytes per buffer */
/* "vidframe <sof mask> <eof mask>" before "start" (a test, 2026-12-24): ring 9 in the chip's frame mode instead of one packet per
 * buffer: the chip joins packets into buffers of up to 4096 bytes; a packet whose kind is in the first mask starts one, in the
 * second ends one (nhi.c, tb_ring_alloc_rx). Question: does it pass more than 2.33 million picture packets a second this way?
 * The buffers go to the "picture" file only (word: length bits 11:0 with 0 = 4096, end kind 15:12, start kind 19:16), not to tb-show. */
#define SCR_FRAME_N 1024
#define SCR_FRAME_BUF 4096
static bool scr_vf_on; static unsigned int scr_vf_sof, scr_vf_eof;
static struct {
	struct tb_nhi *nhi;
	struct scr_ring arx, atx, vrx;
	struct task_struct *aux, *vid;
	struct dentry *dir;
	u8 *dpcd;			/* 0x00000-0x0ffff */
	u8 edid[256], seg, off;
	u32 q[32]; u8 qpdf[32]; unsigned int qh, qt, tries; bool waiting; ktime_t sent, gap;	/* our messages, one at a time */
	u32 link;			/* lane count and rate of the last SET_LINK, bits 13:8 */
	char *log; size_t log_len;
	u8 *cap; size_t cap_len; bool cap_on;
	u64 pdf[16], bytes, bad;
	unsigned int seen;
	unsigned int every;		/* ms */
	bool plugged; ktime_t again;	/* the state goes out ten times a second, as the chip does it */
	unsigned int sent_all, got_all, full, lost;	/* messages out, in, no room, not acknowledged in a row */
	u32 links;			/* SET_LINK with lanes received so far: the test tool takes its register snapshot on a new one */
	bool on;			/* off: the threads sleep, the pin answer needs the processors */
	int train;			/* training answers: -1 none (only the ACK), else this many ms after the Mac's SET_LINK */
	bool sync;			/* the SET_LINK goes back only after SCR_SYNCS clock sync packets on ring 9 (USB4 spec 10.4.10.2.1) */
	bool only_link;			/* TBT3-compatible training (USB4 spec 13.8.6.2): only SET_LINK back, never 0x1D */
	bool due; ktime_t due_at; u8 due_lanes, due_data;	/* the answers that still wait */
	bool sync_wait; u64 sync_from;
	/* "display off" (run H, 2026-12-23: the Mac's sleep): SET_POWER data 2 (USB4 spec 10.4.11, power down), then SET_LINK with 0
	 * lanes within a second. From then on nothing of our own goes out (the state message every 100 ms got no ACK 30 ms later and
	 * counted as unanswered), answers do; everything the Mac sends is logged (log_all, also after it). A SET_LINK with lanes ends it */
	int dark; unsigned int darks; bool power_down, log_all; ktime_t power_at;
	struct scr_stream str;		/* for tb-show; str.b stays NULL until "stream <MB>" */
	/* ring 9's health, measured by the video thread, logged once a second by the AUX thread (only it writes the log) */
	u64 v_pause;			/* longest pause of the video thread since the last log line, ns (taken with xchg) */
	u32 v_fill;			/* fullest ring 9 got: packets the chip had written that the thread hadn't taken yet */
	u32 v_ovf_reads, v_ovf_new;	/* reads that found ring 9's overflow bit set; of them after a read without it */
	u32 v_long;			/* pauses over 1 ms */
	atomic_t v_checks, v_checks_idle;	/* scr_vid_check() calls since the last log line (atomic: two threads): all, and those with ring 9 empty */
	ktime_t v_next;			/* the next log line */
} scr;
static DEFINE_MUTEX(scr_stream_reader);	/* one reader at a time */
bool revive_halt;			/* the pin and "nothing here" answers (tb.c) end at once; debugfs, as a parameter would wait for them */
#define SCR_SYNC_PDF 5
#define SCR_SYNCS 9
#define SCR_LOG (4 << 20)
#define SCR_CAP (192 << 20)

static __printf(1, 2) void scr_log(const char *fmt, ...)
{
	va_list a;

	if (!scr.log || scr.log_len > SCR_LOG - 512)
		return;
	scr.log_len += scnprintf(scr.log + scr.log_len, 32, "%lld ", ktime_to_us(ktime_get()));
	va_start(a, fmt);
	scr.log_len += vscnprintf(scr.log + scr.log_len, 480, fmt, a);
	va_end(a);
}

static u8 scr_ecc(u32 v)
{
	u8 c = 0;
	int i, b;

	for (i = 3; i > 0; i--) {
		c ^= v >> (i * 8);
		for (b = 0; b < 8; b++)
			c = c & 0x80 ? c << 1 ^ 7 : c << 1;
	}
	return c;
}

static void scr_ring_free(struct scr_ring *s)
{
	if (s->r) {
		if (s->r->running)
			tb_ring_stop(s->r);
		tb_ring_free(s->r);
	}
	if (s->buf)
		dma_free_coherent(scr.nhi->dev, s->n * s->bsz, s->buf, s->dma);
	memset(s, 0, sizeof(*s));
}

static void scr_post(struct scr_ring *s)
{
	struct ring_desc *d = &s->r->descriptors[s->head];

	d->phys = s->dma + s->head * s->bsz;
	d->time = 0;
	d->length = 0;
	d->eof = 0;
	d->sof = 0;
	dma_wmb();
	d->flags = RING_DESC_POSTED;
	s->head = (s->head + 1) % s->n;
}

static int scr_ring_new(struct scr_ring *s, int hop, int n, bool tx, bool frame, u16 sof, u16 eof)
{
	int i;

	s->n = n;
	s->bsz = frame ? SCR_FRAME_BUF : SCR_BUF;
	s->buf = dma_alloc_coherent(scr.nhi->dev, n * s->bsz, &s->dma, GFP_KERNEL | __GFP_ZERO);
	if (!s->buf)
		return -ENOMEM;
	s->r = tx ? tb_ring_alloc_tx(scr.nhi, hop, n, RING_FLAG_NO_INTERRUPT) :
		    tb_ring_alloc_rx(scr.nhi, hop, n, RING_FLAG_NO_INTERRUPT | (frame ? RING_FLAG_FRAME : 0), 0, frame ? sof : 0xffff,
				     frame ? eof : 0xffff, NULL, NULL);
	if (!s->r)
		return -ENOMEM;
	tb_ring_start(s->r);
	if (!tx) {
		for (i = 0; i < n - 1; i++)
			scr_post(s);
		dma_wmb();
		ring_iowrite_cons(s->r, s->head);
	}
	return 0;
}

static void scr_tx(u8 pdf, const void *data, int len)
{
	struct scr_ring *s = &scr.atx;
	struct ring_desc *d = &s->r->descriptors[s->head];

	if ((s->head + 1) % s->n == (ioread32(ring_desc_base(s->r) + 8) & 0xffff)) {	/* the chip hasn't sent the old ones */
		scr.full++;
		return;
	}
	scr.sent_all++;
	memcpy(s->buf + s->head * s->bsz, data, len);
	d->phys = s->dma + s->head * s->bsz;
	d->time = 0;
	d->length = len;
	d->eof = pdf;
	d->sof = pdf;
	dma_wmb();
	d->flags = RING_DESC_POSTED;
	s->head = (s->head + 1) % s->n;
	dma_wmb();
	ring_iowrite_prod(s->r, s->head);
}

static void scr_tx32(u8 pdf, u32 v)
{
	__be32 w = cpu_to_be32((v & ~0xffu) | scr_ecc(v));

	scr_tx(pdf, &w, 4);
}

/*
 * Two layouts of an AUX packet, told apart by the check word of each request (iMac1, 2026-12-24):
 * - USB4 (iMac3 shown as a USB4 router): check word over 21 bytes (the AUX bytes, filled up with 0), AUX bytes, one more byte.
 * - Thunderbolt 3 (iMac1 under its real number 15d3): check word over 20 bytes, AUX bytes, nothing after them.
 * The answer goes out in the layout of the request. An answer in the USB4 layout to a Thunderbolt 3 request was the last
 * thing the MacBook Air got before its Thunderbolt firmware stopped (test 8, assert_id=1143).
 */
static bool scr_aux_tbt3;

static bool scr_aux_is_tbt3(const u8 *p, int len)
{
	u8 full[20] = {};

	if (len < 7 || len > 24)
		return false;
	memcpy(full, p + 4, len - 4);
	return get_unaligned_be32(p) == (u32)~crc32c(~0u, full, 20);
}

static void scr_queue(u8 pdf, u32 v)
{
	scr.q[scr.qh % 32] = v;
	scr.qpdf[scr.qh % 32] = pdf;
	smp_wmb();
	scr.qh++;
}

/* a SET_CONFIG message (USB4 spec 10.3.4.2.3.1), with the lanes and rate the Mac chose last */
static void scr_config(u8 type, u8 data)
{
	scr_queue(2, (u32)data << 24 | type << 16 | 1 << 12 | scr.link);
}

static void scr_aux_reply(const u8 *p, int len)
{
	u8 full[21] = {}, out[28] = {};

	memcpy(full, p, len);
	put_unaligned_be32(~crc32c(~0u, full, scr_aux_tbt3 ? 20 : 21), out);
	memcpy(out + 4, p, len);
	scr_tx(0, out, 4 + len + (scr_aux_tbt3 ? 0 : 1));
}

static void scr_aux(const u8 *p, int len)
{
	u8 rep[17] = {}, cmd = p[0] >> 4;
	u32 addr;
	int n, i, rl = 1;

	if (len < 3)
		return;
	addr = (p[0] & 15) << 16 | p[1] << 8 | p[2];
	n = len > 3 ? p[3] + 1 : 0;
	if (n > 16)
		return;
	if (cmd & 8) {					/* native: 8 write, 9 read */
		if (cmd == 9) {
			for (i = 0; i < n; i++)
				rep[1 + i] = addr + i < 0x10000 ? scr.dpcd[addr + i] : 0;
			rl += n;
		} else {
			for (i = 0; i < n && 4 + i < len; i++)
				if (addr + i < 0x10000)
					scr.dpcd[addr + i] = p[4 + i];
		}
	} else if ((addr & 0x7f) == 0x50) {		/* EDID over I2C */
		if ((cmd & 3) == 1) {
			for (i = 0; i < n; i++)
				rep[1 + i] = scr.seg ? 0 : scr.edid[scr.off++];
			rl += n;
		} else if (!(cmd & 3) && n && len > 4) {
			scr.off = p[4];
		}
		if (!(cmd & 4))
			scr.seg = 0;
	} else if ((addr & 0x7f) == 0x30) {
		if (!(cmd & 3) && n && len > 4)
			scr.seg = p[4];
	} else {
		rep[0] = 0x40;				/* nobody there */
	}
	scr_aux_reply(rep, rl);
	scr_log("AUX %*ph -> %*ph\n", len, p, rl, rep);
}

static void scr_set_config(u32 v)
{
	u8 type = v >> 16 & 0x7f, lanes = v >> 9 & 7;

	scr_tx32(3, 0);
	scr_log("SET_CONFIG %08x type %02x data %02x lanes %u rate %u\n", v, type, v >> 24, lanes, (v >> 12 & 2) | (v >> 8 & 1));
	if (type == 0x01 && !lanes && scr.power_down && ktime_before(ktime_get(), ktime_add_ms(scr.power_at, 1000)) && !scr.dark) {
		WRITE_ONCE(scr.dark, 1);
		WRITE_ONCE(scr.darks, scr.darks + 1);
		scr.log_all = true;
		scr_log("DISPLAY OFF (SET_POWER 2, then SET_LINK 0 lanes): nothing of our own until a SET_LINK with lanes, everything the Mac sends logged\n");
	} else if (type == 0x01 && lanes && scr.dark) {
		WRITE_ONCE(scr.dark, 0);
		scr_log("DISPLAY ON again: SET_LINK with %u lanes\n", lanes);
	}
	scr.power_down = type == 0x08 && v >> 24 == 2;
	if (scr.power_down) {
		scr.power_at = ktime_get();
		scr_log("SET_POWER 2 (power down): display off if a SET_LINK with 0 lanes follows\n");
	}
	switch (type) {
	case 0x01:					/* train: scr_trained() answers, a new SET_LINK replaces the one before */
		scr.link = v & (7 << 9 | 1 << 8 | 1 << 13 | 3 << 14);
		if (lanes)
			WRITE_ONCE(scr.links, scr.links + 1);
		scr.due = lanes && READ_ONCE(scr.train) >= 0;
		scr.due_at = ktime_add_ms(ktime_get(), max(READ_ONCE(scr.train), 0));
		scr.due_lanes = lanes;
		scr.due_data = v >> 24;
		scr.sync_wait = false;
		scr.sync_from = READ_ONCE(scr.pdf[SCR_SYNC_PDF]);
		scr_log("ring 9 so far: idle (2) %llu, clock sync (5) %llu, all bytes %llu\n", READ_ONCE(scr.pdf[2]), scr.sync_from, READ_ONCE(scr.bytes));
		if (lanes && !scr.due)
			scr_log("training: ACK only, no answers\n");
		break;
	case 0x09:
	case 0x0f:
		scr_config(type, 0);
		break;
	case 0x0a:
		scr_config(type, v >> 24);
		break;
	}
}

/* while the display is off: none of our own messages (pdf 1, the state), and one that gets no ACK then doesn't count as unanswered */
static bool scr_own_ok(void)
{
	return !READ_ONCE(scr.dark);
}
static bool scr_lost_counts(u8 pdf)
{
	return !(READ_ONCE(scr.dark) && pdf == 1);
}

/* "clock recovery done" on all lanes and the SET_LINK back, when their time has come */
static void scr_trained(ktime_t now)
{
	u64 n;

	if (scr.sync_wait) {
		n = READ_ONCE(scr.pdf[SCR_SYNC_PDF]) - scr.sync_from;
		if (n < SCR_SYNCS)
			return;
		scr.sync_wait = false;
		scr_log("training: %llu clock sync packets, SET_LINK back\n", n);
		scr_config(0x01, scr.due_data);
		return;
	}
	if (!scr.due || ktime_before(now, scr.due_at))
		return;
	scr.due = false;
	if (scr.only_link) {
		scr_log("training: SET_LINK back, %u lanes, no clock recovery message\n", scr.due_lanes);
		scr_config(0x01, scr.due_data);
		return;
	}
	scr_log("training: clock recovery done, %u lanes\n", scr.due_lanes);
	scr_config(0x1d, (1 << scr.due_lanes) - 1);
	if (scr.sync)
		scr.sync_wait = true;
	else
		scr_config(0x01, scr.due_data);
}

static int scr_aux_thread(void *unused)
{
	struct scr_ring *s = &scr.arx;

	set_user_nice(current, -20);
	while (!kthread_should_stop()) {
		struct ring_desc *d = &s->r->descriptors[s->tail];
		ktime_t now;

		if (!READ_ONCE(scr.on)) {
			usleep_range(1000, 2000);
			continue;
		}

		if (READ_ONCE(*((u32 *)d + 2)) >> 20 & RING_DESC_COMPLETED) {
			const u8 *p = s->buf + s->tail * s->bsz;
			int len, pdf;

			dma_rmb();
			scr.got_all++;
			len = d->length;
			pdf = d->eof;
			if (scr.seen++ < 400 || scr.log_all)
				scr_log("in: start %d end %d flags %03x len %d: %*ph\n", d->sof, d->eof, d->flags, len, min(len, 28), p);
			/* by what is in it: the ring reports "end 3" for every kind (2026-12-22) */
			if (len >= 6 && len <= 25) {
				bool old = scr_aux_is_tbt3(p, len);

				if (old != scr_aux_tbt3)
					scr_log("AUX layout: %s\n", old ? "Thunderbolt 3 (check word over 20 bytes, no byte after)" : "USB4");
				scr_aux_tbt3 = old;
				scr_aux(p + 4, len - (old ? 4 : 5));
			}
			else if (len >= 4 && get_unaligned_be32(p) & 0x7fffff00)
				scr_set_config(get_unaligned_be32(p));
			else if (len >= 4) {
				if (get_unaligned_be32(p) >> 28 != 8 || scr.qt < 30)
					scr_log("ACK %08x\n", get_unaligned_be32(p));
				if (scr.waiting) {
					scr.waiting = false;
					scr.tries = 0;
					scr.lost = 0;
					scr.qt++;
					scr.gap = ktime_add_us(ktime_get(), 60);
				}
			} else
				scr_log("other pdf %d/%d len %d: %*ph\n", pdf, d->sof, len, min(len, 32), p);
			s->tail = (s->tail + 1) % s->n;
			scr_post(s);
			dma_wmb();
			ring_iowrite_cons(s->r, s->head);
			continue;
		}
		now = ktime_get();
		scr_trained(now);
		if (ktime_after(now, scr.v_next)) {
			u64 p = xchg(&scr.v_pause, 0);
			u32 f = xchg(&scr.v_fill, 0), c = atomic_xchg(&scr.v_checks, 0), ci = atomic_xchg(&scr.v_checks_idle, 0);

			scr.v_next = ktime_add_ms(now, 1000);
			if (READ_ONCE(scr.pdf[1]) || READ_ONCE(scr.pdf[2]))
				scr_log("ring 9: overflow bit set in %u reads (%u times new), longest pause %llu us, pauses over 1 ms %u, fullest %u of %d, packets %llu, checks %u (%u with the ring empty)\n",
					READ_ONCE(scr.v_ovf_reads), READ_ONCE(scr.v_ovf_new), p / 1000, READ_ONCE(scr.v_long), f, scr.vrx.n,
					READ_ONCE(scr.pdf[1]) + READ_ONCE(scr.pdf[2]) + READ_ONCE(scr.pdf[3]) + READ_ONCE(scr.pdf[4]), c, ci);
		}
		if (!scr.waiting && scr.qt == READ_ONCE(scr.qh) && ktime_after(now, scr.again) && scr_own_ok()) {
			scr.again = ktime_add_ms(now, scr.every);
			scr_queue(1, scr.plugged ? 0x80000000 : 0);
		}
		if (scr.waiting && ktime_us_delta(now, scr.sent) > 500) {
			scr.waiting = false;
			if (++scr.tries >= 20) {
				if (!scr_lost_counts(scr.qpdf[scr.qt % 32]))
					scr_log("no ACK for %08x while the display is off, given up (not counted)\n", scr.q[scr.qt % 32]);
				else if (scr.lost++ < 5)
					scr_log("no ACK for %08x, given up\n", scr.q[scr.qt % 32]);
				if (scr.qpdf[scr.qt % 32] == 1)
					scr.again = ktime_add_ms(now, 500);
				scr.qt++;
				scr.tries = 0;
			}
		}
		if (!scr.waiting && scr.qt != READ_ONCE(scr.qh) && ktime_after(now, scr.gap)) {
			smp_rmb();
			if (scr.qpdf[scr.qt % 32] == 1 && !scr_own_ok()) {	/* queued before the display went off: not sent */
				scr_log("own message %08x not sent: the display is off\n", scr.q[scr.qt % 32]);
				scr.qt++;
				continue;
			}
			scr_tx32(scr.qpdf[scr.qt % 32], scr.q[scr.qt % 32]);
			scr.sent = now;
			scr.waiting = true;
			if (!scr.tries && (scr.qpdf[scr.qt % 32] != 1 || scr.qt < 30))
				scr_log("sent pdf %u %08x\n", scr.qpdf[scr.qt % 32], scr.q[scr.qt % 32]);
		}
		if (need_resched())
			cond_resched();
		cpu_relax();
	}
	return 0;
}

/* every 64 packets, and while ring 9 is empty at most once a millisecond (else a thread that keeps up would never measure:
 * run E2 logged "longest pause 0 us, fullest 0" in seconds without a single check): how full ring 9 is (the chip's write position, bits 31:16 at +8, minus ours) and its overflow bit
 * (REG_RING_NOTIFY_BASE, third field: bit 2 * hop_count + hop; cleared on read, nhi_interrupt_work in nhi.c. Linux reads these
 * words only without MSI-X, and iMac3's controller uses MSI-X, so it never misses a bit we took). Unusual: a note in the stream */
static void scr_vid_check(struct scr_ring *s, u64 pause, bool idle)
{
	int bit = 2 * scr.nhi->hop_count + s->r->hop;
	u32 v = ioread32(ring_desc_base(s->r) + 8), fill = ((v >> 16) - s->tail + s->n) % s->n;
	bool ovf = ioread32(scr.nhi->iobase + REG_RING_NOTIFY_BASE + 4 * (bit / 32)) >> (bit % 32) & 1;
	static bool was;

	atomic_inc(&scr.v_checks);
	if (idle)
		atomic_inc(&scr.v_checks_idle);
	if (fill > READ_ONCE(scr.v_fill))
		WRITE_ONCE(scr.v_fill, fill);
	if (ovf) {
		WRITE_ONCE(scr.v_ovf_reads, scr.v_ovf_reads + 1);
		if (!was)
			WRITE_ONCE(scr.v_ovf_new, scr.v_ovf_new + 1);
	}
	if ((ovf && !was) || pause > 1000000 || fill > s->n / 2) {
		u32 note[3] = { min_t(u64, pause / 1000, U32_MAX), fill, ovf };

		if (smp_load_acquire(&scr.str.b))
			scr_stream_note(&scr.str, SCR_NOTE_PDF, note, sizeof(note));
	}
	was = ovf;
}

static int scr_vid_thread(void *unused)
{
	struct scr_ring *s = &scr.vrx;
	int since = 0;
	u64 last = 0, pause = 0, t, checked = 0;

	set_user_nice(current, -20);
	while (!kthread_should_stop()) {
		struct ring_desc *d = &s->r->descriptors[s->tail];
		u32 w = READ_ONCE(*((u32 *)d + 2));
		int len, pdf;

		if (!READ_ONCE(scr.on)) {
			last = 0;
			usleep_range(1000, 2000);
			continue;
		}
		t = ktime_get_ns();		/* the time between two passes: how long the thread was held up */
		if (last) {
			u64 g = t - last;

			if (g > 1000000)
				WRITE_ONCE(scr.v_long, scr.v_long + 1);
			if (g > pause) {
				pause = g;
				if (pause > READ_ONCE(scr.v_pause))
					WRITE_ONCE(scr.v_pause, pause);
			}
		}
		last = t;

		if (!(w >> 20 & RING_DESC_COMPLETED)) {
			if (since) {
				dma_wmb();
				ring_iowrite_cons(s->r, s->head);
				since = 0;
			}
			if (t - checked >= 1000000) {	/* empty: measure anyway, at most once a millisecond */
				scr_vid_check(s, pause, true);
				pause = 0;
				checked = t;
			}
			cond_resched();
			cpu_relax();
			continue;
		}
		dma_rmb();
		len = w & 0xfff;
		pdf = w >> 12 & 15;
		scr.pdf[pdf]++;
		scr.bytes += len;
		if (s->bsz > SCR_BUF && !len)
			len = SCR_FRAME_BUF;		/* frame mode: 0 means 4096 */
		if (len > s->bsz) {
			scr.bad++;
			len = s->bsz;
		}
		if (scr.cap_on) {
			if (scr.cap_len + 4 + ALIGN(len, 4) <= SCR_CAP) {
				*(u32 *)(scr.cap + scr.cap_len) = w;
				memcpy(scr.cap + scr.cap_len + 4, s->buf + s->tail * s->bsz, ALIGN(len, 4));
				scr.cap_len += 4 + ALIGN(len, 4);
			} else {
				scr.cap_on = false;
			}
		}
		if (s->bsz == SCR_BUF && smp_load_acquire(&scr.str.b))
			scr_stream_put(&scr.str, w, s->buf + s->tail * s->bsz, len, READ_ONCE(scr.link) >> 9 & 7,
				       pdf == 2 ? ktime_get_ns() : 0);
		s->tail = (s->tail + 1) % s->n;
		scr_post(s);
		if (++since >= 64) {
			scr_vid_check(s, pause, false);
			pause = 0;
			checked = t;
			dma_wmb();
			ring_iowrite_cons(s->r, s->head);
			since = 0;
			cond_resched();
		}
	}
	return 0;
}

static ssize_t scr_log_read(struct file *f, char __user *u, size_t n, loff_t *o)
{
	return simple_read_from_buffer(u, n, o, scr.log, scr.log_len);
}
static ssize_t scr_cap_read(struct file *f, char __user *u, size_t n, loff_t *o)
{
	return simple_read_from_buffer(u, n, o, scr.cap, scr.cap_len);
}
static ssize_t scr_stat_read(struct file *f, char __user *u, size_t n, loff_t *o)
{
	void __iomem *io = scr.nhi->iobase;
	char b[1300];
	int l = 0, i;

	for (i = 0; i < 16; i++)
		if (scr.pdf[i])
			l += scnprintf(b + l, sizeof(b) - l, "kind %d: %llu  ", i, scr.pdf[i]);
	l += scnprintf(b + l, sizeof(b) - l, "messages out %u in %u no room %u unanswered %u  ", scr.sent_all, scr.got_all, scr.full, scr.lost);
	l += scnprintf(b + l, sizeof(b) - l, "bytes %llu bad %llu kept %zu keeping %d", scr.bytes, scr.bad, scr.cap_len, scr.cap_on);
	if (scr.str.b)
		l += scnprintf(b + l, sizeof(b) - l, " stream %llu MB waiting %llu dropped %llu frames %llu", scr.str.size >> 20,
			       READ_ONCE(scr.str.head) - READ_ONCE(scr.str.tail), READ_ONCE(scr.str.dropped), READ_ONCE(scr.str.stamps));
	l += scnprintf(b + l, sizeof(b) - l, " ring 9 overflow reads %u new %u pauses over 1 ms %u", scr.v_ovf_reads, scr.v_ovf_new, scr.v_long);
	l += scnprintf(b + l, sizeof(b) - l, "\n");
	for (i = 0; i < 3; i++) {
		struct scr_ring *q = i == 0 ? &scr.atx : i == 1 ? &scr.arx : &scr.vrx;
		u32 base = (i ? 0x8000 : 0) + q->r->hop * 16, opt = (i ? REG_RX_OPTIONS_BASE : REG_TX_OPTIONS_BASE) + q->r->hop * 32;
		u32 *d = (u32 *)&q->r->descriptors[0];

		l += scnprintf(b + l, sizeof(b) - l, "ring %d: %08x %08x %08x %08x options %08x %08x, ours %llx head %d tail %d, first %08x %08x %08x %08x\n",
			       i, ioread32(io + base), ioread32(io + base + 4), ioread32(io + base + 8), ioread32(io + base + 12),
			       ioread32(io + opt), ioread32(io + opt + 4), (u64)q->r->descriptors_dma, q->head, q->tail, d[0], d[1], d[2], d[3]);
	}
	l += scnprintf(b + l, sizeof(b) - l, "ring 0: tx %08x %08x options %08x rx %08x %08x options %08x caps %08x\n", ioread32(io + 8), ioread32(io + 12),
		       ioread32(io + REG_TX_OPTIONS_BASE), ioread32(io + 0x8008), ioread32(io + 0x800c), ioread32(io + REG_RX_OPTIONS_BASE), ioread32(io + REG_CAPS));
	return simple_read_from_buffer(u, n, o, b, l);
}
/* waiting in our queue, not acknowledged in a row, no room, out, in: short, it is read all the time */
static ssize_t scr_now_read(struct file *f, char __user *u, size_t n, loff_t *o)
{
	char b[80];
	u32 v = ioread32(ring_desc_base(scr.atx.r) + 8);
	int l = scnprintf(b, sizeof(b), "%u %u %u %u %u\n", ((v >> 16) + scr.atx.n - (v & 0xffff)) % scr.atx.n,
			  scr.lost, scr.full, scr.sent_all, scr.got_all);

	return simple_read_from_buffer(u, n, o, b, l);
}
/* "dark <0|1> times <n>": the Mac's display is off now (1), and how often it went off (tb-show, tb-number-test.py) */
static ssize_t scr_dark_read(struct file *f, char __user *u, size_t n, loff_t *o)
{
	char b[40];
	int l = scnprintf(b, sizeof(b), "dark %d times %u\n", READ_ONCE(scr.dark), READ_ONCE(scr.darks));

	return simple_read_from_buffer(u, n, o, b, l);
}
/* tb-show reads here. Nothing for about 100 ms: 0, tb-show decides. The owner is set like for the other files: when a debugfs
 * file is closed, full_proxy_release() (fs/debugfs/file.c) still reads real_fops->release and calls fops_put(real_fops), so
 * the driver must not be gone while tb-show has it open. With the owner, rmmod refuses instead; tb-number-test.py stops
 * tb-show before it unloads the driver. */
static ssize_t scr_stream_read(struct file *f, char __user *u, size_t n, loff_t *o)
{
	long r = -ENODEV;
	int i;

	if (!mutex_trylock(&scr_stream_reader))
		return -EBUSY;
	for (i = 0; i < 200 && smp_load_acquire(&scr.str.b); i++) {
		r = scr_stream_take(&scr.str, (u8 __user *)u, n);
		if (r || signal_pending(current))
			break;
		usleep_range(500, 1000);
	}
	mutex_unlock(&scr_stream_reader);
	return r == 0 && signal_pending(current) ? -EINTR : r;
}
static const struct file_operations scr_stream_ops = { .owner = THIS_MODULE, .read = scr_stream_read };
static const struct file_operations scr_now_ops = { .owner = THIS_MODULE, .read = scr_now_read };
static const struct file_operations scr_dark_ops = { .owner = THIS_MODULE, .read = scr_dark_read };
static const struct file_operations scr_log_ops = { .owner = THIS_MODULE, .read = scr_log_read };
static const struct file_operations scr_cap_ops = { .owner = THIS_MODULE, .read = scr_cap_read };
static const struct file_operations scr_stat_ops = { .owner = THIS_MODULE, .read = scr_stat_read };

/* without a Mac: n messages one by one, wherever path 5:8 leads; does the chip take them all? */
static void scr_sink(unsigned int n)
{
	struct scr_ring *s = &scr.atx;
	unsigned int i, us;

	for (i = 0; i < n; i++) {
		struct ring_desc *d = &s->r->descriptors[s->head];

		scr_tx32(1, i << 8);
		for (us = 0; us < 20000 && !(READ_ONCE(*((u32 *)d + 2)) >> 20 & RING_DESC_COMPLETED); us += 10)
			usleep_range(10, 20);
		if (us >= 20000)
			break;
	}
	scr_log("sink: %u of %u taken, queue %d\n", i, n, s->n);
}

void revive_screen_stop(void);
void revive_screen_stop(void)
{
	debugfs_remove_recursive(scr.dir);
	if (!IS_ERR_OR_NULL(scr.aux))
		kthread_stop(scr.aux);
	if (!IS_ERR_OR_NULL(scr.vid))
		kthread_stop(scr.vid);
	if (scr.nhi) {
		scr_ring_free(&scr.arx);
		scr_ring_free(&scr.atx);
		scr_ring_free(&scr.vrx);
	}
	vfree(scr.log);
	vfree(scr.cap);
	vfree(scr.dpcd);
	vfree(scr.str.b);
	memset(&scr, 0, sizeof(scr));
}

/* the message part of a command: "start", "stop", "plug", "unplug", "keep", "edid <hex>", "dpcd <address> <hex>",
 * "train none", "train <ms>" (both answers after that time),
 * "train sync:<ms>" (the second only after the clock sync packets) or "train link:<ms>" (only SET_LINK back, USB4 spec 13.8.6),
 * "stream <MB>" (ring 9 to debugfs "stream" for tb-show, 1-64 MB, rounded down to a power of two; once per start),
 * "vid fifo" / "vid normal" (the video thread real-time, SCHED_FIFO 50, or back to normal at nice -20) */
int revive_screen(struct tb_nhi *nhi, const char *val);
int revive_screen(struct tb_nhi *nhi, const char *val)
{
	static const u8 caps[] = { 0x12, 0x0a, 0x84, 0x01, 0x01, 0x00, 0x01, 0x00 };
	static const u8 status[] = { 0x41, 0x00, 0x77, 0x77, 0x01, 0x01, 0x00, 0x00 };
	unsigned int a;
	int used, n;

	if (!strncmp(val, "stop", 4)) {
		revive_screen_stop();
		return 0;
	}
	if (sscanf(val, "vidframe %x %x", &scr_vf_sof, &scr_vf_eof) == 2) {
		if (scr.nhi)
			return -EBUSY;
		scr_vf_on = true;
		return 0;
	}
	if (!strncmp(val, "start", 5)) {
		if (scr.nhi)
			return -EBUSY;
		if (sscanf(val, "start %u", &a) != 1)
			a = SCR_AUX_N;
		a = clamp(a, 16u, 4096u);
		scr.nhi = nhi;
		scr.every = 100;
		scr.train = -1;
		scr.dark = 0; scr.darks = 0; scr.power_down = scr.log_all = false;
		WRITE_ONCE(revive_halt, false);
		scr.log = vzalloc(SCR_LOG);
		scr.cap = vzalloc(SCR_CAP);
		scr.dpcd = vzalloc(0x10000);
		if (!scr.log || !scr.cap || !scr.dpcd || scr_ring_new(&scr.arx, 8, a, false, false, 0, 0) ||
		    scr_ring_new(&scr.atx, 8, a, true, false, 0, 0) ||
		    scr_ring_new(&scr.vrx, 9, scr_vf_on ? SCR_FRAME_N : SCR_VID_N, false, scr_vf_on, scr_vf_sof, scr_vf_eof)) {
			scr_vf_on = false;
			revive_screen_stop();
			return -ENOMEM;
		}
		if (scr_vf_on)
			scr_log("ring 9 in frame mode: start mask %04x, end mask %04x, %d buffers of %d bytes\n", scr_vf_sof, scr_vf_eof, SCR_FRAME_N, SCR_FRAME_BUF);
		scr_vf_on = false;
		memcpy(scr.dpcd, caps, sizeof(caps));
		memcpy(scr.dpcd + 0x200, status, sizeof(status));
		scr.dpcd[0x600] = 1;
		scr.dpcd[0x2002] = 0x41;
		memcpy(scr.dpcd + 0x200c, status + 2, 4);
		scr.aux = kthread_create(scr_aux_thread, NULL, "revive-aux");
		scr.vid = kthread_create(scr_vid_thread, NULL, "revive-video");
		if (IS_ERR(scr.aux) || IS_ERR(scr.vid)) {
			revive_screen_stop();
			return -ENOMEM;
		}
		kthread_bind(scr.aux, 2);
		kthread_bind(scr.vid, 3);
		scr.dir = debugfs_create_dir("revive", NULL);
		debugfs_create_file("log", 0400, scr.dir, NULL, &scr_log_ops);
		debugfs_create_file("picture", 0400, scr.dir, NULL, &scr_cap_ops);
		debugfs_create_bool("halt", 0600, scr.dir, &revive_halt);
		debugfs_create_u32("links", 0400, scr.dir, &scr.links);
		debugfs_create_file("now", 0400, scr.dir, NULL, &scr_now_ops);
		debugfs_create_file("dark", 0400, scr.dir, NULL, &scr_dark_ops);
		debugfs_create_file("count", 0400, scr.dir, NULL, &scr_stat_ops);
		debugfs_create_file("stream", 0400, scr.dir, NULL, &scr_stream_ops);
		debugfs_create_u64("stream-dropped", 0400, scr.dir, &scr.str.dropped);
		wake_up_process(scr.aux);
		wake_up_process(scr.vid);
		return 0;
	}
	if (!scr.nhi)
		return -ENODEV;
	if (!strncmp(val, "listen", 6)) {
		scr.again = ktime_add_ms(ktime_get(), 3600000);
		scr.on = true;
	} else if (!strncmp(val, "plug", 4)) {
		scr.again = 0;
		scr.plugged = true;
		scr.on = true;
	} else if (!strncmp(val, "unplug", 6)) {
		scr.plugged = false;
	} else if (sscanf(val, "sink %u", &a) == 1) {
		if (scr.on)
			return -EBUSY;
		scr_sink(min(a, 5000u));
	} else if (sscanf(val, "every %u", &a) == 1) {
		scr.every = clamp(a, 5u, 10000u);
	} else if (!strncmp(val, "train none", 10)) {
		WRITE_ONCE(scr.train, -1);
	} else if (sscanf(val, "train link:%u", &a) == 1) {
		scr.sync = false;
		scr.only_link = true;
		WRITE_ONCE(scr.train, min(a, 1000u));
	} else if (sscanf(val, "train sync:%u", &a) == 1) {
		scr.only_link = false;
		scr.sync = true;
		WRITE_ONCE(scr.train, min(a, 1000u));
	} else if (sscanf(val, "train %u", &a) == 1) {
		scr.only_link = false;
		scr.sync = false;
		WRITE_ONCE(scr.train, min(a, 1000u));
	} else if (sscanf(val, "stream %u", &a) == 1) {
		u8 *b;

		if (scr.str.b)
			return -EBUSY;
		a = rounddown_pow_of_two(clamp(a, 1u, 64u));
		b = vzalloc((size_t)a << 20);
		if (!b)
			return -ENOMEM;
		scr.str.size = (u64)a << 20;
		smp_store_release(&scr.str.b, b);	/* the video thread starts using it */
	} else if (!strncmp(val, "vid fifo", 8)) {
		sched_set_fifo(scr.vid);
		scr_log("video thread: SCHED_FIFO\n");
	} else if (!strncmp(val, "vid normal", 10)) {
		sched_set_normal(scr.vid, -20);
		scr_log("video thread: normal, nice -20\n");
	} else if (!strncmp(val, "go", 2)) {
		scr.again = 0;
	} else if (!strncmp(val, "irq", 3)) {
		scr_config(0x0d, 0);
	} else if (!strncmp(val, "keep", 4)) {
		scr.cap_on = false;
		msleep(20);
		scr.cap_len = 0;
		scr.cap_on = true;
	} else if (!strncmp(val, "edid ", 5)) {
		n = min_t(int, strspn(val + 5, "0123456789abcdef") / 2, 256);
		return hex2bin(scr.edid, val + 5, n);
	} else if (sscanf(val, "dpcd %x %n", &a, &used) == 1) {
		n = strspn(val + used, "0123456789abcdef") / 2;
		if (a + n > 0x10000)
			return -EINVAL;
		return hex2bin(scr.dpcd + a, val + used, n);
	} else {
		return -EINVAL;
	}
	return 0;
}
