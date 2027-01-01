/*
 * tb-show on iMac3: packets from the test driver's debugfs "stream", frames onto the screen with DRM/KMS.
 * The screen part follows software/revive-kms-present (same way of finding the 5K panel's two tiles, one framebuffer for
 * both in one atomic commit, scaled up by the display engine, the screen taken from the picture session without a mode set).
 * Never while a network or HDMI picture is showing (revive-kms-present runs): then frames are only counted.
 * At the end the console goes back to the picture session's (tty1); the systemd unit's ExecStopPost starts the session again.
 */
#define _GNU_SOURCE
#include "tb-show.h"
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <unistd.h>
#include <linux/kd.h>
#include <linux/vt.h>
#include <xf86drm.h>
#include <xf86drmMode.h>
#include <drm_fourcc.h>

static const char *STREAM = "/sys/kernel/debug/revive/stream", *DROPPED = "/sys/kernel/debug/revive/stream-dropped";
static int sfd = -1;

int src_open(int argc, char **argv)
{
	(void)argc; (void)argv;
	sfd = open(STREAM, O_RDONLY | O_CLOEXEC);
	if (sfd < 0) { tb_log("can't open %s (%s)", STREAM, strerror(errno)); return -1; }
	return 0;
}
long src_read(uint8_t *b, size_t n)
{
	ssize_t r = read(sfd, b, n);
	if (r < 0 && (errno == EINTR || errno == EAGAIN)) return 0;
	return r;
}
int src_dark(void)
{
	char b[40] = { 0 };
	int f = open("/sys/kernel/debug/revive/dark", O_RDONLY | O_CLOEXEC);
	if (f < 0) return -1;
	ssize_t r = read(f, b, sizeof b - 1); close(f);
	return r > 5 && !strncmp(b, "dark ", 5) ? atoi(b + 5) : -1;
}
uint64_t src_dropped(void)
{
	char b[32] = { 0 };
	int f = open(DROPPED, O_RDONLY | O_CLOEXEC);
	if (f < 0) return 0;
	ssize_t r = read(f, b, sizeof b - 1); close(f);
	return r > 0 ? strtoull(b, NULL, 10) : 0;
}

#define MAX_OUT 4
struct output { uint32_t conn, crtc, plane, mode_blob; drmModeModeInfo mode; int tile_x, is_edp; };
struct buffer { uint32_t handle, fb, pitch; uint64_t size; uint8_t *map; unsigned w, h; };
static int fd = -1, nout, panel_w, panel_h, modeset_done, back;
static struct output out[MAX_OUT];
static struct buffer buf[2];

static uint32_t prop_id(uint32_t obj, uint32_t type, const char *name)
{
	drmModeObjectProperties *p = drmModeObjectGetProperties(fd, obj, type);
	uint32_t id = 0;
	for (uint32_t i = 0; p && i < p->count_props && !id; i++) {
		drmModePropertyRes *r = drmModeGetProperty(fd, p->props[i]);
		if (r && !strcmp(r->name, name)) id = r->prop_id;
		drmModeFreeProperty(r);
	}
	drmModeFreeObjectProperties(p);
	return id;
}
static uint64_t prop_value(uint32_t obj, uint32_t type, const char *name, int *found)
{
	drmModeObjectProperties *p = drmModeObjectGetProperties(fd, obj, type);
	uint64_t v = 0;
	*found = 0;
	for (uint32_t i = 0; p && i < p->count_props && !*found; i++) {
		drmModePropertyRes *r = drmModeGetProperty(fd, p->props[i]);
		if (r && !strcmp(r->name, name)) { v = p->prop_values[i]; *found = 1; }
		drmModeFreeProperty(r);
	}
	drmModeFreeObjectProperties(p);
	return v;
}
static int add(drmModeAtomicReq *req, uint32_t obj, uint32_t type, const char *name, uint64_t value)
{
	uint32_t id = prop_id(obj, type, name);
	if (!id) { tb_log("no property %s", name); return -1; }
	return drmModeAtomicAddProperty(req, obj, id, value) < 0 ? -1 : 0;
}

