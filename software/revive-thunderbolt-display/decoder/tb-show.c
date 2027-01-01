/*
 * tb-show: shows the Mac's picture, which arrives on ring 9 (Thunderbolt experiment), on iMac3's screen.
 *   tb-show [--wait <s>] [--keep <dir>] [--size <W>x<H>]   reads debugfs "stream" of the test driver (screen.c), started by tb-number-test.py (SHOW=1)
 *   tb-show --bench <file> <MB/s> the decoder's speed on this processor, from a kept picture file; exit 3 if below <MB/s>
 * Two threads: the reader takes the packets and decodes them (sst.c) without ever waiting for the screen; the screen thread
 * always takes the newest finished frame, so older ones are skipped and no delay builds up. If tb-show is too slow to read,
 * the driver throws packets away (whole frames) and counts them; it never waits for us.
 * Ends by itself: no frame within --wait seconds (90), no new frame for 1.5 s after the first, the stream gone, the screen
 * lost, SIGTERM. Not while the Mac's display is off: the driver says "dark" (its real sleep: SET_POWER 2, SET_LINK 0 lanes), or
 * packets still come after a SET_LINK with lanes but no frames (display sleep, run I: about 33,000 idle packets a second). Then
 * black, no time limit, the picture back with the next frame, and 10 s for it once "dark" is 0 again. The screen
 * lost, SIGTERM. Then the systemd unit puts the normal Revive Display screen back (ExecStopPost, tb-number-test.py).
 * Logs once a second: frames shown, skipped, packets dropped by the driver, frames thrown away (incomplete or damaged), and
 * the time from the frame's last packet (the driver's stamp) until it is on the screen, why frames were thrown away (the decoder's
 * first fault in each), and the driver's notes (kind 13: its video thread held up, ring 9 half full, ring 9 overflow).
 * --keep <dir>: the stream's last 64 MB are kept in memory; at the first frame thrown away from 5 s after the first frame on (the
 * losses at the start are a different kind: run E2's beat of 3 s came later), the next 32 MB are added and both go to
 * <dir>/loss-1.bin (records as in the driver's "picture" file, from a record start) and loss-1.txt. It may show the Mac's desktop:
 * never into git.
 * For tests only: TB_SHOW_SLOW_SHOW=<ms> (the screen thread waits that long more per frame), TB_SHOW_SLOW_READ=<MB/s> (the reader
 * takes at most that much), TB_SHOW_KEEP_AFTER=<s> (instead of the 5 s above).
 */
#define _GNU_SOURCE
#include "sst.h"
#include "tb-show.h"
#include <errno.h>
#include <pthread.h>
#include <signal.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

#define STAMP_PDF 15
#define LANES_PDF 14
#define NOTE_PDF 13

struct tb_counts tb_total;
const char *tb_keep_file;

