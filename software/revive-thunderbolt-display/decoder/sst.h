/*
 * Revive Display: rebuilds DisplayPort frames from the picture packets the Mac sends over Thunderbolt (USB4 spec 2.0, 10.5.1:
 * 8b/10b SST tunneling). Packets go in one after another, as ring 9 delivers them; finished frames come out through a callback.
 * The frame size comes from the Main Stream Attribute packet. A lost or damaged packet spoils only the frame it belongs to: the
 * next vertical blank starts the next frame cleanly. Damage inside pixel bytes cannot be seen (the spec has no check for them).
 */
#ifndef SST_H
#define SST_H
#include <stdint.h>
#include <stddef.h>

enum { SST_VIDEO = 1, SST_BLANK = 2, SST_MSA = 3 };	/* packet kinds (PDF), USB4 table 10-5 */

/* why a frame was thrown away: the first fault seen in it */
enum sst_why {
	SST_WHY_ECC,		/* a header's check byte doesn't fit */
	SST_WHY_LEN,		/* a packet's length doesn't fit its TU sets */
	SST_WHY_LINE_LONG,	/* more pixel data in a line than the width */
	SST_WHY_LINE_SHORT,	/* a line ended with less */
	SST_WHY_LINE_END_LOST,	/* blanking came while a line was open: its end is missing */
	SST_WHY_LINES_MORE,	/* more lines than the height */
	SST_WHY_LINES_FEWER,	/* the frame ended with fewer lines */
	SST_WHY_UNSUPPORTED,	/* not RGB 8 bit, TU type or EOC set */
	SST_WHY_SIZE,		/* no or an impossible size, or it changed within the frame */
	SST_WHY_N
};
extern const char *const sst_why_name[SST_WHY_N];

struct sst_stats {
	uint64_t packets, frames, dropped;	/* frames handed out, frames thrown away (incomplete or damaged) */
	uint64_t bad_ecc, bad_len, bad_line, bad_size, unsupported;
	uint64_t why[SST_WHY_N];		/* frames thrown away, by their first fault */
	uint64_t repaired, repaired_lines;	/* frames handed out with lines taken from the frame before, and those lines */
	uint64_t tails;				/* lines whose last packet was lost: only their end filled in (close_tail in sst.c) */
};

struct sst {
	unsigned lanes;				/* 1, 2 or 4: from the Mac's SET_LINK */
	/* from the last Main Stream Attribute packet */
	unsigned width, height, htotal, vtotal, misc0;
	unsigned new_width, new_height;
	/* the frame being built */
	uint8_t *buf[2]; size_t cap; int back;	/* back = the buffer being written; the other one holds the last good frame */
	unsigned line, pos;			/* lines finished, symbols per lane in the current line */
	int in_frame, bad, line_open;
	enum sst_why first;			/* the first fault of the frame being built */
	/* repair (set after sst_init; off: every fault throws the frame away). A line with a lost packet (too short, or its end
	 * lost: then it runs into the next one, and both are damaged) is taken from the last good frame; the frame goes out.
	 * More than a sixteenth of the lines, or no good frame of this size before: thrown away as without it. */
	int repair, have_prev, skipping;	/* skipping: after a lost line end, until the next line end */
	uint64_t run;				/* while skipping: symbols per lane since the last good line start */
	unsigned fixed;				/* lines repaired in the frame being built */
	unsigned tails;				/* line ends filled in, in the frame being built */
	uint64_t slot;				/* vertical blanks seen: the number of the frame being built */
	struct sst_stats st;
	void (*frame)(void *ctx, const uint8_t *rgb, unsigned width, unsigned height, uint64_t slot);
	void *ctx;
};

/* lanes: from SET_LINK. frame: called with each complete frame (RGB, 3 bytes a pixel, no padding); rgb stays valid until the
 * next call. */
int sst_init(struct sst *d, unsigned lanes, void (*frame)(void *, const uint8_t *, unsigned, unsigned, uint64_t), void *ctx);
void sst_free(struct sst *d);
/* the picture size before any Main Stream Attribute packet has come (iMac1 at 2560 x 1440: the chip drops nearly all of them);
 * a later one with another size replaces it. 0: fine */
int sst_size(struct sst *d, unsigned w, unsigned h);
/* one packet from ring 9: pdf = the descriptor's PDF, p = payload (without the tunneled packet header), len = its length */
void sst_packet(struct sst *d, unsigned pdf, const uint8_t *p, unsigned len);
uint8_t sst_ecc(uint32_t header);
#endif