/* connected outputs, their CRTCs and primary planes, left to right (DisplayID tile position): as revive-kms-present */
static int find_outputs(void)
{
	drmModeRes *res = drmModeGetResources(fd);
	drmModePlaneRes *pres = drmModeGetPlaneResources(fd);
	if (!res || !pres) { tb_log("no KMS resources"); return -1; }
	uint32_t used = 0;
	for (int c = 0; c < res->count_connectors && nout < MAX_OUT; c++) {
		drmModeConnector *conn = drmModeGetConnector(fd, res->connectors[c]);
		if (!conn || conn->connection != DRM_MODE_CONNECTED || !conn->count_modes) { drmModeFreeConnector(conn); continue; }
		struct output *o = &out[nout];
		memset(o, 0, sizeof *o);
		o->conn = conn->connector_id;
		o->is_edp = conn->connector_type == DRM_MODE_CONNECTOR_eDP;
		o->mode = conn->modes[0];
		for (int m = 0; m < conn->count_modes; m++)
			if (conn->modes[m].type & DRM_MODE_TYPE_PREFERRED) { o->mode = conn->modes[m]; break; }
		uint32_t cur = 0;
		if (conn->encoder_id) { drmModeEncoder *ce = drmModeGetEncoder(fd, conn->encoder_id); if (ce) { cur = ce->crtc_id; drmModeFreeEncoder(ce); } }
		for (int pass = 0; pass < 2 && !o->crtc; pass++)
			for (int e = 0; e < conn->count_encoders && !o->crtc; e++) {
				drmModeEncoder *enc = drmModeGetEncoder(fd, conn->encoders[e]);
				for (int k = 0; enc && k < res->count_crtcs; k++)
					if ((enc->possible_crtcs & (1u << k)) && !(used & (1u << k)) && (pass == 1 || res->crtcs[k] == cur)) {
						o->crtc = res->crtcs[k]; used |= 1u << k;
						for (uint32_t p = 0; p < pres->count_planes && !o->plane; p++) {
							drmModePlane *pl = drmModeGetPlane(fd, pres->planes[p]);
							int f;
							if (pl && (pl->possible_crtcs & (1u << k)) &&
							    prop_value(pl->plane_id, DRM_MODE_OBJECT_PLANE, "type", &f) == DRM_PLANE_TYPE_PRIMARY)
								o->plane = pl->plane_id;
							drmModeFreePlane(pl);
						}
						break;
					}
				drmModeFreeEncoder(enc);
			}
		int found;
		uint64_t blob = prop_value(conn->connector_id, DRM_MODE_OBJECT_CONNECTOR, "TILE", &found);
		o->tile_x = -1;
		if (found && blob) {
			drmModePropertyBlobRes *b = drmModeGetPropertyBlob(fd, (uint32_t)blob);
			int g, f, nh, nv, lh, lv, tw, th;
			if (b && sscanf((const char *)b->data, "%d:%d:%d:%d:%d:%d:%d:%d", &g, &f, &nh, &nv, &lh, &lv, &tw, &th) == 8) o->tile_x = lh * tw;
			drmModeFreePropertyBlob(b);
		}
		drmModeFreeConnector(conn);
		if (o->crtc && o->plane) nout++;
	}
	drmModeFreePlaneResources(pres); drmModeFreeResources(res);
	if (!nout) { tb_log("no connected output"); return -1; }
	for (int i = 0; i < nout; i++)
		for (int j = i + 1; j < nout; j++) {
			int a = out[i].tile_x >= 0 ? out[i].tile_x : (out[i].is_edp ? 0 : 1 << 20);
			int b = out[j].tile_x >= 0 ? out[j].tile_x : (out[j].is_edp ? 0 : 1 << 20);
			if (b < a) { struct output t = out[i]; out[i] = out[j]; out[j] = t; }
		}
	panel_w = 0; panel_h = out[0].mode.vdisplay;
	for (int i = 0; i < nout; i++) {
		out[i].tile_x = panel_w; panel_w += out[i].mode.hdisplay;
		if (drmModeCreatePropertyBlob(fd, &out[i].mode, sizeof out[i].mode, &out[i].mode_blob)) { tb_log("mode blob"); return -1; }
	}
	tb_log("panel %dx%d in %d tile(s)", panel_w, panel_h, nout);
	return 0;
}

static void free_buffers(void)
{
	for (int i = 0; i < 2; i++) {
		if (buf[i].map) munmap(buf[i].map, buf[i].size);
		if (buf[i].fb) drmModeRmFB(fd, buf[i].fb);
		if (buf[i].handle) { struct drm_mode_destroy_dumb d = { .handle = buf[i].handle }; drmIoctl(fd, DRM_IOCTL_MODE_DESTROY_DUMB, &d); }
		memset(&buf[i], 0, sizeof buf[i]);
	}
}
static int make_buffers(unsigned w, unsigned h)
{
	free_buffers();
	for (int i = 0; i < 2; i++) {
		struct drm_mode_create_dumb c = { .width = w, .height = h, .bpp = 32 };
		if (drmIoctl(fd, DRM_IOCTL_MODE_CREATE_DUMB, &c)) return -1;
		uint32_t handles[4] = { c.handle }, pitches[4] = { c.pitch }, offsets[4] = { 0 };
		buf[i].handle = c.handle;
		if (drmModeAddFB2(fd, w, h, DRM_FORMAT_XRGB8888, handles, pitches, offsets, &buf[i].fb, 0)) return -1;
		struct drm_mode_map_dumb m = { .handle = c.handle };
		if (drmIoctl(fd, DRM_IOCTL_MODE_MAP_DUMB, &m)) return -1;
		buf[i].map = mmap(0, c.size, PROT_READ | PROT_WRITE, MAP_SHARED, fd, m.offset);
		if (buf[i].map == MAP_FAILED) { buf[i].map = NULL; return -1; }
		buf[i].pitch = c.pitch; buf[i].size = c.size; buf[i].w = w; buf[i].h = h;
	}
	modeset_done = 0;
	return 0;
}

