/*
 * tb-show's test (show-test.sh, in Docker): the outer parts of tb-show replaced.
 * Source: a kept picture file played at its real speed (60 frames a second) through the driver's own stream code (the part of
 * test-driver/screen.c between "stream: begin" and "stream: end", compiled here), as the video thread would.
 * Screen: flips at 60 Hz and checks every frame it gets against the reference frames (sst_ref.py's output): none may be broken.
 *   SIM_FILE=<kept file> SIM_REF=<reference .rgb> SIM_PASSES=3 SIM_MB=8 SIM_EXPECT=normal|slow-show|slow-read ./tb-show-sim
 * At the end it prints SIM OK or SIM FAILED with the reasons; the exit code is 0 or 1.
 */
#define _GNU_SOURCE
#include "tb-show.h"
#include "sst.h"
#include <pthread.h>
#include <errno.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

typedef uint8_t u8; typedef uint32_t u32; typedef uint64_t u64;
#define SCR_USER
#define SCR_COPY_OUT(to, from, n) (memcpy(to, from, n), 0)
#define ALIGN(x, a) (((x) + (a) - 1) & ~((a) - 1))
#define min_t(t, a, b) ((t)(a) < (t)(b) ? (t)(a) : (t)(b))
#define smp_load_acquire(p) __atomic_load_n(p, __ATOMIC_ACQUIRE)
#define smp_store_release(p, v) __atomic_store_n(p, v, __ATOMIC_RELEASE)
#include "stream-kernel.inc"

static struct scr_stream S;
struct pk { u32 w, len; const u8 *p; };
static struct pk *pk; static size_t npk, first_edge, nframes, *edge;
static int passes = 3; static double period = 1000.0 / 60;
static volatile int fed; static double fed_at;
static u8 *ref; static size_t ref_n, fsize; static u64 *ref_hash; static size_t nref;
static uint64_t broken, checked;
static double vs0;
/* SIM_PAUSE_MS=<ms>: the packets stop that long at the start of the second pass; SIM_DARK=1: and the driver says "display off" meanwhile */
static volatile int sim_dark; static double pause_ms; static int pause_dark;
/* SIM_IDLE=1: idle packets during the pause (a real blanking packet with VB-ID set, about 33,000 a second, as the Mac in display
 * sleep, run I); SIM_STOP_AFTER_PAUSE=1: then nothing more; SIM_IDLE_FIRST_MS=<ms>: idle packets that long before the first frame */
static int pause_idle, stop_after; static double idle_first_ms;
static double first_fail_ms, ff0, retake_after; static int sim_ready, sim_fixed, retakes, commit_fails;

static u8 *load(const char *f, size_t *n)
{
	FILE *fp = fopen(f, "rb"); if (!fp) { perror(f); exit(2); }
	fseek(fp, 0, SEEK_END); *n = ftell(fp); fseek(fp, 0, SEEK_SET);
	u8 *b = malloc(*n + 256); if (!b || fread(b, 1, *n, fp) != *n) exit(2); fclose(fp); return b;
}
static u64 hash(const u8 *p, size_t n)
{
	u64 h = 1469598103934665603ull, w;
	for (size_t i = 0; i + 8 <= n; i += 8) { memcpy(&w, p + i, 8); h = (h ^ w) * 1099511628211ull; }
	for (size_t i = n & ~7ul; i < n; i++) h = (h ^ p[i]) * 1099511628211ull;
	return h;
}
static void sleep_until(double t) { double d; while ((d = t - now_ms()) > 0) usleep(d > 2 ? (useconds_t)((d - 1) * 1000) : 100); }

static void idle_for(double ms)
{
	double end = now_ms() + ms;
	size_t e = edge[0];
	while (now_ms() < end) {
		struct timespec ts; clock_gettime(CLOCK_MONOTONIC, &ts);
		for (int i = 0; i < 33; i++)
			scr_stream_put(&S, pk[e].w, pk[e].p, pk[e].len, 4, (u64)ts.tv_sec * 1000000000ull + ts.tv_nsec);
		sleep_until(now_ms() + 1);
	}
}

