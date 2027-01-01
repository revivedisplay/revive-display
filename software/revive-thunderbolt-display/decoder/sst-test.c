/*
 * Test for sst.c with a kept picture file and the reference decoder's output (sst_ref.py):
 *   sst-test <kept picture file> <reference .rgb>
 * 1. every frame must match the reference byte for byte; 2. lost and damaged packets: only the frames they belong to may go
 * missing, all others must still match; random damage must not crash it (build with -fsanitize); 3. speed.
 */
#include "sst.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

struct pk { unsigned pdf, len; const uint8_t *p; uint64_t slot; };
static struct pk *pk; static size_t npk;
static uint8_t *ref; static size_t ref_frames, fsize;
static unsigned W, H;

struct got { uint64_t n, wrong; uint8_t *seen; };
static void check(void *ctx, const uint8_t *rgb, unsigned w, unsigned h, uint64_t slot)
{
	struct got *g = ctx;
	g->n++;
	if (w != W || h != H || slot >= ref_frames || memcmp(rgb, ref + slot * fsize, fsize)) { g->wrong++; return; }
	g->seen[slot] = 1;
}
static void count_only(void *ctx, const uint8_t *rgb, unsigned w, unsigned h, uint64_t slot) { (void)rgb; (void)w; (void)h; (void)slot; (*(uint64_t *)ctx)++; }

static uint8_t *load(const char *f, size_t *n)
{
	FILE *fp = fopen(f, "rb"); if (!fp) { perror(f); exit(2); }
	fseek(fp, 0, SEEK_END); *n = ftell(fp); fseek(fp, 0, SEEK_SET);
	uint8_t *b = malloc(*n ? *n : 1); if (fread(b, 1, *n, fp) != *n) exit(2); fclose(fp); return b;
}

/* runs the decoder over all packets; drop/flip decide per packet; returns frames seen (matching) per slot in g */
static struct sst_stats last_st;
static void run(struct got *g, int (*drop)(size_t), void (*flip)(size_t, uint8_t *, unsigned))
{
	struct sst d; static uint8_t tmp[4096];
	memset(g->seen, 0, ref_frames); g->n = g->wrong = 0;
	sst_init(&d, 4, check, g);
	for (size_t i = 0; i < npk; i++) {
		if (drop && drop(i)) continue;
		const uint8_t *p = pk[i].p;
		if (flip) { memcpy(tmp, p, pk[i].len); flip(i, tmp, pk[i].len); p = tmp; }
		sst_packet(&d, pk[i].pdf, p, pk[i].len);
	}
	last_st = d.st;
	sst_free(&d);
}

static int fails;
#define EXPECT(c, ...) do { if (!(c)) { fails++; printf("FAIL: " __VA_ARGS__); printf("\n"); } } while (0)

/* the slot (frame number) of each packet, from the clean stream: vertical blanks after the first one */
static void slots(void)
{
	uint64_t s = 0; int started = 0, content = 0;
	for (size_t i = 0; i < npk; i++) {
		if (pk[i].pdf == 2 && pk[i].p[4] & 1) {
			if (started && content) s++;
			started = 1; content = 0;
		}
		if (pk[i].pdf == 1 && started) content = 1;
		pk[i].slot = s;
	}
}
/* does this video packet end a line? (the L bit of any of its TU set headers) */
static int ends_line(const struct pk *k)
{
	for (unsigned i = 0; i + 4 <= k->len; ) {
		unsigned vc = k->p[i + 2] & 63; if (!vc) vc = 64;
		if (k->p[i] & 0x10) return 1;
		i += 4 + ((vc * 4 + 3) & ~3u);
	}
	return 0;
}
static size_t find(unsigned pdf, uint64_t slot, int nth, int with_last)
{
	for (size_t i = 0; i < npk; i++)
		if (pk[i].pdf == pdf && pk[i].slot == slot && (!with_last || (pdf == 1 && ends_line(&pk[i]))) && !nth--) return i;
	return (size_t)-1;
}

static size_t victim[64]; static int nvictim;
static int drop_victims(size_t i) { for (int k = 0; k < nvictim; k++) if (victim[k] == i) return 1; return 0; }
static size_t flip_at; static unsigned flip_byte; static uint8_t flip_mask;
static void flip_one(size_t i, uint8_t *p, unsigned len) { if (i == flip_at && flip_byte < len) p[flip_byte] ^= flip_mask; }
static uint64_t rnd = 88172645463325252ull;
static uint64_t xr(void) { rnd ^= rnd << 13; rnd ^= rnd >> 7; rnd ^= rnd << 17; return rnd; }
static uint8_t *damaged;
static int drop_random(size_t i) { return damaged[i] == 1; }
static void flip_random(size_t i, uint8_t *p, unsigned len) { if (damaged[i] == 2 && len) p[xr() % len] ^= 1 << (xr() % 8); }