/* the screen taken from the picture session (cage) like revive-kms-present: a console of our own pauses it */
static int took_vt, vt_fd = -1, handed_over;
static void give_vt_back(void)
{
	if (!took_vt || vt_fd < 0) return;
	ioctl(vt_fd, KDSETMODE, KD_TEXT);
	int t1 = open("/dev/tty1", O_WRONLY | O_NOCTTY | O_CLOEXEC);
	if (t1 >= 0) { if (write(t1, "\033c", 2) < 0) { /* ignore */ } close(t1); }
	ioctl(vt_fd, VT_ACTIVATE, 1);
	took_vt = 0;
}
static int take_screen(void)
{
	if (drmSetMaster(fd) == 0) return 0;
	vt_fd = open("/dev/tty7", O_RDWR | O_CLOEXEC);
	if (vt_fd < 0) { tb_log("no console of its own (%s)", strerror(errno)); return -1; }
	ioctl(vt_fd, KDSETMODE, KD_GRAPHICS);
	if (ioctl(vt_fd, VT_ACTIVATE, 7) == 0) { took_vt = 1; atexit(give_vt_back); }
	for (int i = 0; i < 40; i++) {
		if (drmSetMaster(fd) == 0) { tb_log("screen taken over from the picture session"); return 0; }
		usleep(50000);
	}
	tb_log("the screen is still busy after 2 s");
	return -1;
}
static void end_session(void)
{
	handed_over = 1;
	if (system("systemctl kill --signal=SIGKILL revive-display.service >/dev/null 2>&1; "
		   "systemctl --no-block stop revive-display.service >/dev/null 2>&1") == -1) { /* ignore */ }
}
static void session_handed_over(void)
{
	if (!took_vt || handed_over) return;
	end_session();
}

int disp_open(unsigned w, unsigned h)
{
	/* a network or HDMI picture has the screen: leave it alone. Not with TB_SHOW_TAKE=1 (iMac1's service, where the Mac's picture
	 * on the cable wins): there the black picture of the app's "screen asleep" (revive-blank) and the HDMI fallback are ended.
	 * iMac1, 2026-12-24: revive-blank was up at the first frame, so frames were only counted for 50 min, behind the lock screen. */
	if (system("pgrep -f '^/usr/local/bin/revive-kms-present' >/dev/null") == 0) {
		if (!getenv("TB_SHOW_TAKE")) return -1;
		if (system("systemctl stop revive-blank.service revive-capture.service >/dev/null 2>&1; "
			   "pkill -f '^/usr/local/bin/revive-kms-present' >/dev/null 2>&1") == -1) { /* ignore */ }
		usleep(300000);
	}
	if (fd >= 0) { close(fd); fd = -1; }		/* called again after a failure (TB_SHOW_TAKE) */
	if (vt_fd >= 0 && !took_vt) { close(vt_fd); vt_fd = -1; }
	fd = open("/dev/dri/card0", O_RDWR | O_CLOEXEC);
	if (fd < 0) { tb_log("can't open /dev/dri/card0 (%s)", strerror(errno)); return -1; }
	if (drmSetClientCap(fd, DRM_CLIENT_CAP_UNIVERSAL_PLANES, 1) || drmSetClientCap(fd, DRM_CLIENT_CAP_ATOMIC, 1)) { tb_log("no atomic KMS"); return -1; }
	if (take_screen() || find_outputs() || make_buffers(w, h)) { give_vt_back(); return -1; }
	return 0;
}

static int flips_left;
static void on_flip(int f, unsigned seq, unsigned s, unsigned us, unsigned crtc, void *data)
{
	(void)f; (void)seq; (void)s; (void)us; (void)crtc; (void)data;
	flips_left--;
}