/* the packets around the first loss: a ring of whole records (chunk starts remembered), then the part after, then a file */
#define HIST (64u << 20)
#define AFTER (32u << 20)
#define STARTS 65536
static const char *keep_dir;
static uint8_t *hist, *snap; static uint64_t hist_pos, starts[STARTS]; static unsigned nstart;
static size_t snap_len, snap_want; static int keep_state;	/* 0 watching, 1 collecting the part after, 2 written or writing */
static char keep_info[640];
static double keep_after_ms = 5000, first_frame_ms;	/* --keep: only a loss this long after the first frame (reader thread) */
static void *keep_write(void *unused)
{
	(void)unused;
	char f[600]; snprintf(f, sizeof f, "%s/loss-1.bin", keep_dir);
	FILE *o = fopen(f, "wb");
	if (o && fwrite(snap, 1, snap_len, o) == snap_len && !fclose(o)) {
		static char done[600]; snprintf(done, sizeof done, "%s", f); tb_keep_file = done;
		snprintf(f, sizeof f, "%s/loss-1.txt", keep_dir);
		if ((o = fopen(f, "w"))) { fputs(keep_info, o); fclose(o); }
		tb_log("packets around the first loss from %.0f s on kept: %s (%zu MB)", keep_after_ms / 1e3, done, snap_len >> 20);
	} else tb_log("packets around the first loss from %.0f s on NOT kept (%s)", keep_after_ms / 1e3, f);
	return NULL;
}
static void keep_finish(void)			/* from the reader, or at the end: whoever comes first */
{
	int one = 1;
	if (__atomic_compare_exchange_n(&keep_state, &one, 2, 0, __ATOMIC_ACQ_REL, __ATOMIC_ACQUIRE)) {
		pthread_t t; pthread_create(&t, NULL, keep_write, NULL); pthread_detach(t);
	}
}
static void keep_chunk(const uint8_t *b, size_t n)	/* whole records, as the reader parsed them */
{
	if (!keep_dir || !n || keep_state == 2) return;
	if (keep_state == 1) {
		size_t k = n < snap_want - snap_len ? n : snap_want - snap_len;
		memcpy(snap + snap_len, b, k); snap_len += k;
		if (snap_len == snap_want || k < n)		/* full (the last record may be cut) */
			keep_finish();
		return;
	}
	if (n > HIST) return;
	starts[nstart++ % STARTS] = hist_pos;
	for (size_t i = 0; i < n; ) {
		size_t o = (hist_pos + i) % HIST, k = n - i < HIST - o ? n - i : HIST - o;
		memcpy(hist + o, b + i, k); i += k;
	}
	hist_pos += n;
}
static void keep_trigger(const char *why, uint64_t frames, double after_ms)
{
	if (!keep_dir || keep_state) return;
	uint64_t from = hist_pos;			/* the oldest chunk start still in the ring */
	for (unsigned k = nstart > STARTS ? nstart - STARTS : 0; k < nstart; k++)
		if (starts[k % STARTS] + HIST >= hist_pos) { from = starts[k % STARTS]; break; }
	snap_want = (hist_pos - from) + AFTER;
	if (!(snap = malloc(snap_want))) { keep_state = 2; return; }
	for (uint64_t p = from; p < hist_pos; ) {
		size_t o = p % HIST, k = hist_pos - p < HIST - o ? hist_pos - p : HIST - o;
		memcpy(snap + (p - from), hist + o, k); p += k;
	}
	snap_len = hist_pos - from;
	snprintf(keep_info, sizeof keep_info, "first frame thrown away from %.1f s after the first frame on: after %llu frames, %.3f s after "
		 "the first frame, first fault: %s; %zu bytes before the moment it was thrown away (at the next frame start), up to %u MB after. "
		 "Times: kind 15 records (CLOCK_MONOTONIC ns).\n", keep_after_ms / 1e3, (unsigned long long)frames, after_ms / 1e3, why, snap_len, AFTER >> 20);
	keep_state = 1;
}
float tb_delay[TB_DELAYS];

double now_ms(void) { struct timespec t; clock_gettime(CLOCK_MONOTONIC, &t); return t.tv_sec * 1e3 + t.tv_nsec / 1e6; }
void tb_log(const char *fmt, ...)
{
	char tm[16]; time_t t = time(NULL); va_list a;
	strftime(tm, sizeof tm, "%H:%M:%S", localtime(&t));
	printf("%s ", tm); va_start(a, fmt); vprintf(fmt, a); va_end(a); printf("\n"); fflush(stdout);
}

/* three slots for finished frames: the newest, the one the screen thread converts, and one to write into */
struct slot { uint8_t *rgb; size_t cap; unsigned w, h; double stamp; };
static struct slot slot[3];
static int latest = -1, reading = -1;
static pthread_mutex_t mu = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t cv = PTHREAD_COND_INITIALIZER;
static double last_stamp, last_frame;		/* ms */
static volatile int reader_gone, screen_gone, stop;
static const char *reader_why = "";
static unsigned size_w, size_h;		/* --size: the picture size until a Main Stream Attribute packet says another (sst_size) */
static int repair = 1;			/* a line with a lost packet comes from the frame before (sst.h); TB_SHOW_REPAIR=0: the frame is thrown away */
static int slow_show_ms; static double slow_read_mbs;

static void on_frame(void *ctx, const uint8_t *rgb, unsigned w, unsigned h, uint64_t n)
{
	(void)ctx; (void)n;
	pthread_mutex_lock(&mu);
	int k = 0;
	while (k == latest || k == reading) k++;	/* only this thread sets latest: k stays free */
	pthread_mutex_unlock(&mu);
	size_t need = (size_t)w * h * 3;
	if (need > slot[k].cap) {
		uint8_t *b = realloc(slot[k].rgb, need);
		if (!b) return;
		slot[k].rgb = b; slot[k].cap = need;
	}
	memcpy(slot[k].rgb, rgb, need);
	slot[k].w = w; slot[k].h = h; slot[k].stamp = last_stamp;
	pthread_mutex_lock(&mu);
	if (latest >= 0) tb_total.skipped++;		/* never shown: a newer one is there */
	latest = k; tb_total.decoded++; last_frame = now_ms();
	if (!first_frame_ms) first_frame_ms = last_frame;	/* read only by this thread (the reader calls on_frame) */
	pthread_cond_signal(&cv);
	pthread_mutex_unlock(&mu);
}