static const char *whys(char *b, size_t n)
{
	size_t l = 0; b[0] = 0;
	for (int k = 0; k < SST_WHY_N; k++)
		if (last_st.why[k]) l += snprintf(b + l, n - l, "%s%s %llu", l ? ", " : "", sst_why_name[k], (unsigned long long)last_st.why[k]);
	return b;
}
static int want_why = -1;
/* one damaged slot: exactly that frame is missing, every other frame matches; thrown away for the expected reason */
static void only_lost(const char *what, uint64_t slot)
{
	struct got g = { .seen = calloc(ref_frames, 1) };
	run(&g, nvictim ? drop_victims : NULL, nvictim ? NULL : flip_one);
	int ok = !g.wrong && !g.seen[slot];
	for (uint64_t s = 0; s < ref_frames; s++) if (s != slot && !g.seen[s]) ok = 0;
	char wb[200]; whys(wb, sizeof wb);
	if (want_why >= 0 && (last_st.dropped != 1 || last_st.why[want_why] != 1)) {
		ok = 0; printf("FAIL: %s: expected one frame thrown away for \"%s\", got: %s\n", what, sst_why_name[want_why], wb);
	}
	want_why = -1;
	EXPECT(ok, "%s: %llu frames, %llu wrong, frame %llu %s", what, (unsigned long long)g.n, (unsigned long long)g.wrong, (unsigned long long)slot, g.seen[slot] ? "came out" : "missing");
	if (ok) printf("ok   %s: frame %llu thrown away (%s), the other %llu match\n", what, (unsigned long long)slot, wb, (unsigned long long)ref_frames - 1);
	free(g.seen); nvictim = 0;
}

/* the fault doesn't touch the picture: every frame still comes out and matches */
static void all_match(const char *what)
{
	struct got g = { .seen = calloc(ref_frames, 1) };
	run(&g, nvictim ? drop_victims : NULL, nvictim ? NULL : flip_one);
	uint64_t same = 0; for (size_t s = 0; s < ref_frames; s++) same += g.seen[s];
	EXPECT(same == ref_frames && !g.wrong, "%s: %llu of %zu frames match, %llu wrong", what, (unsigned long long)same, ref_frames, (unsigned long long)g.wrong);
	if (same == ref_frames && !g.wrong) printf("ok   %s: all %zu frames still identical\n", what, ref_frames);
	free(g.seen); nvictim = 0;
}

