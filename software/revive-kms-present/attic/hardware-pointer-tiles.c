// ATTIC (2026-12-17), not built: revive-kms-present with the iMac drawing the pointer on the hardware pointer plane.
// Works (pointer instant), but the 2015 iMac's display engine (DCE 8) allows the hardware pointer only over an
// unscaled plane, so the GPU had to scale to two full 2560x2880 halves; flipping those took 0.5-1 s per frame.
// Kept for: the pointer protocol (cursor.sock), cursor_* functions, per-tile VPP. Next try: draw the pointer
// into the stream-size picture on the chip (re-render the last frame on mouse movement).
// revive-kms-present: shows a Revive Display stream (H.264 Annex B on stdin) full screen, straight through
// DRM/KMS, without a compositor.
//
// Why: the 5K iMac panel is two side-by-side tiles (two outputs, 2560x2880 each). A compositor updates them
// one after the other, so fast motion tears down the middle and every frame waits twice. Here every frame
// goes into ONE framebuffer, and a single atomic commit points both tiles' planes at it (left half / right
// half, scaled up by the display hardware), so both halves always change together.
// Works the same with a single output (4K mode on the old driver).
//
// Pipeline: stdin -> FFmpeg H.264 parser + decoder (4 slice threads, low delay) -> swscale to XRGB8888 straight into
// a dumb buffer -> atomic page flip. Up to 3 buffers: on screen, flip pending, newest waiting; an older
// waiting frame is replaced by a newer one, so lag never builds up.
//
// Needs DRM master: the caller stops the compositor first (see reviveos .../revive-display-rx).
//
// Screen off (brightness 0, like a Mac screen; the iMac's firmware backlight control can only dim): while
// /run/reviveos/screen-off exists the panel is switched off (no picture, no backlight). That file is the one
// truth (revive-control writes it); SIGUSR1/SIGUSR2 only wake us up to look at it at once. Switching off takes the
// 2015 chip's power controller ~8 s (it times out on a message), so it runs in the background (non-blocking)
// and we keep decoding; switching on retries until the chip is free again.
// "revive-kms-present --blank" only holds the screen off (no stream) until the file is gone.
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <unistd.h>
#include <xf86drm.h>
#include <xf86drmMode.h>
#include <drm_fourcc.h>
#include <libavcodec/avcodec.h>
#include <libswscale/swscale.h>
#include <libavutil/imgutils.h>
#include <libavutil/opt.h>
#include <libavutil/hwcontext.h>
#include <libavutil/hwcontext_vaapi.h>
#include <va/va.h>
#include <va/va_drmcommon.h>
#include <time.h>
#include <sched.h>
#include <sys/mman.h>
#include <sys/socket.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <sys/un.h>
#include <sys/stat.h>
#include <math.h>

#define MAX_OUT 4
#define NBUF 3

static void die(const char *m) { fprintf(stderr, "revive-kms-present: %s (%s)\n", m, strerror(errno)); exit(1); }

struct output {
    uint32_t conn, crtc, plane, mode_blob;
    drmModeModeInfo mode;
    int tile_x;          // position of this tile in the whole panel (pixels)
    int is_edp;
};

// map != NULL: a CPU buffer (swscale writes it). gpu: a picture in the graphics chip's memory (VA-API surface,
// shared with the display engine as a DMA-BUF): decoded and colour-converted there, never copied (zero-copy).
// gpu buffers come per tile (one surface each, at the tile's full size): the display engine shows them 1:1 (it
// refuses the hardware pointer over a plane it scales, and a 5120-wide surface is too wide for it).
struct buffer { uint32_t handle, fb, pitch; uint64_t size; uint8_t *map; int w, h; uint32_t frame_no; int gpu; VASurfaceID surf;
                uint32_t tfb[4], thandle[4]; VASurfaceID tsurf[4]; };

static int fd;
static struct output out[MAX_OUT];
static int nout, panel_w, panel_h;
static struct buffer buf[NBUF];
static int shown = -1, pending = -1, waiting = -1, flips_left = 0, modeset_done = 0;