static volatile double last_packet;		/* the reader: the last packet of the Mac (any kind, lanes up), ms */
static uint32_t le32(const uint8_t *p) { return p[0] | p[1] << 8 | p[2] << 16 | (uint32_t)p[3] << 24; }

static void *reader(void *unused)
{
	static uint8_t buf[1 << 20];
	size_t have = 0; unsigned lanes = 0; uint64_t thrown_before = 0, why_before[SST_WHY_N] = { 0 }, rep_before = 0, repl_before = 0;	/* of decoders replaced at a lane change */
	struct sst d = { 0 };
	double t0 = now_ms(), taken = 0;
	int armed = 0; uint64_t thrown_armed = 0, why_armed[SST_WHY_N] = { 0 };	/* counts when the --keep wait was over */
	(void)unused;
	while (!stop) {
		long r = src_read(buf + have, sizeof buf - have);
		if (r < 0) { reader_why = "the stream is gone"; break; }
		if (!r) continue;
		have += r;
		size_t i = 0;
		while (have - i >= 4) {
			uint32_t w = le32(buf + i); unsigned len = w & 0xfff, pdf = w >> 12 & 15, rec = 4 + ((len + 3) & ~3u);
			if (len > 256) { reader_why = "a record the driver never writes: stream out of step"; goto out; }
			if (have - i < rec) break;
			const uint8_t *p = buf + i + 4;
			if (pdf == STAMP_PDF && len == 8) {
				uint64_t ns = le32(p) | (uint64_t)le32(p + 4) << 32;
				last_stamp = ns / 1e6;
			} else if (pdf == NOTE_PDF && len == 12) {
				uint32_t pause_us = le32(p), fill = le32(p + 4), ovf = le32(p + 8);
				pthread_mutex_lock(&mu);
				tb_total.notes++; tb_total.note_ovf += ovf & 1;
				if (pause_us / 1e3 > tb_total.note_pause_ms) tb_total.note_pause_ms = pause_us / 1e3;
				if (fill > tb_total.note_fill) tb_total.note_fill = fill;
				pthread_mutex_unlock(&mu);
			} else if (pdf == LANES_PDF && len == 4) {
				if (le32(p) != lanes) {
					thrown_before += d.st.dropped; rep_before += d.st.repaired; repl_before += d.st.repaired_lines;
					for (int k = 0; k < SST_WHY_N; k++) why_before[k] += d.st.why[k];
					sst_free(&d); lanes = le32(p);
					if (lanes) { sst_init(&d, lanes, on_frame, NULL); d.repair = repair; if (size_w) sst_size(&d, size_w, size_h); }
					tb_log("lanes %u", lanes);
				}
			} else if (lanes) {
				if (pdf >= 1 && pdf <= 4) last_packet = now_ms();
				sst_packet(&d, pdf, p, len);
			}
			i += rec;
		}
		keep_chunk(buf, i);
		memmove(buf, buf + i, have - i); have -= i;
		if (slow_read_mbs > 0) {		/* test: a slow reader */
			taken += r;
			double due = t0 + taken / (slow_read_mbs * 1e3);
			while (now_ms() < due) usleep(200);
		}
		if (keep_dir && !keep_state && first_frame_ms) {		/* the first frame thrown away after the wait */
			double after = now_ms() - first_frame_ms;
			if (!armed && after >= keep_after_ms) {
				armed = 1; thrown_armed = thrown_before + d.st.dropped;
				for (int k = 0; k < SST_WHY_N; k++) why_armed[k] = why_before[k] + d.st.why[k];
			} else if (armed && thrown_before + d.st.dropped > thrown_armed) {
				int k = 0; while (k < SST_WHY_N - 1 && why_before[k] + d.st.why[k] == why_armed[k]) k++;
				keep_trigger(sst_why_name[k], tb_total.decoded, after);
			}
		}
		pthread_mutex_lock(&mu);
		tb_total.thrown = thrown_before + d.st.dropped;
		tb_total.repaired = rep_before + d.st.repaired; tb_total.repaired_lines = repl_before + d.st.repaired_lines;
		for (int k = 0; k < SST_WHY_N; k++) tb_total.why[k] = why_before[k] + d.st.why[k];
		pthread_mutex_unlock(&mu);
	}
out:
	reader_gone = 1;
	pthread_mutex_lock(&mu); pthread_cond_signal(&cv); pthread_mutex_unlock(&mu);
	return NULL;
}