/* the video thread: every packet at its time, frame k of pass q starting at t0 + (q * frames + k) * period */
static void *feeder(void *unused)
{
	(void)unused;
	double t0 = now_ms() + 50;
	if (idle_first_ms > 0) { idle_for(idle_first_ms); t0 = now_ms() + 50; }
	for (int q = 0; q < passes; q++)
		for (size_t k = 0; k < nframes; k++) {
			if (q == 1 && k == 0) {		/* one note, as the video thread writes it: held up 1.5 ms, ring 9 overflow */
				u32 note[3] = { 1500, 4000, 1 };
				scr_stream_note(&S, 13, note, sizeof note);
				if (pause_ms > 0) {
					double p0 = now_ms();
					sim_dark = pause_dark;
					if (pause_idle) idle_for(pause_ms); else sleep_until(now_ms() + pause_ms);
					sim_dark = 0; t0 += (long)((now_ms() - p0) / period + 1) * period;	/* whole frames: the vsync phase stays */
					if (stop_after) { fed_at = now_ms(); fed = 1; return NULL; }
				}
			}
			size_t a = edge[k], b = edge[k + 1];
			for (size_t i = a; i < b; i++) {
				if ((i - a) % 128 == 0) sleep_until(t0 + (q * nframes + k + (double)(i - a) / (b - a)) * period);
				struct timespec ts; clock_gettime(CLOCK_MONOTONIC, &ts);
				scr_stream_put(&S, pk[i].w, pk[i].p, pk[i].len, 4, (u64)ts.tv_sec * 1000000000ull + ts.tv_nsec);
			}
		}
	{	/* the next frame start, so that the last frame ends */
		struct timespec ts; clock_gettime(CLOCK_MONOTONIC, &ts);
		size_t i = edge[nframes];
		scr_stream_put(&S, pk[i].w, pk[i].p, pk[i].len, 4, (u64)ts.tv_sec * 1000000000ull + ts.tv_nsec);
	}
	fed_at = now_ms(); fed = 1;
	return NULL;
}

int src_open(int argc, char **argv)
{
	(void)argc; (void)argv;
	const char *f = getenv("SIM_FILE"), *r = getenv("SIM_REF");
	if (!f || !r) { fprintf(stderr, "SIM_FILE and SIM_REF needed\n"); return -1; }
	if (getenv("SIM_PASSES")) passes = atoi(getenv("SIM_PASSES"));
	if (getenv("SIM_PAUSE_MS")) pause_ms = atof(getenv("SIM_PAUSE_MS"));
	pause_dark = getenv("SIM_DARK") && atoi(getenv("SIM_DARK"));
	pause_idle = getenv("SIM_IDLE") && atoi(getenv("SIM_IDLE"));
	stop_after = getenv("SIM_STOP_AFTER_PAUSE") && atoi(getenv("SIM_STOP_AFTER_PAUSE"));
	if (getenv("SIM_FIRST_FAIL_MS")) first_fail_ms = atof(getenv("SIM_FIRST_FAIL_MS"));
	if (getenv("SIM_IDLE_FIRST_MS")) idle_first_ms = atof(getenv("SIM_IDLE_FIRST_MS"));
	size_t n; u8 *b = load(f, &n);
	ref = load(r, &ref_n);
	pk = malloc(sizeof *pk * (n / 8 + 1)); edge = malloc(sizeof *edge * (n / 8 + 1));
	bool in_vb = false; size_t ne = 0;
	for (size_t i = 0; i + 4 <= n; ) {
		u32 w = b[i] | b[i + 1] << 8 | b[i + 2] << 16 | (u32)b[i + 3] << 24, len = w & 0xfff, pdf = w >> 12 & 15;
		if (i + 4 + len > n) break;
		bool vb = pdf == 2 && len >= 5 && (b[i + 8] & 1);
		if (vb && !in_vb) edge[ne++] = npk;
		if (pdf == 1 || (pdf == 2 && !vb)) in_vb = false; else if (vb) in_vb = true;
		pk[npk++] = (struct pk){ w, len, b + i + 4 }; i += 4 + ALIGN(len, 4);
	}
	if (ne < 3) { fprintf(stderr, "not enough frames in %s\n", f); return -1; }
	/* whole frames only: from the first frame start to the last, so that the passes join cleanly */
	first_edge = edge[0]; nframes = ne - 1;
	/* the reference frames' fingerprints before anything starts (1280 x 720 unless SIM_W / SIM_H say otherwise) */
	fsize = (size_t)(getenv("SIM_W") ? atoi(getenv("SIM_W")) : 1280) * (getenv("SIM_H") ? atoi(getenv("SIM_H")) : 720) * 3;
	nref = ref_n / fsize; ref_hash = malloc(sizeof *ref_hash * (nref + 1));
	for (size_t i = 0; i < nref; i++) ref_hash[i] = hash(ref + i * fsize, fsize);
	unsigned mb = getenv("SIM_MB") ? atoi(getenv("SIM_MB")) : 8;
	S.size = (u64)mb << 20; S.b = calloc(1, S.size);
	tb_log("sim: %zu packets, %zu whole frames, %d passes at %.1f Hz, stream %u MB", npk, nframes, passes, 1000 / period, mb);
	pthread_t t; pthread_create(&t, NULL, feeder, NULL); pthread_detach(t);
	return 0;
}
long src_read(uint8_t *b, size_t n)
{
	for (int i = 0; i < 200; i++) {		/* as the driver: wait up to ~100 ms for something */
		long r = scr_stream_take(&S, b, n);
		if (r) return r;
		usleep(500);
	}
	return 0;
}
uint64_t src_dropped(void) { return __atomic_load_n(&S.dropped, __ATOMIC_RELAXED); }
int src_dark(void) { return sim_dark; }

