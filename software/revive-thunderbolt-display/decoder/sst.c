/* see sst.h. USB4 spec 2.0: 10.5.1.1 video data, 10.5.1.2 main stream attributes, 10.5.1.3 blank start, 5.1.2.3 ECC */
#include "sst.h"
#include <stdlib.h>
#include <string.h>

static uint8_t crc8[256];

static void crc8_table(void)		/* CRC-8, poly 07h, init 0, most significant bit first */
{
	for (int i = 0; i < 256; i++) {
		uint8_t c = i;
		for (int b = 0; b < 8; b++)
			c = c & 0x80 ? (uint8_t)(c << 1 ^ 7) : (uint8_t)(c << 1);
		crc8[i] = c;
	}
}

uint8_t sst_ecc(uint32_t v)		/* over header bits 31:8 */
{
	if (!crc8[1]) crc8_table();
	return crc8[crc8[crc8[v >> 24] ^ (uint8_t)(v >> 16)] ^ (uint8_t)(v >> 8)];
}

static uint32_t be32(const uint8_t *p) { return (uint32_t)p[0] << 24 | p[1] << 16 | p[2] << 8 | p[3]; }

int sst_init(struct sst *d, unsigned lanes, void (*frame)(void *, const uint8_t *, unsigned, unsigned, uint64_t), void *ctx)
{
	memset(d, 0, sizeof(*d));
	if (lanes != 1 && lanes != 2 && lanes != 4)
		return -1;
	d->lanes = lanes; d->frame = frame; d->ctx = ctx;
	if (!crc8[1]) crc8_table();
	return 0;
}

void sst_free(struct sst *d)
{
	free(d->buf[0]); free(d->buf[1]);
	memset(d, 0, sizeof(*d));
}

/* symbols per lane in a whole line (8 bits per colour, RGB: 3 symbols a pixel, pixel x on lane x % lanes) */
static unsigned line_syms(const struct sst *d, unsigned lane)
{
	unsigned px = d->width / d->lanes + (lane < d->width % d->lanes);
	return px * 3;
}

const char *const sst_why_name[SST_WHY_N] = { "check byte", "length", "line too long", "line too short", "line end lost",
	"too many lines", "too few lines", "unsupported", "size" };

static void spoil(struct sst *d, uint64_t *count, enum sst_why why)
{
	if (!d->bad) d->first = why;
	d->bad = 1; (*count)++;
}

/*
 * Where a lost line (or a lost line end) of the frame being built is taken from. The same line of the last good frame, if the
 * line above is the same in both frames: nothing moves there, so that line is exactly right. Else the line above in this frame:
 * where the picture moves, a line from the frame before shows something that is no longer there, a doubled line hardly shows.
 * No good frame of this size yet (iMac1 loses packets in every frame at 2560 x 1440): the line above. NULL: neither is there.
 */
static const uint8_t *repair_src(const struct sst *d, unsigned y)
{
	size_t n = (size_t)d->width * 3;
	const uint8_t *cur = d->buf[d->back], *old = d->buf[d->back ^ 1];

	if (!y)
		return d->have_prev ? old : NULL;
	if (d->have_prev) {			/* "the same": the Mac's dithering changes still pixels by a step or two from frame to frame */
		const uint8_t *a = cur + (y - 1) * n, *b = old + (y - 1) * n;
		size_t moved = 0;

		for (size_t i = 0; i < n; i++)
			moved += (unsigned)(a[i] - b[i] + 3) > 6;
		if (moved <= n / 64)
			return old + y * n;
	}
	return cur + (y - 1) * n;
}

/* repair: line y of the frame being built comes from repair_src(). 0: not possible, the caller spoils the frame */
static int fix_row(struct sst *d, unsigned y)
{
	const uint8_t *src;

	if (!d->repair || d->bad || y >= d->height || d->fixed >= d->height / 16)
		return 0;
	src = repair_src(d, y);
	if (!src)
		return 0;
	memcpy(d->buf[d->back] + (size_t)y * d->width * 3, src, (size_t)d->width * 3);
	d->fixed++;
	return 1;
}