static int have_screen = -2;			/* -2: not tried yet */
static volatile int want_black;			/* main: the Mac's display is off, put black on the screen once */
/* the first frame: a failed commit is tried again with the newest frame for up to FIRST_TRY_MS; after RETAKE_MS the picture
 * session is ended and the screen taken again (run J 13:32:01: the first commit failed right after the screen was taken) */
#define FIRST_TRY_MS 3000
#define RETAKE_MS 1000
static double first_fail; static int retaken;
static int show_or_retry(const uint8_t *rgb, unsigned w, unsigned h)	/* 0 shown, 1 not yet (try again), -1 failed */
{
	if (!disp_show(rgb, w, h)) {
		if (first_fail > 0) { tb_log("the first frame is on the screen after %.1f s of retries", (now_ms() - first_fail) / 1e3); first_fail = 0; }
		return 0;
	}
	if (disp_ready()) return -1;
	double t = now_ms();
	if (first_fail <= 0) { first_fail = t; tb_log("the first frame didn't go up: trying again with the newest frame for up to %d s", FIRST_TRY_MS / 1000); }
	pthread_mutex_lock(&mu); tb_total.retries++; pthread_mutex_unlock(&mu);
	if (t - first_fail >= FIRST_TRY_MS) return -1;
	if (!retaken && t - first_fail >= RETAKE_MS) { retaken = 1; if (disp_retake()) tb_log("the screen could not be taken again"); }
	return 1;
}
static void *screen(void *unused)
{
	unsigned lw = 0, lh = 0; uint8_t *black = NULL;
	(void)unused;
	for (;;) {
		pthread_mutex_lock(&mu);
		while (latest < 0 && !stop && !reader_gone && !want_black) {
			struct timespec t; clock_gettime(CLOCK_REALTIME, &t); t.tv_nsec += 100000000;
			if (t.tv_nsec >= 1000000000) { t.tv_sec++; t.tv_nsec -= 1000000000; }
			pthread_cond_timedwait(&cv, &mu, &t);
		}
		if (stop || reader_gone) { pthread_mutex_unlock(&mu); break; }
		if (want_black && latest < 0) {
			want_black = 0; pthread_mutex_unlock(&mu);
			if (!have_screen && lw && (black || (black = calloc((size_t)lw * lh, 3)))) {
				if (disp_show(black, lw, lh)) { tb_log("the screen failed"); screen_gone = 1; break; }
				pthread_mutex_lock(&mu); tb_total.blacks++; pthread_mutex_unlock(&mu);
			}
			continue;
		}
		want_black = 0;
		reading = latest; latest = -1;
		struct slot *s = &slot[reading];
		pthread_mutex_unlock(&mu);
		static double tried_ms; static int said_none;
		if (have_screen == -2 || (have_screen && getenv("TB_SHOW_TAKE") && now_ms() - tried_ms >= 1000)) {	/* TB_SHOW_TAKE: again each second */
			have_screen = disp_open(s->w, s->h); tried_ms = now_ms();
			if (!have_screen) tb_log("first frame %u x %u: on the screen", s->w, s->h);
			else if (!said_none++) tb_log("no screen (a network or HDMI picture is showing, or no access): frames are only counted%s",
						      getenv("TB_SHOW_TAKE") ? ", the screen is tried again every second" : "");
		}
		int sr = have_screen ? 0 : show_or_retry(s->rgb, s->w, s->h);
		if (sr < 0) { tb_log("the screen failed"); screen_gone = 1; break; }
		if (sr > 0) { pthread_mutex_lock(&mu); reading = -1; pthread_mutex_unlock(&mu); continue; }
		if (s->w != lw || s->h != lh) { free(black); black = NULL; lw = s->w; lh = s->h; }
		double delay = now_ms() - s->stamp;
		if (slow_show_ms) usleep(slow_show_ms * 1000);
		pthread_mutex_lock(&mu);
		if (s->stamp > 0) {
			if (tb_total.delays < TB_DELAYS) tb_delay[tb_total.delays] = delay;
			tb_total.delays++; tb_total.delay_sum += delay; if (delay > tb_total.delay_max) tb_total.delay_max = delay;
		}
		tb_total.shown++; reading = -1;
		pthread_mutex_unlock(&mu);
	}
	return NULL;
}