int disp_open(unsigned w, unsigned h)
{
	tb_log("sim: %zu reference frames, first frame %u x %u", nref, w, h);
	vs0 = now_ms();
	return 0;
}
/* SIM_FIRST_FAIL_MS=<ms>: the first commits fail that long (run J 13:32:01); SIM_RETAKE_FIXES=1: taking the screen again ends it */
int disp_ready(void) { return sim_ready; }
int disp_retake(void)
{
	retakes++; retake_after = now_ms() - ff0;
	if (getenv("SIM_RETAKE_FIXES") && atoi(getenv("SIM_RETAKE_FIXES"))) sim_fixed = 1;
	return 0;
}
int disp_show(const uint8_t *rgb, unsigned w, unsigned h)
{
	if (first_fail_ms > 0 && !sim_ready) {
		double t = now_ms();
		if (!ff0) ff0 = t;
		if (!sim_fixed && t - ff0 < first_fail_ms) { commit_fails++; return -1; }
	}
	sim_ready = 1;
	bool ok = (size_t)w * h * 3 == fsize;
	static u64 zero_hash; static bool zh;
	if (ok && !zh) { u8 *z = calloc(1, fsize); zero_hash = hash(z, fsize); free(z); zh = true; }
	u64 x = ok ? hash(rgb, fsize) : 0;
	bool zero = ok && x == zero_hash;			/* black: tb-show's "display off" frame, or a black frame of the Mac */
	if (ok && !zero) { ok = false; for (size_t i = 0; i < nref && !ok; i++) ok = ref_hash[i] == x; }
	checked++;
	if (!ok) broken++;
	double t = now_ms();			/* on the screen at the next 60 Hz flip */
	sleep_until(vs0 + ((long)((t - vs0) / period) + 1) * period);
	return 0;
}

static int cmpf(const void *a, const void *b) { float x = *(const float *)a, y = *(const float *)b; return (x > y) - (x < y); }
static double avg(size_t a, size_t b) { double s = 0; for (size_t i = a; i < b; i++) s += tb_delay[i]; return b > a ? s / (b - a) : 0; }