int main(int argc, char **argv)
{
	if (argc < 3) { fprintf(stderr, "usage: %s <kept picture file> <reference .rgb>\n", argv[0]); return 2; }
	size_t n, rn; uint8_t *b = load(argv[1], &n); ref = load(argv[2], &rn);
	pk = malloc(sizeof(*pk) * (n / 8 + 1));
	for (size_t i = 0; i + 4 <= n; ) {
		uint32_t w = b[i] | b[i + 1] << 8 | b[i + 2] << 16 | (uint32_t)b[i + 3] << 24; unsigned l = w & 0xfff;
		if (i + 4 + l > n) break;
		pk[npk++] = (struct pk){ w >> 12 & 15, l, b + i + 4, 0 }; i += 4 + ((l + 3) & ~3u);
	}
	slots();
	/* the size from the stream itself: one clean pass */
	{ struct sst d; uint64_t c = 0; sst_init(&d, 4, count_only, &c); for (size_t i = 0; i < npk; i++) sst_packet(&d, pk[i].pdf, pk[i].p, pk[i].len); W = d.width; H = d.height; sst_free(&d); }
	fsize = (size_t)W * H * 3; ref_frames = fsize ? rn / fsize : 0;
	printf("%zu packets, %u x %u from the MSA, %zu reference frames\n", npk, W, H, ref_frames);
	EXPECT(fsize && rn % fsize == 0 && ref_frames > 10, "reference size %zu is not whole frames of %u x %u", rn, W, H);

	/* 1. clean: every frame identical */
	struct got g = { .seen = calloc(ref_frames, 1) };
	run(&g, NULL, NULL);
	uint64_t same = 0; for (size_t s = 0; s < ref_frames; s++) same += g.seen[s];
	EXPECT(g.n == ref_frames && !g.wrong && same == ref_frames, "clean: %llu frames out, %llu wrong, %llu of %zu match", (unsigned long long)g.n, (unsigned long long)g.wrong, (unsigned long long)same, ref_frames);
	if (g.n == ref_frames && !g.wrong && same == ref_frames) printf("ok   clean: all %zu frames identical to the reference\n", ref_frames);

	/* 2. single faults, in frame 30 (a frame with content changes too) */
	size_t i;
#define NOT_FOUND(what) do { fails++; printf("FAIL: no packet found for: %s\n", what); } while (0)
	if ((i = find(1, 30, 100, 0)) == (size_t)-1) NOT_FOUND("one video packet lost (mid line)"); else { victim[nvictim++] = i; want_why = SST_WHY_LINE_SHORT; only_lost("one video packet lost (mid line)", 30); }
	if ((i = find(1, 30, 200, 1)) == (size_t)-1) NOT_FOUND("the packet with a line end lost"); else { victim[nvictim++] = i; want_why = SST_WHY_LINE_END_LOST; only_lost("the packet with a line end lost", 30); }
	if ((i = find(2, 30, 300, 0)) == (size_t)-1) NOT_FOUND("one blank start packet lost between lines"); else { victim[nvictim++] = i; all_match("one blank start packet lost between lines"); }
	if ((i = find(2, 31, 0, 0)) == (size_t)-1) NOT_FOUND("the first vertical blank after frame 30 lost"); else { victim[nvictim++] = i; all_match("the first vertical blank after frame 30 lost"); }
	if ((i = find(2, 30, 300, 0)) == (size_t)-1) NOT_FOUND("a blank start header between lines damaged (ECC)"); else { flip_at = i; flip_byte = 0; flip_mask = 0x40; want_why = SST_WHY_ECC; only_lost("a blank start header between lines damaged (ECC)", 30); }
	if ((i = find(1, 30, 50, 0)) == (size_t)-1) NOT_FOUND("a TU header damaged (ECC)"); else { flip_at = i; flip_byte = 1; flip_mask = 0x04; want_why = SST_WHY_ECC; only_lost("a TU header damaged (ECC)", 30); }
	if ((i = find(1, 30, 60, 0)) == (size_t)-1) NOT_FOUND("a TU header's check byte damaged"); else { flip_at = i; flip_byte = 3; flip_mask = 0xff; want_why = SST_WHY_ECC; only_lost("a TU header's check byte damaged", 30); }
	{ /* half of a frame gone: frames 40 */
		for (size_t k = 0; k < npk && nvictim < 64; k++) if (pk[k].slot == 40 && pk[k].pdf == 1 && k % 97 == 0) victim[nvictim++] = k;
		only_lost("many packets lost in one frame", 40);
	}
	if ((i = find(3, 20, 0, 0)) == (size_t)-1) NOT_FOUND("one MSA lost (the size stays from the frame before)"); else { victim[nvictim++] = i; all_match("one MSA lost (the size stays from the frame before)"); }

	/* 3. random: 1 in 2000 packets lost, 1 in 2000 with one bit flipped, 20 rounds. Frames without damage must all match; no crash */
	damaged = calloc(npk, 1);
	for (int round = 0; round < 20; round++) {
		uint8_t *hit = calloc(ref_frames + 2, 1);
		for (size_t k = 0; k < npk; k++) {
			uint64_t r = xr() % 2000; damaged[k] = r == 0 ? 1 : r == 1 ? 2 : 0;
			if (damaged[k] && pk[k].slot < ref_frames + 1) { hit[pk[k].slot] = 1; if (pk[k].pdf == 2 && pk[k].p[4] & 1 && pk[k].slot) hit[pk[k].slot - 1] = 1; }
			if (damaged[k] && pk[k].pdf == 3) hit[pk[k].slot] = hit[pk[k].slot + 1] = 1;
		}
		run(&g, drop_random, flip_random);
		uint64_t missing = 0;
		for (size_t s = 0; s < ref_frames; s++) if (!hit[s] && !g.seen[s]) missing++;
		EXPECT(!missing, "random round %d: %llu undamaged frames missing", round, (unsigned long long)missing);
		free(hit);
		if (round == 19 && !fails) printf("ok   random damage, 20 rounds: every undamaged frame came out identical, no crash\n");
	}

	/* 4. speed: the whole file again and again, frames only counted */
	struct timespec t0, t1; uint64_t frames = 0, bytes = 0; struct sst d;
	clock_gettime(CLOCK_MONOTONIC, &t0);
	do {
		sst_init(&d, 4, count_only, &frames);
		for (size_t k = 0; k < npk; k++) { sst_packet(&d, pk[k].pdf, pk[k].p, pk[k].len); bytes += pk[k].len; }
		sst_free(&d);
		clock_gettime(CLOCK_MONOTONIC, &t1);
	} while (t1.tv_sec - t0.tv_sec + (t1.tv_nsec - t0.tv_nsec) / 1e9 < 3);
	double s = t1.tv_sec - t0.tv_sec + (t1.tv_nsec - t0.tv_nsec) / 1e9;
	printf("speed: %.0f MB/s of packets, %.0f frames/s at %u x %u (one core); 2560 x 1440 at 60 Hz needs about 660 MB/s: %.1f x that\n",
	       bytes / s / 1e6, frames / s, W, H, bytes / s / 660e6);
	printf(fails ? "CHECK FAILED (%d)\n" : "CHECK OK\n", fails);
	return fails ? 1 : 0;
}