static void on_term(int sig) { (void)sig; stop = 1; }

static int bench(const char *file, double need)
{
	FILE *f = fopen(file, "rb"); if (!f) { perror(file); return 2; }
	fseek(f, 0, SEEK_END); long n = ftell(f); fseek(f, 0, SEEK_SET);
	uint8_t *b = malloc(n); if (!b || fread(b, 1, n, f) != (size_t)n) return 2; fclose(f);
	uint64_t bytes = 0, frames = 0; double t0 = now_ms(), t;
	int cpu = sched_getcpu();
	do {
		struct sst d; sst_init(&d, 4, NULL, NULL);
		for (long i = 0; i + 4 <= n; ) {
			uint32_t w = le32(b + i); unsigned len = w & 0xfff;
			if (i + 4 + (long)len > n) break;
			sst_packet(&d, w >> 12 & 15, b + i + 4, len); bytes += len; i += 4 + ((len + 3) & ~3u);
		}
		frames += d.st.frames; sst_free(&d);
		t = now_ms() - t0;
	} while (t < 3000);
	double mbs = bytes / t / 1e3;
	printf("decoder: %.0f MB/s on CPU %d (%llu frames in %.1f s), needed: %.0f MB/s: %s\n", mbs, cpu, (unsigned long long)frames, t / 1e3, need,
	       mbs >= need ? "enough" : "TOO SLOW");
	return mbs >= need ? 0 : 3;
}