int disp_close(const char *why)
{
	const char *mode = getenv("SIM_EXPECT") ? getenv("SIM_EXPECT") : "normal";
	struct tb_counts c = tb_total; c.dropped = src_dropped();
	size_t n = c.delays < TB_DELAYS ? c.delays : TB_DELAYS;
	double mx = 0; for (size_t i = 0; i < n; i++) if (tb_delay[i] > mx) mx = tb_delay[i];
	double mid = avg(n / 3, 2 * n / 3), last = avg(2 * n / 3, n), end_after = fed ? now_ms() - fed_at : -1;
	uint64_t sent = (uint64_t)passes * nframes;
	int fails = 0;
#define CHECK(c, ...) do { if (!(c)) { fails++; printf("  FAIL: " __VA_ARGS__); printf("\n"); } } while (0)
	printf("sim %s: sent %llu frames, decoded %llu, shown %llu (checked %llu), skipped %llu, thrown away %llu, packets dropped %llu,\n"
	       "  delay avg %.1f max %.1f ms, middle third %.1f, last third %.1f; ended %.0f ms after the last packet: %s\n", mode,
	       (unsigned long long)sent, (unsigned long long)c.decoded, (unsigned long long)c.shown, (unsigned long long)checked,
	       (unsigned long long)c.skipped, (unsigned long long)c.thrown, (unsigned long long)c.dropped,
	       n ? c.delay_sum / c.delays : 0, mx, mid, last, end_after, why);
	CHECK(!broken, "%llu broken frames on the screen", (unsigned long long)broken);
	CHECK(checked == c.shown + c.blacks && (c.shown > 0 || !strcmp(mode, "screen-fail")), "frames shown %llu (+ %llu black), checked %llu", (unsigned long long)c.shown, (unsigned long long)c.blacks, (unsigned long long)checked);
	if (strcmp(mode, "pause") && strcmp(mode, "idle-stop") && strcmp(mode, "screen-fail"))
		CHECK(!strcmp(why, "the packets stopped") && end_after > 1400 && end_after < 2500, "end: %s, %.0f ms after the last packet", why, end_after);
	if (pause_ms <= 0)	/* after a pause the frames can land right on the vsync: 3 or 19 ms, by chance */
	CHECK(last <= mid + 10, "the delay grows: middle third %.1f ms, last third %.1f ms", mid, last);
	printf("  thrown away because:");
	for (int k = 0; k < SST_WHY_N; k++) if (c.why[k]) printf(" %s %llu", sst_why_name[k], (unsigned long long)c.why[k]);
	printf("%s; driver notes %llu (overflow %llu)%s%s\n", c.thrown ? "" : " -", (unsigned long long)c.notes, (unsigned long long)c.note_ovf,
	       tb_keep_file ? "; kept: " : "", tb_keep_file ? tb_keep_file : "");
	CHECK(c.why[SST_WHY_ECC] + c.why[SST_WHY_LEN] + c.why[SST_WHY_UNSUPPORTED] + c.why[SST_WHY_SIZE] == 0, "frames thrown away for a reason a loss can't cause");
	if (!strcmp(mode, "normal")) {
		CHECK(c.notes == 1 && c.note_ovf == 1, "the driver's note: %llu notes, %llu overflows", (unsigned long long)c.notes, (unsigned long long)c.note_ovf);
		CHECK(!c.dropped && !c.thrown && c.decoded == sent, "real speed: dropped %llu, thrown %llu, decoded %llu of %llu",
		      (unsigned long long)c.dropped, (unsigned long long)c.thrown, (unsigned long long)c.decoded, (unsigned long long)sent);
		CHECK(c.skipped * 20 <= c.decoded, "real speed: %llu of %llu frames skipped", (unsigned long long)c.skipped, (unsigned long long)c.decoded);
		CHECK(mx < 40, "real speed: delay up to %.1f ms", mx);
	} else if (!strcmp(mode, "slow-show")) {
		CHECK(!c.dropped && !c.thrown && c.decoded == sent, "slow screen: the reader must not suffer: dropped %llu, thrown %llu, decoded %llu of %llu",
		      (unsigned long long)c.dropped, (unsigned long long)c.thrown, (unsigned long long)c.decoded, (unsigned long long)sent);
		CHECK(c.skipped > c.decoded / 2, "slow screen: only %llu skipped", (unsigned long long)c.skipped);
		CHECK(mx < 100, "slow screen: delay up to %.1f ms", mx);
	} else if (!strcmp(mode, "dark") || !strcmp(mode, "idle")) {	/* 5 s display off ("dark", or idle packets): survived, black once, then every frame */
		CHECK(!c.dropped && !c.thrown && c.decoded == sent, "display off: dropped %llu, thrown %llu, decoded %llu of %llu",
		      (unsigned long long)c.dropped, (unsigned long long)c.thrown, (unsigned long long)c.decoded, (unsigned long long)sent);
		CHECK(c.darks == 1 && c.blacks == 1, "display off: %llu times, %llu black frames", (unsigned long long)c.darks, (unsigned long long)c.blacks);
	} else if (!strcmp(mode, "first-fail")) {	/* the first commits fail 0.5 s: tried again, no retake, then every frame on the screen */
		CHECK(commit_fails > 0 && c.retries == (u64)commit_fails && retakes == 0 && c.shown > 0 && c.decoded == sent && c.shown + c.skipped + c.retries >= c.decoded - 1,
		      "first commits fail 0.5 s: fails %d, retries %llu, retakes %d, shown %llu", commit_fails, (unsigned long long)c.retries, retakes, (unsigned long long)c.shown);
	} else if (!strcmp(mode, "retake")) {	/* they go on failing: after 1 s the screen is taken again, then it works */
		CHECK(retakes == 1 && retake_after > 950 && retake_after < 1300 && c.shown > 0 && c.decoded == sent,
		      "retake: %d after %.0f ms, shown %llu", retakes, retake_after, (unsigned long long)c.shown);
	} else if (!strcmp(mode, "screen-fail")) {	/* nothing helps: "the screen failed" after 3 s, one retake */
		CHECK(!strcmp(why, "the screen failed") && retakes == 1 && c.shown == 0 && now_ms() - ff0 > 2900 && now_ms() - ff0 < 4000,
		      "screen fails: end %s after %.0f ms, retakes %d, shown %llu", why, now_ms() - ff0, retakes, (unsigned long long)c.shown);
	} else if (!strcmp(mode, "idle-stop")) {	/* idle packets, then nothing at all: ends 1.5 s after the last idle packet */
		CHECK(fed && !strcmp(why, "the packets stopped") && end_after > 1400 && end_after < 2500 && c.blacks == 1,
		      "idle, then nothing: end %s %.0f ms after the last packet, black %llu", why, end_after, (unsigned long long)c.blacks);
	} else if (!strcmp(mode, "idle-first")) {	/* idle packets before the first frame, longer than --wait: no end, then every frame */
		CHECK(!c.dropped && !c.thrown && c.decoded == sent && c.darks == 1 && c.blacks == 0, "idle before the first frame: decoded %llu of %llu, thrown %llu, off %llu, black %llu",
		      (unsigned long long)c.decoded, (unsigned long long)sent, (unsigned long long)c.thrown, (unsigned long long)c.darks, (unsigned long long)c.blacks);
	} else if (!strcmp(mode, "pause")) {		/* the same pause without "display off": ends as before, during the pause */
		CHECK(!fed && !strcmp(why, "the packets stopped") && c.blacks == 0 && c.decoded < sent, "pause without display off: end %s, fed %d, black %llu, decoded %llu",
		      why, fed, (unsigned long long)c.blacks, (unsigned long long)c.decoded);
	} else if (!strcmp(mode, "slow-read")) {
		CHECK(c.dropped > 0, "slow reader: the driver dropped nothing");
		CHECK(c.decoded > 0 && c.decoded < sent, "slow reader: decoded %llu of %llu", (unsigned long long)c.decoded, (unsigned long long)sent);
		CHECK(mx < 250, "slow reader: delay up to %.1f ms", mx);
		CHECK(!getenv("SIM_KEEP") || tb_keep_file, "slow reader: no file with the packets around the first loss");
	}
	if (n) {
		static float s[TB_DELAYS]; memcpy(s, tb_delay, n * sizeof *s); qsort(s, n, sizeof *s, cmpf);
		printf("  delay: first %.1f %.1f %.1f, median %.1f, 95%% %.1f, 99%% %.1f, max %.1f ms\n", tb_delay[0], n > 1 ? tb_delay[1] : 0,
		       n > 2 ? tb_delay[2] : 0, s[n / 2], s[n * 95 / 100], s[n * 99 / 100], s[n - 1]);
	}
	printf(fails ? "SIM FAILED\n" : "SIM OK\n");
	fflush(stdout);
	return fails ? 1 : 0;
}