/*
 * The line's last packet got lost: a short one with the last few pixels and the line end mark (iMac1, 2560 x 1440: the chip
 * drops about 1 in 25 of them, they follow the packet before too closely). Everything before it is there, and the next line
 * starts with the next packet. So only the missing end of the line is filled in (from repair_src()) and the line is closed. 1: done. 0: not this case, the caller repairs the whole line or spoils the frame.
 */
static int close_tail(struct sst *d)
{
	unsigned L = d->lanes, max = line_syms(d, 0), y = d->line;
	const uint8_t *src;
	uint8_t *row;

	if (!d->repair || d->bad || y >= d->height || d->pos > max || max - d->pos > 64 || d->tails >= d->height / 4)
		return 0;
	src = repair_src(d, y);
	if (!src)
		return 0;
	row = d->buf[d->back] + (size_t)y * d->width * 3;
	for (unsigned s = d->pos; s < max; s++)
		for (unsigned k = 0; k < L; k++) {
			unsigned x = s / 3 * L + k;
			if (x < d->width)
				row[x * 3 + s % 3] = src[x * 3 + s % 3];
		}
	d->tails++; d->st.tails++;
	d->line++; d->pos = 0; d->line_open = 0;
	return 1;
}

static void end_line(struct sst *d)
{
	if (d->skipping) {			/* the rest of a line whose start ran into the line before */
		/* A burst of lost packets can run over several lines (iMac1, 2560 x 1440 at 55 Hz: 18 to 24 packets a few times a
		 * frame). All that came since the last good line start is counted: it needs at least this many lines. One is
		 * closed already (the one that overflowed); the others are closed here, each taken from the frame before. */
		unsigned max = line_syms(d, 0), need = max ? (unsigned)((d->run + max - 1) / max) : 2;
		if (need < 2) need = 2;
		for (unsigned k = 1; k < need; k++) {
			if (!fix_row(d, d->line))
				spoil(d, &d->st.bad_line, d->line >= d->height ? SST_WHY_LINES_MORE : SST_WHY_LINE_END_LOST);
			d->line++;
		}
		d->pos = 0; d->line_open = 0; d->skipping = 0;
		return;
	}
	/* lanes beyond the remainder have one pixel less: the slowest lane decides */
	if (d->line >= d->height)
		spoil(d, &d->st.bad_line, SST_WHY_LINES_MORE);
	else if (d->pos > line_syms(d, 0))
		spoil(d, &d->st.bad_line, SST_WHY_LINE_LONG);
	else if (d->pos < line_syms(d, 0) && !fix_row(d, d->line))
		spoil(d, &d->st.bad_line, SST_WHY_LINE_SHORT);
	d->line++; d->pos = 0; d->line_open = 0;
}

static void vertical_blank(struct sst *d)
{
	if (d->in_frame && (d->line || d->line_open)) {
		if (d->line_open)
			spoil(d, &d->st.bad_line, SST_WHY_LINE_END_LOST);
		if (!d->bad && d->line != d->height)
			spoil(d, &d->st.bad_line, d->line < d->height ? SST_WHY_LINES_FEWER : SST_WHY_LINES_MORE);
		if (!d->bad && !d->width)
			spoil(d, &d->st.bad_size, SST_WHY_SIZE);
		if (!d->bad) {
			d->st.frames++;
			if (d->fixed) { d->st.repaired++; d->st.repaired_lines += d->fixed; }
			d->have_prev = 1;
			if (d->frame)
				d->frame(d->ctx, d->buf[d->back], d->width, d->height, d->slot);
			d->back ^= 1;
		} else {
			d->st.dropped++;
			d->st.why[d->first]++;
		}
		d->slot++;
	} else if (!d->in_frame) {
		d->in_frame = 1;
	}
	d->line = 0; d->pos = 0; d->bad = 0; d->line_open = 0; d->skipping = 0; d->fixed = 0; d->tails = 0;
}

