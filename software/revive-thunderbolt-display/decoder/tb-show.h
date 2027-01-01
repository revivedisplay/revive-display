/* tb-show's two outer parts: where the packets come from and where the frames go.
 * tb-show-kms.c: debugfs "stream" of the test driver and iMac3's screen. tb-show-sim.c: the test (a saved file at its real
 * speed, through the driver's own stream code, and a screen that checks every frame). */
#ifndef TB_SHOW_H
#define TB_SHOW_H
#include <stdint.h>
#include <stddef.h>

int src_open(int argc, char **argv);		/* 0 or -1 */
long src_read(uint8_t *b, size_t n);		/* bytes, 0 = nothing for about 100 ms, <0 = the stream is gone */
uint64_t src_dropped(void);			/* packets the driver threw away because tb-show was too slow */
int src_dark(void);				/* the Mac switched its display off (driver's "dark"): 1, 0, -1 = not known */

int disp_open(unsigned w, unsigned h);		/* at the first frame; -1: no screen (frames are only counted) */
int disp_show(const uint8_t *rgb, unsigned w, unsigned h);	/* returns once the frame is on the screen; -1: failed */
int disp_ready(void);			/* 1 once the first frame is on the screen (the first commit worked) */
int disp_retake(void);			/* the first frame doesn't go up: end the picture session, take the screen again; -1 failed */
int disp_close(const char *why);		/* at the end; the exit code */

double now_ms(void);				/* CLOCK_MONOTONIC, the driver's time stamps too */
extern void tb_log(const char *fmt, ...) __attribute__((format(printf, 1, 2)));

/* what tb-show saw, for the log and the test */
struct tb_counts {
	uint64_t decoded, shown, skipped, thrown, dropped; double delay_sum, delay_max; uint64_t delays;
	uint64_t why[16];			/* frames thrown away by their first fault (sst.h, enum sst_why) */
	uint64_t repaired, repaired_lines;	/* frames shown with lines taken from the frame before (a lost packet), and those lines */
	uint64_t notes, note_ovf; double note_pause_ms; uint32_t note_fill;	/* the driver's notes (kind 13) */
	uint64_t blacks, darks, retries;			/* black frames shown, times the Mac's display was off */
};
extern const char *tb_keep_file;		/* where the packets around the first loss went, once written */
extern struct tb_counts tb_total;
#define TB_DELAYS 100000
extern float tb_delay[TB_DELAYS];			/* every shown frame's delay in ms, in order */
#endif