static uint32_t prop_id(uint32_t obj, uint32_t type, const char *name) {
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

static uint64_t prop_value(uint32_t obj, uint32_t type, const char *name, int *found) {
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

static void add(drmModeAtomicReq *req, uint32_t obj, uint32_t type, const char *name, uint64_t value) {
    uint32_t id = prop_id(obj, type, name);
    if (!id) { fprintf(stderr, "revive-kms-present: no property %s\n", name); exit(1); }
    drmModeAtomicAddProperty(req, obj, id, value);
}

// Connected outputs, their CRTCs and primary planes, ordered left to right (DisplayID tile position).
static void find_outputs(void) {
    drmModeRes *res = drmModeGetResources(fd);
    drmModePlaneRes *pres = drmModeGetPlaneResources(fd);
    if (!res || !pres) die("no KMS resources");
    uint32_t used_crtcs = 0;
    for (int c = 0; c < res->count_connectors && nout < MAX_OUT; c++) {
        drmModeConnector *conn = drmModeGetConnector(fd, res->connectors[c]);
        if (!conn || conn->connection != DRM_MODE_CONNECTED || conn->count_modes == 0) { drmModeFreeConnector(conn); continue; }
        struct output *o = &out[nout];
        memset(o, 0, sizeof *o);
        o->conn = conn->connector_id;
        o->is_edp = conn->connector_type == DRM_MODE_CONNECTOR_eDP;
        o->mode = conn->modes[0];
        for (int m = 0; m < conn->count_modes; m++)
            if (conn->modes[m].type & DRM_MODE_TYPE_PREFERRED) { o->mode = conn->modes[m]; break; }
        // a CRTC this connector can use and nobody else has
        for (int e = 0; e < conn->count_encoders && !o->crtc; e++) {
            drmModeEncoder *enc = drmModeGetEncoder(fd, conn->encoders[e]);
            for (int k = 0; enc && k < res->count_crtcs; k++)
                if ((enc->possible_crtcs & (1u << k)) && !(used_crtcs & (1u << k))) {
                    o->crtc = res->crtcs[k];
                    used_crtcs |= 1u << k;
                    // its primary plane
                    for (uint32_t p = 0; p < pres->count_planes && !o->plane; p++) {
                        drmModePlane *pl = drmModeGetPlane(fd, pres->planes[p]);
                        int found;
                        if (pl && (pl->possible_crtcs & (1u << k)) &&
                            prop_value(pl->plane_id, DRM_MODE_OBJECT_PLANE, "type", &found) == DRM_PLANE_TYPE_PRIMARY)
                            o->plane = pl->plane_id;
                        drmModeFreePlane(pl);
                    }
                    break;
                }
            drmModeFreeEncoder(enc);
        }
        // tile position from the TILE property ("group:flags:h_tiles:v_tiles:h_loc:v_loc:w:h")
        int found;
        uint64_t blob_id = prop_value(conn->connector_id, DRM_MODE_OBJECT_CONNECTOR, "TILE", &found);
        o->tile_x = -1;
        if (found && blob_id) {
            drmModePropertyBlobRes *b = drmModeGetPropertyBlob(fd, (uint32_t)blob_id);
            int g, f, nh, nv, lh, lv, tw, th;
            if (b && sscanf((const char *)b->data, "%d:%d:%d:%d:%d:%d:%d:%d", &g, &f, &nh, &nv, &lh, &lv, &tw, &th) == 8)
                o->tile_x = lh * tw;
            drmModeFreePropertyBlob(b);
        }
        drmModeFreeConnector(conn);
        if (o->crtc && o->plane) nout++;
    }
    if (nout == 0) die("no connected output");
    // left to right: tile position if known, else the eDP (root) tile first
    for (int i = 0; i < nout; i++)
        if (out[i].tile_x < 0) out[i].tile_x = -1;
    for (int i = 0; i < nout; i++)
        for (int j = i + 1; j < nout; j++) {
            int a = out[i].tile_x >= 0 ? out[i].tile_x : (out[i].is_edp ? 0 : 1 << 20);
            int b = out[j].tile_x >= 0 ? out[j].tile_x : (out[j].is_edp ? 0 : 1 << 20);
            if (b < a) { struct output t = out[i]; out[i] = out[j]; out[j] = t; }
        }
    panel_w = 0;
    panel_h = out[0].mode.vdisplay;
    for (int i = 0; i < nout; i++) {
        out[i].tile_x = panel_w;
        panel_w += out[i].mode.hdisplay;
        if (drmModeCreatePropertyBlob(fd, &out[i].mode, sizeof out[i].mode, &out[i].mode_blob)) die("mode blob");
        fprintf(stderr, "revive-kms-present: output %d: connector %u crtc %u plane %u %dx%d at x=%d\n", i,
                out[i].conn, out[i].crtc, out[i].plane, out[i].mode.hdisplay, out[i].mode.vdisplay, out[i].tile_x);
    }
    fprintf(stderr, "revive-kms-present: panel %dx%d in %d tile(s)\n", panel_w, panel_h, nout);
    drmModeFreePlaneResources(pres);
    drmModeFreeResources(res);
}

static VADisplay va;                 // the graphics chip, when it decodes
static int stream_w, stream_h;       // the picture as it comes (the chip's buffers are at the panel's size)
static VAContextID vpp = VA_INVALID_ID;
static VAConfigID vppcfg = VA_INVALID_ID;

static void free_buffers(void) {
    for (int i = 0; i < NBUF; i++) {
        if (buf[i].gpu) {
            for (int t = 0; t < nout; t++) {
                if (buf[i].tfb[t]) drmModeRmFB(fd, buf[i].tfb[t]);
                if (buf[i].thandle[t]) { struct drm_gem_close g = { .handle = buf[i].thandle[t] }; drmIoctl(fd, DRM_IOCTL_GEM_CLOSE, &g); }
                if (buf[i].tsurf[t] != VA_INVALID_ID) vaDestroySurfaces(va, &buf[i].tsurf[t], 1);
            }
            memset(&buf[i], 0, sizeof buf[i]);
            continue;
        }
        if (!buf[i].map) continue;
        munmap(buf[i].map, buf[i].size);
        drmModeRmFB(fd, buf[i].fb);
        struct drm_mode_destroy_dumb d = { .handle = buf[i].handle };
        drmIoctl(fd, DRM_IOCTL_MODE_DESTROY_DUMB, &d);
        memset(&buf[i], 0, sizeof buf[i]);
    }
    if (vpp != VA_INVALID_ID) { vaDestroyContext(va, vpp); vpp = VA_INVALID_ID; }
    if (vppcfg != VA_INVALID_ID) { vaDestroyConfig(va, vppcfg); vppcfg = VA_INVALID_ID; }
    shown = pending = waiting = -1;
}

// Pictures in the graphics chip's memory: RGB surfaces the chip's video processor writes (YUV -> RGB) and the
// display engine shows directly. Returns 0, or -1 when the chip can't (then the CPU path is used).
static int make_gpu_buffers(int w, int h) {
    (void)w; (void)h;
    free_buffers();
    VASurfaceID all[NBUF * MAX_OUT];
    int nall = 0;
    for (int i = 0; i < NBUF; i++) {
        buf[i] = (struct buffer){ .w = panel_w, .h = panel_h, .gpu = 1 };
        for (int t = 0; t < MAX_OUT; t++) buf[i].tsurf[t] = VA_INVALID_ID;
        for (int t = 0; t < nout; t++) {
            int tw = out[t].mode.hdisplay, th = out[t].mode.vdisplay;
            VASurfaceAttrib a = { .type = VASurfaceAttribPixelFormat, .flags = VA_SURFACE_ATTRIB_SETTABLE,
                                  .value = { .type = VAGenericValueTypeInteger, .value.i = VA_FOURCC_BGRX } };
            VASurfaceID sf;
            if (vaCreateSurfaces(va, VA_RT_FORMAT_RGB32, tw, th, &sf, 1, &a, 1) != VA_STATUS_SUCCESS) {
                fprintf(stderr, "revive-kms-present: graphics chip: no RGB surface\n"); return -1;
            }
            buf[i].tsurf[t] = sf; all[nall++] = sf;
            VADRMPRIMESurfaceDescriptor d;
            if (vaExportSurfaceHandle(va, sf, VA_SURFACE_ATTRIB_MEM_TYPE_DRM_PRIME_2,
                                      VA_EXPORT_SURFACE_WRITE_ONLY | VA_EXPORT_SURFACE_COMPOSED_LAYERS, &d) != VA_STATUS_SUCCESS) {
                fprintf(stderr, "revive-kms-present: graphics chip: can't share the surface\n"); return -1;
            }
            uint32_t handle = 0;
            int r = drmPrimeFDToHandle(fd, d.objects[0].fd, &handle);
            for (uint32_t o = 0; o < d.num_objects; o++) close(d.objects[o].fd);
            if (r) { fprintf(stderr, "revive-kms-present: graphics chip: import failed\n"); return -1; }
            buf[i].thandle[t] = handle;
            uint32_t handles[4] = { handle }, pitches[4] = { d.layers[0].pitch[0] }, offsets[4] = { d.layers[0].offset[0] };
            uint64_t mods[4] = { d.objects[0].drm_format_modifier };
            if (d.objects[0].drm_format_modifier != DRM_FORMAT_MOD_INVALID)
                r = drmModeAddFB2WithModifiers(fd, tw, th, d.layers[0].drm_format, handles, pitches, offsets, mods, &buf[i].tfb[t], DRM_MODE_FB_MODIFIERS);
            else
                r = drmModeAddFB2(fd, tw, th, d.layers[0].drm_format, handles, pitches, offsets, &buf[i].tfb[t], 0);
            if (r) { fprintf(stderr, "revive-kms-present: graphics chip: the display can't show its surface (%s)\n", strerror(-r)); return -1; }
        }
    }
    if (vaCreateConfig(va, VAProfileNone, VAEntrypointVideoProc, NULL, 0, &vppcfg) != VA_STATUS_SUCCESS ||
        vaCreateContext(va, vppcfg, out[0].mode.hdisplay, out[0].mode.vdisplay, VA_PROGRESSIVE, all, nall, &vpp) != VA_STATUS_SUCCESS) {
        fprintf(stderr, "revive-kms-present: graphics chip: no video processor\n"); return -1;
    }
    modeset_done = 0;
    fprintf(stderr, "revive-kms-present: zero-copy: decode, colour, scaling and display all on the graphics chip (%d tile%s)\n", nout, nout > 1 ? "s" : "");
    return 0;
}

// decoded surface -> RGB surface of buffer b, on the chip's video processor
static int gpu_convert(VASurfaceID in, int b) {
    for (int t = 0; t < nout; t++) {
        // this tile's columns of the picture, scaled to the whole tile
        VARectangle src = { .x = (int16_t)((int64_t)out[t].tile_x * stream_w / panel_w), .y = 0,
                            .width = (uint16_t)((int64_t)out[t].mode.hdisplay * stream_w / panel_w), .height = (uint16_t)stream_h };
        VARectangle dst = { 0, 0, (uint16_t)out[t].mode.hdisplay, (uint16_t)out[t].mode.vdisplay };
        VAProcPipelineParameterBuffer p = { 0 };
        p.surface = in;
        p.surface_region = &src;
        p.output_region = &dst;
        p.surface_color_standard = VAProcColorStandardBT709;
        p.output_color_standard = VAProcColorStandardBT709;
        p.input_color_properties.color_range = VA_SOURCE_RANGE_REDUCED;     // the senders' video range (16-235)
        p.output_color_properties.color_range = VA_SOURCE_RANGE_FULL;
        p.output_background_color = 0xff000000;
        p.filter_flags = VA_FILTER_SCALING_HQ;               // enlarging to the panel: the chip's best scaler
        VABufferID pb;
        if (vaCreateBuffer(va, vpp, VAProcPipelineParameterBufferType, sizeof p, 1, &p, &pb) != VA_STATUS_SUCCESS) return -1;
        int ok = vaBeginPicture(va, vpp, buf[b].tsurf[t]) == VA_STATUS_SUCCESS &&
                 vaRenderPicture(va, vpp, &pb, 1) == VA_STATUS_SUCCESS &&
                 vaEndPicture(va, vpp) == VA_STATUS_SUCCESS;
        vaDestroyBuffer(va, pb);
        if (!ok) return -1;
    }
    for (int t = 0; t < nout; t++) if (vaSyncSurface(va, buf[b].tsurf[t]) != VA_STATUS_SUCCESS) return -1;
    return 0;
}

static void make_buffers(int w, int h) {
    free_buffers();
    for (int i = 0; i < NBUF; i++) {
        struct drm_mode_create_dumb c = { .width = w, .height = h, .bpp = 32 };
        if (drmIoctl(fd, DRM_IOCTL_MODE_CREATE_DUMB, &c)) die("create buffer");
        uint32_t handles[4] = { c.handle }, pitches[4] = { c.pitch }, offsets[4] = { 0 };
        if (drmModeAddFB2(fd, w, h, DRM_FORMAT_XRGB8888, handles, pitches, offsets, &buf[i].fb, 0)) die("add framebuffer");
        struct drm_mode_map_dumb m = { .handle = c.handle };
        if (drmIoctl(fd, DRM_IOCTL_MODE_MAP_DUMB, &m)) die("map buffer");
        buf[i].map = mmap(0, c.size, PROT_READ | PROT_WRITE, MAP_SHARED, fd, m.offset);
        if (buf[i].map == MAP_FAILED) die("mmap");
        memset(buf[i].map, 0, c.size);
        buf[i].handle = c.handle; buf[i].pitch = c.pitch; buf[i].size = c.size; buf[i].w = w; buf[i].h = h;
    }
    modeset_done = 0;   // new framebuffer size: plane source rectangles change
}

static void ack(int b);

// Where the time goes (logged every 5 s): decode, colour conversion, and from asking for a flip until it is done.
static double now_ms(void) { struct timespec t; clock_gettime(CLOCK_MONOTONIC, &t); return t.tv_sec * 1e3 + t.tv_nsec / 1e6; }
static double t_dec, t_conv, t_flip, m_dec, m_conv, m_flip, flip_asked, last_report, t_dec2, m_dec2;
static unsigned n_dec, n_flip, n_replaced, n_slices, n_pkts;
static void timing(double *sum, double *max, unsigned *n, double v) { *sum += v; if (v > *max) *max = v; if (n) (*n)++; }
static void report(void) {
    double t = now_ms();
    if (t - last_report < 5000) return;
    if (n_dec && t_dec2 > 0) fprintf(stderr, "revive-kms-present: graphics chip: decode done after %.1f ms (max %.1f)\n", t_dec2 / n_dec, m_dec2);
    t_dec2 = m_dec2 = 0;
    if (n_dec) fprintf(stderr, "revive-kms-present: %u frames (%.1f slices each): decode %.1f ms (max %.1f), convert %.1f (max %.1f), flip %.1f (max %.1f), %u replaced while waiting\n",
        n_dec, n_pkts ? (double)n_slices / n_pkts : 0, t_dec / n_dec, m_dec, t_conv / n_dec, m_conv, n_flip ? t_flip / n_flip : 0, m_flip, n_replaced);
    t_dec = t_conv = t_flip = m_dec = m_conv = m_flip = 0; n_dec = n_flip = n_replaced = n_slices = n_pkts = 0; last_report = t;
}

#define SCREEN_OFF_FLAG "/run/reviveos/screen-off"
static int is_off = 0;
static void on_wake(int s) { (void)s; }           // just interrupts poll()
static int want_off(void) { return access(SCREEN_OFF_FLAG, F_OK) == 0; }
static void wait_flip(drmEventContext *ev);

// Panel off: every tile's plane, CRTC and connector released (the eDP link goes down, backlight with it).
static void screen_off(drmEventContext *ev) {
    if (ev) wait_flip(ev);
    drmModeAtomicReq *req = drmModeAtomicAlloc();
    for (int i = 0; i < nout; i++) {
        struct output *o = &out[i];
        add(req, o->plane, DRM_MODE_OBJECT_PLANE, "FB_ID", 0);
        add(req, o->plane, DRM_MODE_OBJECT_PLANE, "CRTC_ID", 0);
        add(req, o->conn, DRM_MODE_OBJECT_CONNECTOR, "CRTC_ID", 0);
        add(req, o->crtc, DRM_MODE_OBJECT_CRTC, "ACTIVE", 0);
        add(req, o->crtc, DRM_MODE_OBJECT_CRTC, "MODE_ID", 0);
    }
    int r = drmModeAtomicCommit(fd, req, DRM_MODE_ATOMIC_ALLOW_MODESET | DRM_MODE_ATOMIC_NONBLOCK, NULL);
    drmModeAtomicFree(req);
    if (r) {
        if (r != -EBUSY) fprintf(stderr, "revive-kms-present: screen off failed: %s\n", strerror(-r));
        return;                  // still busy: tried again on the next round
    }
    fprintf(stderr, "revive-kms-present: screen off\n");
    is_off = 1;
    modeset_done = 0;            // switching on again is a full mode set (commit() does it)
}

// Point every tile's plane at buffer b (its share of the picture, scaled by the hardware), in one commit.
static int commit(int b) {
    drmModeAtomicReq *req = drmModeAtomicAlloc();
    uint32_t flags;
    for (int i = 0; i < nout; i++) {
        struct output *o = &out[i];
        // which columns of the picture belong to this tile (16.16 fixed point)
        uint64_t sx = (uint64_t)o->tile_x * buf[b].w * 65536 / panel_w;
        uint64_t sw = (uint64_t)o->mode.hdisplay * buf[b].w * 65536 / panel_w;
        if (buf[b].gpu) { sx = 0; sw = (uint64_t)o->mode.hdisplay << 16; }      // its own surface, 1:1
        if (!modeset_done) {
            add(req, o->conn, DRM_MODE_OBJECT_CONNECTOR, "CRTC_ID", o->crtc);
            add(req, o->crtc, DRM_MODE_OBJECT_CRTC, "MODE_ID", o->mode_blob);
            add(req, o->crtc, DRM_MODE_OBJECT_CRTC, "ACTIVE", 1);
            add(req, o->plane, DRM_MODE_OBJECT_PLANE, "CRTC_ID", o->crtc);
            add(req, o->plane, DRM_MODE_OBJECT_PLANE, "SRC_X", sx);
            add(req, o->plane, DRM_MODE_OBJECT_PLANE, "SRC_Y", 0);
            add(req, o->plane, DRM_MODE_OBJECT_PLANE, "SRC_W", sw);
            add(req, o->plane, DRM_MODE_OBJECT_PLANE, "SRC_H", (uint64_t)buf[b].h << 16);
            add(req, o->plane, DRM_MODE_OBJECT_PLANE, "CRTC_X", 0);
            add(req, o->plane, DRM_MODE_OBJECT_PLANE, "CRTC_Y", 0);
            add(req, o->plane, DRM_MODE_OBJECT_PLANE, "CRTC_W", o->mode.hdisplay);
            add(req, o->plane, DRM_MODE_OBJECT_PLANE, "CRTC_H", o->mode.vdisplay);
        }
        add(req, o->plane, DRM_MODE_OBJECT_PLANE, "FB_ID", buf[b].gpu ? buf[b].tfb[i] : buf[b].fb);
    }
    flags = modeset_done ? (DRM_MODE_ATOMIC_NONBLOCK | DRM_MODE_PAGE_FLIP_EVENT) : DRM_MODE_ATOMIC_ALLOW_MODESET;
    int r = drmModeAtomicCommit(fd, req, flags, NULL);
    drmModeAtomicFree(req);
    if (r == -EACCES) {
        // Lost the screen (another program became DRM master, e.g. a Ready screen started by mistake): take it back,
        // with a full mode set on the next frame. Logged once per loss, not for every frame.
        static int warned = 0;
        if (!warned) { fprintf(stderr, "revive-kms-present: lost the screen, taking it back\n"); warned = 1; }
        if (drmSetMaster(fd) == 0) { warned = 0; modeset_done = 0; fprintf(stderr, "revive-kms-present: screen back\n"); }
        return r;
    }
    if (r) { if (r != -EBUSY) fprintf(stderr, "revive-kms-present: commit failed: %s\n", strerror(-r)); return r; }
    if (!modeset_done) {         // blocking modeset: on screen at once
        modeset_done = 1;
        shown = b;
        ack(b);
    } else {
        pending = b;
        flips_left = nout;
        flip_asked = now_ms();
    }
    return 0;
}

// Tell the Mac which frame is now on the glass (4 bytes, big endian, frame number counted from 0 in stream
// order). stdin is the TCP socket, so this goes straight back; the Mac turns it into a measured delay.
static void ack(int b) {
    uint32_t n = buf[b].frame_no;
    uint8_t m[4] = { n >> 24, n >> 16, n >> 8, n };
    if (write(0, m, 4) < 0) { /* the Mac may be gone already: ignore */ }
}

static void on_flip(int fd_, unsigned seq, unsigned s, unsigned us, unsigned crtc, void *data) {
    (void)fd_; (void)seq; (void)s; (void)us; (void)crtc; (void)data;
    if (--flips_left > 0) return;    // one event per tile; the frame is up when all have flipped
    timing(&t_flip, &m_flip, &n_flip, now_ms() - flip_asked);
    shown = pending;
    pending = -1;
    ack(shown);
    if (waiting >= 0) { int w = waiting; waiting = -1; commit(w); }
}

// Wait until the flip in flight is done, at most ~100 ms (a lost event must never hang us).
static void wait_flip(drmEventContext *ev) {
    for (int i = 0; i < 10 && pending >= 0; i++) {
        struct pollfd p = { .fd = fd, .events = POLLIN };
        if (poll(&p, 1, 10) > 0) drmHandleEvent(fd, ev);
    }
    if (pending >= 0) { shown = pending; pending = -1; flips_left = 0; }
}

static int free_buffer(void) {
    for (int i = 0; i < NBUF; i++) if (i != shown && i != pending && i != waiting) return i;
    return waiting;      // all busy: overwrite the frame that is still waiting (it is older)
}

// ---- The pointer, drawn by the iMac itself (2026-12-17) ----
// The mouse is plugged into the iMac: its movements come straight from revive-input ("d dx dy seq") and move the
// graphics chip's hardware pointer at once, instead of waiting ~40 ms for the Mac's picture with the pointer in it.
// The Mac (which leaves the pointer out of its picture then) says where its pointer really is ("pos x y seq w h",
// in points of the iMac's screen on the Mac; seq = the last movement it has applied): shown = that position plus
// the movements it hasn't applied yet, so the two never drift apart. "hide" when it left the iMac's screen,
// "shape w h hotx hoty ppp <base64 BGRA premultiplied>" for arrow, text cursor, hand ... (w, h in pixels, ppp
// pixels per point, hot spot in points)
#define CUR_SOCK "/run/reviveos/cursor.sock"
static int csock = -1, cur_visible = 0, cur_have_pos = 0, cur_have_shape = 0, cur_set = 0;
static double ax, ay, aw = 0, ah = 0;            // the Mac's position and its screen size (points)
static uint32_t aseq;
static struct { uint32_t seq; int dx, dy; } dring[256];
static unsigned dhead, dcount;
static uint32_t cur_handle; static uint8_t *cur_map; static int cur_pitch, cur_w = 64, cur_h = 64, hot_x, hot_y;

static void cursor_open(void) {
    mkdir("/run/reviveos", 0755);
    unlink(CUR_SOCK);
    csock = socket(AF_UNIX, SOCK_DGRAM | SOCK_CLOEXEC | SOCK_NONBLOCK, 0);
    struct sockaddr_un a = { .sun_family = AF_UNIX };
    snprintf(a.sun_path, sizeof a.sun_path, "%s", CUR_SOCK);
    if (csock < 0 || bind(csock, (struct sockaddr *)&a, sizeof a)) { if (csock >= 0) close(csock); csock = -1; return; }
    chmod(CUR_SOCK, 0666);
    int big = 1 << 20; setsockopt(csock, SOL_SOCKET, SO_RCVBUF, &big, sizeof big);
    uint64_t cw = 64, ch = 64;
    drmGetCap(fd, DRM_CAP_CURSOR_WIDTH, &cw); drmGetCap(fd, DRM_CAP_CURSOR_HEIGHT, &ch);
    cur_w = (int)(cw > 256 ? 256 : cw); cur_h = (int)(ch > 256 ? 256 : ch);
    struct drm_mode_create_dumb c = { .width = cur_w, .height = cur_h, .bpp = 32 };
    if (drmIoctl(fd, DRM_IOCTL_MODE_CREATE_DUMB, &c)) { close(csock); csock = -1; return; }
    struct drm_mode_map_dumb m = { .handle = c.handle };
    if (drmIoctl(fd, DRM_IOCTL_MODE_MAP_DUMB, &m)) { close(csock); csock = -1; return; }
    cur_map = mmap(0, c.size, PROT_READ | PROT_WRITE, MAP_SHARED, fd, m.offset);
    if (cur_map == MAP_FAILED) { cur_map = NULL; close(csock); csock = -1; return; }
    memset(cur_map, 0, c.size);
    cur_handle = c.handle; cur_pitch = (int)c.pitch;
    fprintf(stderr, "revive-kms-present: pointer drawn on the iMac (%dx%d hardware pointer)\n", cur_w, cur_h);
}

// points of the Mac's screen -> panel pixels
static double cur_scale_x(void) { return aw > 0 ? (double)panel_w / aw : 2.0; }
static double cur_scale_y(void) { return ah > 0 ? (double)panel_h / ah : 2.0; }

static void cursor_show(void) {
    int show = cur_visible && cur_have_pos && cur_have_shape && !is_off;
    if (!show) {
        if (cur_set) for (int i = 0; i < nout; i++) drmModeSetCursor(fd, out[i].crtc, 0, 0, 0);
        cur_set = 0;
        return;
    }
    if (!cur_set) {
        for (int i = 0; i < nout; i++) {
            int r = drmModeSetCursor(fd, out[i].crtc, cur_handle, cur_w, cur_h);
            if (r) fprintf(stderr, "revive-kms-present: pointer on crtc %u failed: %s\n", out[i].crtc, strerror(-r));
        }
        cur_set = 1;
        fprintf(stderr, "revive-kms-present: pointer shown\n");
    }
    double px = ax, py = ay;                       // the Mac's position plus the movements it hasn't applied yet
    for (unsigned k = 0; k < dcount; k++) { unsigned j = (dhead + k) % 256; if ((int32_t)(dring[j].seq - aseq) > 0) { px += dring[j].dx; py += dring[j].dy; } }
    if (aw > 0) { if (px < 0) px = 0; if (px > aw - 1) px = aw - 1; }
    if (ah > 0) { if (py < 0) py = 0; if (py > ah - 1) py = ah - 1; }
    int x = (int)lround(px * cur_scale_x()) - hot_x, y = (int)lround(py * cur_scale_y()) - hot_y;
    for (int i = 0; i < nout; i++) {
        int r = drmModeMoveCursor(fd, out[i].crtc, x - out[i].tile_x, y);
        static int warned;
        if (r && warned++ < 5) fprintf(stderr, "revive-kms-present: moving the pointer on crtc %u failed: %s\n", out[i].crtc, strerror(-r));
    }
}

static int b64v(int c) {
    if (c >= 'A' && c <= 'Z') return c - 'A';
    if (c >= 'a' && c <= 'z') return c - 'a' + 26;
    if (c >= '0' && c <= '9') return c - '0' + 52;
    if (c == '+') return 62;
    if (c == '/') return 63;
    return -1;
}

static void cursor_shape(int w, int h, double hx, double hy, double ppp, const char *b64) {
    if (w <= 0 || h <= 0 || w > 256 || h > 256) return;
    static uint8_t img[256 * 256 * 4];
    size_t n = 0; unsigned acc = 0; int bits = 0;
    for (const char *p = b64; *p && n < (size_t)w * h * 4; p++) {
        int v = b64v(*p); if (v < 0) continue;
        acc = (acc << 6) | (unsigned)v; bits += 6;
        if (bits >= 8) { bits -= 8; img[n++] = (uint8_t)(acc >> bits); }
    }
    if (n < (size_t)w * h * 4) return;
    // the Mac's image has ppp pixels per point (it sends it sharp, at about the panel's scale): scaled to the
    // panel's pixels, nearest neighbour; the hot spot comes in points
    if (ppp <= 0) ppp = 1;
    double sx = cur_scale_x() / ppp, sy = cur_scale_y() / ppp;
    memset(cur_map, 0, (size_t)cur_pitch * cur_h);
    for (int y = 0; y < cur_h; y++) {
        int iy = (int)(y / sy); if (iy >= h) break;
        uint32_t *row = (uint32_t *)(cur_map + (size_t)y * cur_pitch);
        for (int x = 0; x < cur_w; x++) {
            int ix = (int)(x / sx); if (ix >= w) break;
            const uint8_t *q = img + ((size_t)iy * w + ix) * 4;      // B G R A (premultiplied)
            row[x] = (uint32_t)q[3] << 24 | (uint32_t)q[2] << 16 | (uint32_t)q[1] << 8 | q[0];
        }
    }
    hot_x = (int)lround(hx * cur_scale_x()); hot_y = (int)lround(hy * cur_scale_y());
    cur_have_shape = 1;
    if (cur_set) for (int i = 0; i < nout; i++) drmModeSetCursor(fd, out[i].crtc, cur_handle, cur_w, cur_h);
    cursor_show();
}

static void cursor_message(void) {
    static char m[300001];
    for (;;) {
        ssize_t n = recv(csock, m, sizeof m - 1, 0);
        if (n <= 0) return;
        m[n] = 0;
        { static int seen[4]; int k = m[0] == 'd' ? 0 : m[0] == 'p' ? 1 : m[0] == 'h' ? 2 : 3;
          if (seen[k]++ < 2) fprintf(stderr, "revive-kms-present: pointer message: %.60s\n", m); }
        if (m[0] == 'd' && m[1] == ' ') {
            int dx, dy; unsigned sq;
            if (sscanf(m + 2, "%d %d %u", &dx, &dy, &sq) == 3) {
                unsigned j = (dhead + dcount) % 256;
                if (dcount == 256) { dhead = (dhead + 1) % 256; j = (dhead + 255) % 256; } else dcount++;
                dring[j].seq = sq; dring[j].dx = dx; dring[j].dy = dy;
                cursor_show();
            }
        } else if (!strncmp(m, "pos ", 4)) {
            double x, y, w, h; unsigned sq;
            if (sscanf(m + 4, "%lf %lf %u %lf %lf", &x, &y, &sq, &w, &h) == 5) {
                int rescale = (w != aw || h != ah);
                ax = x; ay = y; aseq = sq; aw = w; ah = h; cur_have_pos = 1; cur_visible = 1;
                while (dcount && (int32_t)(dring[dhead].seq - aseq) <= 0) { dhead = (dhead + 1) % 256; dcount--; }
                if (rescale) cur_have_shape = 0;     // a new screen size: wait for the shape at the new scale
                cursor_show();
            }
        } else if (!strncmp(m, "hide", 4)) {
            cur_visible = 0; cursor_show();
        } else if (!strncmp(m, "shape ", 6)) {
            int w, h, off = 0; double hx, hy, ppp;
            if (sscanf(m + 6, "%d %d %lf %lf %lf %n", &w, &h, &hx, &hy, &ppp, &off) == 5 && off > 0) cursor_shape(w, h, hx, hy, ppp, m + 6 + off);
        }
    }
}

static enum AVPixelFormat pick_vaapi(AVCodecContext *c, const enum AVPixelFormat *fmts) {
    (void)c;
    for (const enum AVPixelFormat *f = fmts; *f != AV_PIX_FMT_NONE; f++) if (*f == AV_PIX_FMT_VAAPI) return *f;
    fprintf(stderr, "revive-kms-present: the graphics chip can't decode this stream: CPU\n");
    return fmts[0];
}

int main(int argc, char **argv) {
    struct sigaction sa = { 0 };
    sa.sa_handler = on_wake;                                    // no SA_RESTART: poll() wakes up
    sigaction(SIGUSR1, &sa, NULL);
    sigaction(SIGUSR2, &sa, NULL);
    fd = open("/dev/dri/card0", O_RDWR | O_CLOEXEC);
    if (fd < 0) die("open /dev/dri/card0");
    if (drmSetClientCap(fd, DRM_CLIENT_CAP_UNIVERSAL_PLANES, 1) || drmSetClientCap(fd, DRM_CLIENT_CAP_ATOMIC, 1))
        die("atomic KMS not available");
    drmSetMaster(fd);
    find_outputs();
    if (argc > 1 && !strcmp(argv[1], "--blank")) {          // hold the screen off until SIGUSR2 / SIGTERM
        while (!is_off) { screen_off(NULL); if (!is_off) usleep(200000); }
        while (want_off()) usleep(200000);
        return 0;
    }

    // The CPU is free now that the graphics chip decodes: use it to pass the picture on without waiting.
    //  - real-time priority: sound, network and logs never make a frame wait (the worst frames, 60-80 ms)
    //  - locked in memory: never paged out
    {
        struct sched_param sp = { .sched_priority = 20 };
        if (sched_setscheduler(0, SCHED_FIFO, &sp) == 0) fprintf(stderr, "revive-kms-present: real-time priority\n");
        mlockall(MCL_CURRENT | MCL_FUTURE);
    }
    cursor_open();
    const AVCodec *codec = avcodec_find_decoder(AV_CODEC_ID_H264);
    AVCodecParserContext *parser = av_parser_init(AV_CODEC_ID_H264);
    AVCodecContext *ctx = avcodec_alloc_context3(codec);
    // Slice threads (never frame threads: those add a frame of delay per thread). They only help when the sender
    // cuts each frame into slices (the Mac app does, 2026-12-16); then the 4 cores decode one frame together.
    ctx->thread_count = 4;
    ctx->thread_type = FF_THREAD_SLICE;
    ctx->flags |= AV_CODEC_FLAG_LOW_DELAY;
    // The iMac's graphics chip decodes (VA-API, AMD UVD): one core took 6-10 ms per frame and 27-60 ms per key
    // frame (2026-12-16). Falls back to the CPU if the chip can't (or REVIVE_NO_VAAPI is set).
    if (getenv("REVIVE_AV_VERBOSE") || access("/run/reviveos/av-verbose", F_OK) == 0) av_log_set_level(AV_LOG_DEBUG);
    AVBufferRef *hw = NULL;
    if (!getenv("REVIVE_NO_VAAPI") && av_hwdevice_ctx_create(&hw, AV_HWDEVICE_TYPE_VAAPI, "/dev/dri/renderD128", NULL, 0) == 0) {
        ctx->hw_device_ctx = av_buffer_ref(hw);
        ctx->get_format = pick_vaapi;
        // the Mac sends "Constrained High", which VA-API lists only as High (a subset: decodes the same)
        ctx->hwaccel_flags |= AV_HWACCEL_FLAG_ALLOW_PROFILE_MISMATCH;
        va = ((AVVAAPIDeviceContext *)((AVHWDeviceContext *)hw->data)->hwctx)->display;
        fprintf(stderr, "revive-kms-present: decoding on the graphics chip (VA-API)\n");
    } else fprintf(stderr, "revive-kms-present: decoding on the CPU\n");
    ctx->flags2 |= AV_CODEC_FLAG2_FAST;
    if (avcodec_open2(ctx, codec, NULL) < 0) die("H.264 decoder");
    AVPacket *pkt = av_packet_alloc();
    AVFrame *frame = av_frame_alloc(), *sw = av_frame_alloc();
    int gpu_ok = va != NULL && !getenv("REVIVE_NO_ZEROCOPY");
    struct SwsContext *sws = NULL;
    int sws_w = 0, sws_h = 0, sws_fmt = -1;

    drmEventContext ev = { .version = 3, .page_flip_handler2 = on_flip };   // v3: one event per CRTC
    static uint8_t in[1 << 18];
    unsigned long frames = 0;
    struct pollfd pfd[3] = { { .fd = 0, .events = POLLIN }, { .fd = fd, .events = POLLIN }, { .fd = csock, .events = POLLIN } };

    for (;;) {
        int off = want_off();
        if (off && !is_off) screen_off(&ev);
        if (!off && is_off && shown >= 0 && buf[shown].map) {   // on again: newest frame, full mode set
            if (commit(shown) == 0) { is_off = 0; fprintf(stderr, "revive-kms-present: screen on\n"); }
        }
        int pr = poll(pfd, csock >= 0 ? 3 : 2, (pending >= 0 || off != is_off) ? 100 : -1);
        if (pr < 0) { if (errno == EINTR) continue; die("poll"); }
        if (pr == 0) { wait_flip(&ev); if (waiting >= 0) { int w = waiting; waiting = -1; commit(w); } continue; }
        if (pfd[1].revents & POLLIN) drmHandleEvent(fd, &ev);
        if (csock >= 0 && (pfd[2].revents & POLLIN)) cursor_message();
        if (!(pfd[0].revents & (POLLIN | POLLHUP))) continue;
        ssize_t n = read(0, in, sizeof in);
        if (n <= 0) break;                         // the Mac stopped sending
        // acknowledge at once (stdin is the TCP socket): the Mac's network stack never holds a frame back waiting
        // for a delayed acknowledgement. Linux turns quick-ack off again by itself, so after every read.
        { int one = 1; setsockopt(0, IPPROTO_TCP, TCP_QUICKACK, &one, sizeof one); }
        uint8_t *data = in;
        while (n > 0) {
            int used = av_parser_parse2(parser, ctx, &pkt->data, &pkt->size, data, (int)n,
                                        AV_NOPTS_VALUE, AV_NOPTS_VALUE, 0);
            data += used; n -= used;
            if (!pkt->size) continue;
            // slices in this frame (NAL types 1 and 5 after a start code)
            n_pkts++;
            for (int i = 0; i + 3 < pkt->size; i++)
                if (pkt->data[i] == 0 && pkt->data[i + 1] == 0 && pkt->data[i + 2] == 1) {
                    int t = pkt->data[i + 3] & 0x1f;
                    if (t == 1 || t == 5) n_slices++;
                    i += 2;
                }
            double d0 = now_ms();
            if (avcodec_send_packet(ctx, pkt) < 0) continue;
            while (avcodec_receive_frame(ctx, frame) == 0) {
                if (frame->format == AV_PIX_FMT_VAAPI && gpu_ok) {   // zero-copy: the picture stays on the chip
                    { double dd = now_ms() - d0; t_dec += dd; if (dd > m_dec) m_dec = dd; n_dec++; }
                    // The chip's video processor scales to the panel's full size while it converts the colours, so
                    // the display engine shows the picture 1:1: older AMD display engines (DCE) refuse the hardware
                    // pointer over a plane they scale (2026-12-17, Home: "Invalid argument").
                    if (!buf[0].gpu || stream_w != frame->width || stream_h != frame->height) {
                        wait_flip(&ev);
                        stream_w = frame->width; stream_h = frame->height;
                        if (make_gpu_buffers(panel_w, panel_h)) { gpu_ok = 0; free_buffers(); }
                        else fprintf(stderr, "revive-kms-present: stream %dx%d, scaled to %dx%d on the chip\n", frame->width, frame->height, panel_w, panel_h);
                    }
                    if (gpu_ok) {
                        int b = free_buffer();
                        buf[b].frame_no = (uint32_t)frames;
                        // the chip decodes in the background: wait for it here, so "decode" is the real decode time
                        vaSyncSurface(va, (VASurfaceID)(uintptr_t)frame->data[3]);
                        { double dd = now_ms() - d0; t_dec2 += dd; if (dd > m_dec2) m_dec2 = dd; }
                        double c0 = now_ms();
                        if (gpu_convert((VASurfaceID)(uintptr_t)frame->data[3], b)) {
                            fprintf(stderr, "revive-kms-present: graphics chip: colour conversion failed: CPU path\n");
                            gpu_ok = 0; wait_flip(&ev); free_buffers();
                        } else {
                            { double cc = now_ms() - c0; t_conv += cc; if (cc > m_conv) m_conv = cc; }
                            if (is_off) { shown = b; ack(b); }
                            else if (pending >= 0) { if (waiting >= 0) n_replaced++; waiting = b; }
                            else if (commit(b)) { waiting = -1; }
                            if (++frames == 1) fprintf(stderr, "revive-kms-present: first frame on screen\n");
                            report();
                            continue;
                        }
                    }
                }
                if (frame->format == AV_PIX_FMT_VAAPI) {           // decoded on the chip: fetch it (NV12)
                    av_frame_unref(sw);
                    if (av_hwframe_transfer_data(sw, frame, 0) < 0) { fprintf(stderr, "revive-kms-present: fetching a frame failed\n"); continue; }
                    av_frame_copy_props(sw, frame);
                    av_frame_unref(frame);
                    av_frame_move_ref(frame, sw);
                }
                { double dd = now_ms() - d0; t_dec += dd; if (dd > m_dec) m_dec = dd; n_dec++; }
                if (!buf[0].map || buf[0].gpu || buf[0].w != frame->width || buf[0].h != frame->height) {
                    // a new stream size (or leaving the chip's buffers): wait for flips in flight, then new buffers
                    wait_flip(&ev);
                    make_buffers(frame->width, frame->height);
                    fprintf(stderr, "revive-kms-present: stream %dx%d\n", frame->width, frame->height);
                }
                if (!sws || sws_w != frame->width || sws_h != frame->height || sws_fmt != frame->format) {
                    sws_freeContext(sws);
                    // all 4 cores for the colour conversion (one core took a large share of every frame's time)
                    sws = sws_alloc_context();
                    av_opt_set_int(sws, "srcw", frame->width, 0); av_opt_set_int(sws, "srch", frame->height, 0);
                    av_opt_set_int(sws, "src_format", frame->format, 0);
                    av_opt_set_int(sws, "dstw", frame->width, 0); av_opt_set_int(sws, "dsth", frame->height, 0);
                    av_opt_set_int(sws, "dst_format", AV_PIX_FMT_BGR0, 0);
                    av_opt_set_int(sws, "sws_flags", SWS_POINT, 0);
                    av_opt_set_int(sws, "threads", 4, 0);
                    if (sws_init_context(sws, NULL, NULL) < 0) die("swscale");
                    sws_w = frame->width; sws_h = frame->height; sws_fmt = frame->format;
                }
                int b = free_buffer();
                buf[b].frame_no = (uint32_t)frames;
                uint8_t *dst[4] = { buf[b].map };
                int dst_stride[4] = { (int)buf[b].pitch };
                double c0 = now_ms();
                sws_scale(sws, (const uint8_t *const *)frame->data, frame->linesize, 0, frame->height, dst, dst_stride);
                { double cc = now_ms() - c0; t_conv += cc; if (cc > m_conv) m_conv = cc; }
                if (is_off) { shown = b; ack(b); }     // screen off: keep decoding, show it when on again
                else if (pending >= 0) { if (waiting >= 0) n_replaced++; waiting = b; }     // shown as soon as the current flip is done
                else if (commit(b)) { waiting = -1; }
                if (++frames == 1) fprintf(stderr, "revive-kms-present: first frame on screen\n");
                report();
            }
        }
    }
    fprintf(stderr, "revive-kms-present: stream ended after %lu frames\n", frames);
    wait_flip(&ev);
    return 0;
}