static void msa(struct sst *d, const uint8_t *p, unsigned len)
{
	uint8_t lg[4][9];			/* the four logical lanes of figure 10-32 (4 lanes: one each; 2: 0+2, 1+3; 1: all) */
	unsigned L = d->lanes;

	if (len < 40 || sst_ecc(be32(p)) != p[3]) {
		spoil(d, &d->st.bad_ecc, len < 40 ? SST_WHY_LEN : SST_WHY_ECC);
		return;
	}
	for (unsigned i = 0; i < 36; i++) {
		unsigned phys = i % L, at = i / L;
		lg[phys + at / 9 * L][at % 9] = p[4 + i];
	}
	unsigned w = lg[2][3] << 8 | lg[2][4], h = lg[2][5] << 8 | lg[2][6];
	d->htotal = lg[0][3] << 8 | lg[0][4]; d->vtotal = lg[0][5] << 8 | lg[0][6]; d->misc0 = lg[3][6];
	if ((d->misc0 >> 1 & 3) != 0 || (d->misc0 >> 5 & 7) != 1) {	/* RGB, 8 bits per colour only */
		spoil(d, &d->st.unsupported, SST_WHY_UNSUPPORTED);
		return;
	}
	if (!w || !h || w > 8192 || h > 8192) {
		spoil(d, &d->st.bad_size, SST_WHY_SIZE);
		return;
	}
	if (w != d->width || h != d->height) {
		int inside = d->line || d->line_open;

		if (sst_size(d, w, h) || inside)
			spoil(d, &d->st.bad_size, SST_WHY_SIZE);	/* no memory, or the size changed inside a frame */
	}
}

int sst_size(struct sst *d, unsigned w, unsigned h)
{
	size_t need = (size_t)w * h * 3;

	if (!w || !h || w > 8192 || h > 8192)
		return -1;
	if (need > d->cap) {
		uint8_t *a = realloc(d->buf[0], need), *b = a ? realloc(d->buf[1], need) : NULL;
		if (a) d->buf[0] = a;
		if (!a || !b) return -1;
		d->buf[1] = b; d->cap = need;
	}
	d->width = w; d->height = h; d->have_prev = 0;
	return 0;
}

/* n bytes of one TU set: symbol-major, lane-minor (figures 10-25 to 10-27). Symbol s of lane k is byte s % 3 of pixel
 * (s / 3) * lanes + k. */
static void pixels(struct sst *d, const uint8_t *s, unsigned n, int first)
{
	unsigned L = d->lanes, max = line_syms(d, 0), syms = n / L;
	uint8_t *row;

	if (d->skipping) {
		d->run += syms;
		return;
	}
	/* first TU set of a packet and it doesn't fit: the line before lost only its last packet, this is the next line's start */
	if (first && d->pos && d->pos + syms > max && d->line + 1 < d->height)
		close_tail(d);
	row = d->buf[d->back] + (size_t)d->line * d->width * 3;
	if (d->line < d->height && d->pos + syms > max && fix_row(d, d->line)) {
		d->run = (uint64_t)d->pos + syms;	/* everything since the last good line start */
		d->line++; d->pos = 0; d->skipping = 1;	/* a line end was lost: this is already the next line, from an unknown place */
		return;
	}
	if (d->line >= d->height || d->pos + syms > max) {
		spoil(d, &d->st.bad_line, d->line >= d->height ? SST_WHY_LINES_MORE : SST_WHY_LINE_LONG);
		d->pos += syms;
		return;
	}
	if (d->width % L) {			/* the last pixels don't fill every lane: check each one */
		for (; syms; syms--, s += L, d->pos++)
			for (unsigned k = 0; k < L; k++) {
				unsigned x = d->pos / 3 * L + k;
				if (x < d->width)
					row[x * 3 + d->pos % 3] = s[k];
			}
		return;
	}
	unsigned ph = d->pos % 3;
	uint8_t *o = row + (size_t)(d->pos / 3) * L * 3 + ph;
	d->pos += syms;
	if (L == 4) {
		for (; ph && syms; syms--, s += 4) {		/* to a pixel boundary */
			o[0] = s[0]; o[3] = s[1]; o[6] = s[2]; o[9] = s[3];
			if (++ph == 3) { ph = 0; o += 10; } else o++;
		}
		for (; syms >= 3; syms -= 3, s += 12, o += 12) {	/* four whole pixels */
			o[0] = s[0]; o[1] = s[4]; o[2] = s[8];
			o[3] = s[1]; o[4] = s[5]; o[5] = s[9];
			o[6] = s[2]; o[7] = s[6]; o[8] = s[10];
			o[9] = s[3]; o[10] = s[7]; o[11] = s[11];
		}
		for (; syms; syms--, s += 4, o++) {
			o[0] = s[0]; o[3] = s[1]; o[6] = s[2]; o[9] = s[3];
		}
		return;
	}
	for (; syms; syms--, s += L) {
		for (unsigned k = 0; k < L; k++)
			o[k * 3] = s[k];
		if (++ph == 3) { ph = 0; o += L * 3 - 2; } else o++;
	}
}