static int commit(int b)
{
	drmModeAtomicReq *req = drmModeAtomicAlloc();
	int bad = 0;
	for (int i = 0; i < nout; i++) {
		struct output *o = &out[i];
		uint64_t sx = (uint64_t)o->tile_x * buf[b].w * 65536 / panel_w, sw = (uint64_t)o->mode.hdisplay * buf[b].w * 65536 / panel_w;
		if (!modeset_done) {
			bad |= add(req, o->conn, DRM_MODE_OBJECT_CONNECTOR, "CRTC_ID", o->crtc);
			bad |= add(req, o->crtc, DRM_MODE_OBJECT_CRTC, "MODE_ID", o->mode_blob);
			bad |= add(req, o->crtc, DRM_MODE_OBJECT_CRTC, "ACTIVE", 1);
			bad |= add(req, o->plane, DRM_MODE_OBJECT_PLANE, "CRTC_ID", o->crtc);
			bad |= add(req, o->plane, DRM_MODE_OBJECT_PLANE, "SRC_X", sx);
			bad |= add(req, o->plane, DRM_MODE_OBJECT_PLANE, "SRC_Y", 0);
			bad |= add(req, o->plane, DRM_MODE_OBJECT_PLANE, "SRC_W", sw);
			bad |= add(req, o->plane, DRM_MODE_OBJECT_PLANE, "SRC_H", (uint64_t)buf[b].h << 16);
			bad |= add(req, o->plane, DRM_MODE_OBJECT_PLANE, "CRTC_X", 0);
			bad |= add(req, o->plane, DRM_MODE_OBJECT_PLANE, "CRTC_Y", 0);
			bad |= add(req, o->plane, DRM_MODE_OBJECT_PLANE, "CRTC_W", o->mode.hdisplay);
			bad |= add(req, o->plane, DRM_MODE_OBJECT_PLANE, "CRTC_H", o->mode.vdisplay);
		}
		bad |= add(req, o->plane, DRM_MODE_OBJECT_PLANE, "FB_ID", buf[b].fb);
	}
	int r = -1;
	if (bad) { drmModeAtomicFree(req); return -1; }
	if (!modeset_done) {			/* the mode the screen already runs: no mode set (no black second), else the full one */
		r = drmModeAtomicCommit(fd, req, 0, NULL);
		if (r) {
			int r1 = r;
			r = drmModeAtomicCommit(fd, req, DRM_MODE_ATOMIC_ALLOW_MODESET, NULL);
			if (r) tb_log("first commit failed: without mode set %s (%d), with mode set %s (%d)", strerror(-r1), r1, strerror(-r), r);
		}
		if (!r) { modeset_done = 1; session_handed_over(); }
		drmModeAtomicFree(req);
		return r;
	}
	flips_left = nout;
	r = drmModeAtomicCommit(fd, req, DRM_MODE_ATOMIC_NONBLOCK | DRM_MODE_PAGE_FLIP_EVENT, NULL);
	drmModeAtomicFree(req);
	if (r == -EACCES) { tb_log("lost the screen"); return -1; }
	if (r) return r == -EBUSY ? 0 : r;
	drmEventContext ev = { .version = 3, .page_flip_handler2 = on_flip };
	for (int i = 0; i < 10 && flips_left > 0; i++) {	/* at most ~100 ms: a lost event must never hang us */
		struct pollfd p = { .fd = fd, .events = POLLIN };
		if (poll(&p, 1, 10) > 0) drmHandleEvent(fd, &ev);
	}
	return 0;
}

int disp_ready(void) { return modeset_done; }
int disp_retake(void)
{
	tb_log("the first frame doesn't go up: ending the picture session, taking the screen again");
	end_session();
	usleep(300000);				/* cage gone: its hold on the screen with it */
	drmDropMaster(fd);
	return take_screen();
}

int disp_show(const uint8_t *rgb, unsigned w, unsigned h)
{
	if (w != buf[0].w || h != buf[0].h) {
		tb_log("new size %u x %u", w, h);
		if (make_buffers(w, h)) return -1;
	}
	struct buffer *b = &buf[back];
	for (unsigned y = 0; y < h; y++) {		/* R, G, B -> XRGB8888 (in memory B, G, R, X) */
		const uint8_t *s = rgb + (size_t)y * w * 3;
		uint32_t *d = (uint32_t *)(b->map + (size_t)y * b->pitch);
		for (unsigned x = 0; x < w; x++, s += 3) d[x] = (uint32_t)s[0] << 16 | s[1] << 8 | s[2];
	}
	if (commit(back)) return -1;
	back ^= 1;
	return 0;
}

int disp_close(const char *why)
{
	(void)why;
	give_vt_back();
	return 0;
}