int main(int argc, char **argv)
{
	if (argc >= 4 && !strcmp(argv[1], "--bench")) return bench(argv[2], atof(argv[3]));
	double wait_s = 90;
	for (int i = 1; i + 1 < argc; i++) {
		if (!strcmp(argv[i], "--wait")) wait_s = atof(argv[i + 1]);
		if (!strcmp(argv[i], "--keep")) keep_dir = argv[i + 1];
		if (!strcmp(argv[i], "--size") && sscanf(argv[i + 1], "%ux%u", &size_w, &size_h) != 2) size_w = size_h = 0;
	}
	if (getenv("TB_SHOW_KEEP_AFTER")) keep_after_ms = atof(getenv("TB_SHOW_KEEP_AFTER")) * 1e3;
	if (keep_dir && !(hist = malloc(HIST))) keep_dir = NULL;
	if (getenv("TB_SHOW_REPAIR")) repair = atoi(getenv("TB_SHOW_REPAIR"));
	if (getenv("TB_SHOW_SLOW_SHOW")) slow_show_ms = atoi(getenv("TB_SHOW_SLOW_SHOW"));
	if (getenv("TB_SHOW_SLOW_READ")) slow_read_mbs = atof(getenv("TB_SHOW_SLOW_READ"));
	struct sigaction sa = { .sa_handler = on_term };
	sigaction(SIGTERM, &sa, NULL); sigaction(SIGINT, &sa, NULL); sigaction(SIGHUP, &sa, NULL);
	if (src_open(argc, argv)) return disp_close("no stream");
	tb_log("waiting for the picture (at most %.0f s)%s%s", wait_s, slow_show_ms ? ", screen slowed down (test)" : "", slow_read_mbs ? ", reader slowed down (test)" : "");
	pthread_t rt, st;
	pthread_create(&rt, NULL, reader, NULL);
	pthread_create(&st, NULL, screen, NULL);
	double start = now_ms(), next = start + 1000;
	struct tb_counts was = { 0 };
	const char *why = NULL;
	double dark_seen = -1e12, dark_from = 0; int dark_on = 0;	/* the Mac's display off: last seen, since when */
	while (!why) {
		usleep(50000);
		double t = now_ms();
		pthread_mutex_lock(&mu);
		struct tb_counts c = tb_total; double lf = last_frame;
		pthread_mutex_unlock(&mu);
		c.dropped = src_dropped();
		if (t >= next) {
			next += 1000;
			if (c.decoded || c.dropped)
				tb_log("shown %llu skipped %llu dropped packets %llu thrown away %llu delay avg %.1f max %.1f ms (all: shown %llu skipped %llu dropped %llu thrown %llu)",
				       (unsigned long long)(c.shown - was.shown), (unsigned long long)(c.skipped - was.skipped),
				       (unsigned long long)(c.dropped - was.dropped), (unsigned long long)(c.thrown - was.thrown),
				       c.delays > was.delays ? (c.delay_sum - was.delay_sum) / (c.delays - was.delays) : 0, c.delay_max,
				       (unsigned long long)c.shown, (unsigned long long)c.skipped, (unsigned long long)c.dropped, (unsigned long long)c.thrown);
			if (c.thrown > was.thrown) {
				char b[300] = ""; size_t l = 0;
				for (int k = 0; k < SST_WHY_N; k++)
					if (c.why[k] > was.why[k]) l += snprintf(b + l, sizeof b - l, "%s%s %llu", l ? ", " : "", sst_why_name[k], (unsigned long long)(c.why[k] - was.why[k]));
				tb_log("  thrown away because: %s", b);
			}
			if (c.repaired > was.repaired)
				tb_log("  repaired: %llu frames, %llu lines taken from the frame before", (unsigned long long)(c.repaired - was.repaired),
				       (unsigned long long)(c.repaired_lines - was.repaired_lines));
			if (c.notes > was.notes)
				tb_log("  driver notes %llu: ring 9 overflow %llu, longest pause %.2f ms, fullest %u", (unsigned long long)(c.notes - was.notes),
				       (unsigned long long)(c.note_ovf - was.note_ovf), c.note_pause_ms, c.note_fill);
			was = c; pthread_mutex_lock(&mu); tb_total.delay_max = 0; tb_total.note_pause_ms = 0; tb_total.note_fill = 0; pthread_mutex_unlock(&mu);
		}
		if (stop) why = "stopped (SIGTERM)";
		else if (reader_gone) why = reader_why;
		else if (screen_gone) why = "the screen failed";
		else if ((!c.decoded && t - start > wait_s * 1e3) || (c.decoded && t - lf > 1500)) {
			int dk = src_dark() == 1, idle = t - last_packet < (dark_on ? 1500 : 200);	/* display off: either sign; idle = packets still coming now */
			if (dk) dark_seen = t;				/* the 10 s after "dark" goes back to 0; idle packets need none */
			if (dk || idle) {
				if (!dark_on) {
					dark_on = 1; dark_from = t; want_black = c.decoded > 0;
					pthread_mutex_lock(&mu); tb_total.darks++; pthread_cond_signal(&cv); pthread_mutex_unlock(&mu);
					tb_log("the Mac's display is off (%s): %swaiting for the picture (no time limit)", dk ? "driver: dark" : "packets but no frames",
					       c.decoded ? "black on the screen, " : "");
				}
			} else if (t - dark_seen > 10000 || lf > dark_seen)	/* the picture was back (or never off): as before */
				why = c.decoded ? "the packets stopped" : "no picture came";
		}
		if (dark_on && lf > dark_from) { dark_on = 0; tb_log("the picture is back after %.1f s with the display off", (lf - dark_from) / 1e3); }
	}
	stop = 1;
	{
		char b[300] = ""; size_t l = 0;
		for (int k = 0; k < SST_WHY_N; k++)
			if (tb_total.why[k]) l += snprintf(b + l, sizeof b - l, "%s%s %llu", l ? ", " : "", sst_why_name[k], (unsigned long long)tb_total.why[k]);
		tb_log("end: %s. Shown %llu, skipped %llu, dropped packets %llu, thrown away %llu%s%s%s, driver notes %llu (ring 9 overflow %llu)", why,
		       (unsigned long long)tb_total.shown, (unsigned long long)tb_total.skipped, (unsigned long long)src_dropped(),
		       (unsigned long long)tb_total.thrown, l ? " (" : "", b, l ? ")" : "", (unsigned long long)tb_total.notes, (unsigned long long)tb_total.note_ovf);
	}
	if (keep_dir) {				/* the stream ended while the part after was collected: write what there is */
		keep_finish();
		for (int i = 0; i < 60 && keep_state == 2 && !tb_keep_file; i++) usleep(50000);
	}
	return disp_close(why);			/* threads may still sit in a read or a flip: exit() ends them */
}