static void video(struct sst *d, const uint8_t *p, unsigned len)
{
	unsigned i = 0, L = d->lanes;

	while (i + 4 <= len) {
		uint32_t h = be32(p + i);
		if (sst_ecc(h) != (h & 0xff)) {		/* the rest of the packet can't be trusted */
			spoil(d, &d->st.bad_ecc, SST_WHY_ECC);
			if (d->line_open) d->pos = ~0u >> 1;	/* the line can't come out right any more */
			return;
		}
		unsigned vc = h >> 8 & 63, last = h >> 28 & 1, type = h >> 29 & 3, eoc = h >> 31;
		unsigned n = (vc ? vc : 64) * L;
		i += 4;
		if (i + n > len) {
			spoil(d, &d->st.bad_len, SST_WHY_LEN);
			return;
		}
		if (type || eoc)
			spoil(d, &d->st.unsupported, SST_WHY_UNSUPPORTED);	/* panel replay dummy lines and EOC: not used by this Mac so far */
		else if (d->in_frame && d->width)
			pixels(d, p + i, n, i == 4);
		d->line_open = 1;
		i += (n + 3) & ~3u;
		if (last) {
			if (d->in_frame && d->width) end_line(d);
			else { d->pos = 0; d->line_open = 0; }
		}
	}
	if (i != len)
		spoil(d, &d->st.bad_len, SST_WHY_LEN);
}

void sst_packet(struct sst *d, unsigned pdf, const uint8_t *p, unsigned len)
{
	d->st.packets++;
	switch (pdf) {
	case SST_VIDEO:
		video(d, p, len);
		break;
	case SST_BLANK:
		if (len < 16 || sst_ecc(be32(p)) != p[3]) {
			spoil(d, &d->st.bad_ecc, len < 16 ? SST_WHY_LEN : SST_WHY_ECC);
			break;
		}
		if (d->line_open && d->in_frame && d->width) {	/* the packet with the line end got lost */
			if (d->skipping) {
				end_line(d);
			} else if (close_tail(d)) {
				;
			} else if (!fix_row(d, d->line)) {
				spoil(d, &d->st.bad_line, SST_WHY_LINE_END_LOST);
				end_line(d);
			} else {
				d->line++; d->pos = 0; d->line_open = 0;
			}
		}
		if (p[4] & 1)				/* VB-ID bit 0: vertical blanking */
			vertical_blank(d);
		break;
	case SST_MSA:
		msa(d, p, len);
		break;
	default:
		break;				/* secondary data (audio, info frames), clock sync: not needed for the picture */
	}
}
