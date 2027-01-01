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
// "revive-kms-present --v4l2 /dev/videoN" shows an HDMI capture stick instead of a stream (the HDMI fallback): the
// stick's frames are read straight from the device (uncompressed NV12/YUYV, or MJPEG decoded on 4 cores), colour-
// converted once on 4 cores with the right colour space and range, and flipped onto both tiles like a stream; the
// display engine scales them up. Before this the capture went through GStreamer, a GL window and the compositor
// (CPU colour conversion of unknown range, a soft GL stretch, a frame more in the compositor; Mike, 2026-12-18).
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <linux/input.h>
#include <glob.h>
#include <poll.h>
#include <pthread.h>
#include <semaphore.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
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
#include <linux/videodev2.h>
#include <sys/ioctl.h>
#include <linux/kd.h>
#include <linux/vt.h>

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
struct buffer { uint32_t handle, fb, pitch; uint64_t size; uint8_t *map; int w, h; uint32_t frame_no; int gpu; VASurfaceID surf; };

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
        // a CRTC this connector can use and nobody else has: the one it is on now first (taking over the screen
        // without a mode set needs the same CRTC), else the first free one
        uint32_t cur_crtc = 0;
        if (conn->encoder_id) {
            drmModeEncoder *ce = drmModeGetEncoder(fd, conn->encoder_id);
            if (ce) { cur_crtc = ce->crtc_id; drmModeFreeEncoder(ce); }
        }
        for (int pass = 0; pass < 2 && !o->crtc; pass++)
        for (int e = 0; e < conn->count_encoders && !o->crtc; e++) {
            drmModeEncoder *enc = drmModeGetEncoder(fd, conn->encoders[e]);
            for (int k = 0; enc && k < res->count_crtcs; k++)
                if ((enc->possible_crtcs & (1u << k)) && !(used_crtcs & (1u << k)) &&
                    (pass == 1 || res->crtcs[k] == cur_crtc)) {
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
static VAContextID vpp = VA_INVALID_ID;
static VAConfigID vppcfg = VA_INVALID_ID;

static void free_buffers(void) {
    for (int i = 0; i < NBUF; i++) {
        if (buf[i].gpu) {
            drmModeRmFB(fd, buf[i].fb);
            struct drm_gem_close g = { .handle = buf[i].handle };
            drmIoctl(fd, DRM_IOCTL_GEM_CLOSE, &g);
            vaDestroySurfaces(va, &buf[i].surf, 1);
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
    free_buffers();
    VASurfaceID surfs[NBUF];
    for (int i = 0; i < NBUF; i++) {
        VASurfaceAttrib a = { .type = VASurfaceAttribPixelFormat, .flags = VA_SURFACE_ATTRIB_SETTABLE,
                              .value = { .type = VAGenericValueTypeInteger, .value.i = VA_FOURCC_BGRX } };
        if (vaCreateSurfaces(va, VA_RT_FORMAT_RGB32, w, h, &surfs[i], 1, &a, 1) != VA_STATUS_SUCCESS) {
            fprintf(stderr, "revive-kms-present: graphics chip: no RGB surface\n"); return -1;
        }
        VADRMPRIMESurfaceDescriptor d;
        if (vaExportSurfaceHandle(va, surfs[i], VA_SURFACE_ATTRIB_MEM_TYPE_DRM_PRIME_2,
                                  VA_EXPORT_SURFACE_WRITE_ONLY | VA_EXPORT_SURFACE_COMPOSED_LAYERS, &d) != VA_STATUS_SUCCESS) {
            fprintf(stderr, "revive-kms-present: graphics chip: can't share the surface\n"); vaDestroySurfaces(va, &surfs[i], 1); return -1;
        }
        uint32_t handle = 0;
        int r = drmPrimeFDToHandle(fd, d.objects[0].fd, &handle);
        for (uint32_t o = 0; o < d.num_objects; o++) close(d.objects[o].fd);
        if (r) { fprintf(stderr, "revive-kms-present: graphics chip: import failed\n"); vaDestroySurfaces(va, &surfs[i], 1); return -1; }
        uint32_t handles[4] = { handle }, pitches[4] = { d.layers[0].pitch[0] }, offsets[4] = { d.layers[0].offset[0] };
        uint64_t mods[4] = { d.objects[0].drm_format_modifier };
        uint32_t fb = 0;
        if (d.objects[0].drm_format_modifier != DRM_FORMAT_MOD_INVALID)
            r = drmModeAddFB2WithModifiers(fd, w, h, d.layers[0].drm_format, handles, pitches, offsets, mods, &fb, DRM_MODE_FB_MODIFIERS);
        else
            r = drmModeAddFB2(fd, w, h, d.layers[0].drm_format, handles, pitches, offsets, &fb, 0);
        if (r) {
            fprintf(stderr, "revive-kms-present: graphics chip: the display can't show its surface (%s)\n", strerror(-r));
            struct drm_gem_close g = { .handle = handle }; drmIoctl(fd, DRM_IOCTL_GEM_CLOSE, &g);
            vaDestroySurfaces(va, &surfs[i], 1); return -1;
        }
        buf[i] = (struct buffer){ .handle = handle, .fb = fb, .pitch = pitches[0], .w = w, .h = h, .gpu = 1, .surf = surfs[i] };
    }
    if (vaCreateConfig(va, VAProfileNone, VAEntrypointVideoProc, NULL, 0, &vppcfg) != VA_STATUS_SUCCESS ||
        vaCreateContext(va, vppcfg, w, h, VA_PROGRESSIVE, surfs, NBUF, &vpp) != VA_STATUS_SUCCESS) {
        fprintf(stderr, "revive-kms-present: graphics chip: no video processor\n"); return -1;
    }
    modeset_done = 0;
    fprintf(stderr, "revive-kms-present: zero-copy: decode, colour and display all on the graphics chip\n");
    return 0;
}

// decoded surface -> RGB surface of buffer b, on the chip's video processor
static int gpu_convert(VASurfaceID in, int b) {
    VAProcPipelineParameterBuffer p = { 0 };
    p.surface = in;
    p.surface_color_standard = VAProcColorStandardBT709;
    p.output_color_standard = VAProcColorStandardBT709;
    p.input_color_properties.color_range = VA_SOURCE_RANGE_REDUCED;     // the senders' video range (16-235)
    p.output_color_properties.color_range = VA_SOURCE_RANGE_FULL;
    p.output_background_color = 0xff000000;
    VABufferID pb;
    if (vaCreateBuffer(va, vpp, VAProcPipelineParameterBufferType, sizeof p, 1, &p, &pb) != VA_STATUS_SUCCESS) return -1;
    int ok = vaBeginPicture(va, vpp, buf[b].surf) == VA_STATUS_SUCCESS &&
             vaRenderPicture(va, vpp, &pb, 1) == VA_STATUS_SUCCESS &&
             vaEndPicture(va, vpp) == VA_STATUS_SUCCESS;
    vaDestroyBuffer(va, pb);
    if (!ok) return -1;
    return vaSyncSurface(va, buf[b].surf) == VA_STATUS_SUCCESS ? 0 : -1;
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
// Frames really shown per second, one line every 5 s while a picture runs, into /run/reviveos/fps/fps.log (Send Logs To Dev
// has its own section for it; the journal's last 800 lines are too short to hold it). The two files together keep about
// 128 KB. The first period after a start is skipped: its length isn't known.
#define FPS_LOG "/run/reviveos/fps/fps.log"
static void fps_log(double period_ms, unsigned shown, unsigned decoded, unsigned replaced) {
    if (period_ms < 1000) return;
    struct stat st;
    mkdir("/run/reviveos/fps", 0755);       // revive-display-rx makes it for the user revive as well (the window path)
    if (stat(FPS_LOG, &st) == 0 && st.st_size > 65536) rename(FPS_LOG, FPS_LOG ".1");
    FILE *f = fopen(FPS_LOG, "a");
    if (!f) return;
    time_t now = time(NULL);
    struct tm tm;
    localtime_r(&now, &tm);
    char ts[16];
    strftime(ts, sizeof ts, "%H:%M:%S", &tm);
    fprintf(f, "%s shown %.0f fps, decoded %.0f fps, %u replaced while waiting (direct)\n", ts,
        shown * 1000.0 / period_ms, decoded * 1000.0 / period_ms, replaced);
    fclose(f);
}
static void report(void) {
    double t = now_ms();
    if (t - last_report < 5000) return;
    if (n_dec || n_flip) fps_log(last_report > 0 ? t - last_report : 0, n_flip, n_dec, n_replaced);
    if (n_dec && t_dec2 > 0) fprintf(stderr, "revive-kms-present: graphics chip: decode done after %.1f ms (max %.1f)\n", t_dec2 / n_dec, m_dec2);
    t_dec2 = m_dec2 = 0;
    if (n_dec) fprintf(stderr, "revive-kms-present: %u frames (%.1f slices each): decode %.1f ms (max %.1f), convert %.1f (max %.1f), flip %.1f (max %.1f), %u replaced while waiting\n",
        n_dec, n_pkts ? (double)n_slices / n_pkts : 0, t_dec / n_dec, m_dec, t_conv / n_dec, m_conv, n_flip ? t_flip / n_flip : 0, m_flip, n_replaced);
    t_dec = t_conv = t_flip = m_dec = m_conv = m_flip = 0; n_dec = n_flip = n_replaced = n_slices = n_pkts = 0; last_report = t;
}

#define SCREEN_OFF_FLAG "/run/reviveos/screen-off"
static int want_off(void) { return access(SCREEN_OFF_FLAG, F_OK) == 0; }

// Full power while the picture moves (2026-12-22: 3-5 ms less delay and fewer pictures left out on a 2015 5K iMac),
// normal power, heat and fans while it stands still. Moving = 12 pictures within half a second; back to normal after 8 s
// without that. The settings before are kept in a file ("path value" per line): the next stream or "revive-av off"
// puts them back when this program was stopped halfway. The writes go through a thread of their own: the graphics chip's
// power controller can take long to answer, and the picture must never wait for it.
#define POWER_BEFORE "/run/reviveos/power-normal"
static sem_t power_sem;
static volatile int power_want;
static int power_on, burst_i;
static double burst[12], last_burst;
static void put(const char *path, const char *v) {
    int f = open(path, O_WRONLY | O_CLOEXEC); if (f < 0) return;
    if (write(f, v, strlen(v)) < 0) { /* not every chip takes it */ }
    close(f);
}
static void raise_all(FILE *keep, const char *pattern, const char *v) {
    glob_t g;
    if (glob(pattern, 0, NULL, &g)) return;
    for (size_t i = 0; i < g.gl_pathc; i++) {
        char old[64] = "";
        FILE *f = fopen(g.gl_pathv[i], "r"); if (!f) continue;
        if (fscanf(f, "%63s", old) != 1) old[0] = 0;
        fclose(f);
        if (keep && old[0]) { fprintf(keep, "%s %s\n", g.gl_pathv[i], old); fflush(keep); }
        put(g.gl_pathv[i], v);
    }
    globfree(&g);
}
static void *power_thread(void *arg) {
    (void)arg;
    int lat = -1;
    for (;;) {
        while (sem_wait(&power_sem) < 0 && errno == EINTR) {}
        if (power_want) {
            FILE *keep = access(POWER_BEFORE, F_OK) ? fopen(POWER_BEFORE, "w") : NULL;   // there already: the true ones
            // only the driver this was measured with (the 5K iMacs); others keep their own way
            char drv[256]; ssize_t n = readlink("/sys/class/drm/card0/device/driver", drv, sizeof drv - 1);
            drv[n > 0 ? n : 0] = 0;
            if (strstr(drv, "/amdgpu")) raise_all(keep, "/sys/class/drm/card0/device/power_dpm_force_performance_level", "high");
            raise_all(keep, "/sys/devices/system/cpu/cpu[0-9]*/cpufreq/energy_performance_preference", "performance");
            if (keep) fclose(keep);
            // no deep sleep of the processor between two pictures (waking from it takes time); ends when closed
            int32_t us = 20;
            if (lat < 0) lat = open("/dev/cpu_dma_latency", O_WRONLY | O_CLOEXEC);
            if (lat >= 0 && write(lat, &us, sizeof us) < 0) { /* the rest helps on its own */ }
        } else {
            if (lat >= 0) close(lat);
            lat = -1;
            FILE *f = fopen(POWER_BEFORE, "r");
            if (f) { char path[256], v[64]; while (fscanf(f, "%255s %63s", path, v) == 2) put(path, v); fclose(f); unlink(POWER_BEFORE); }
        }
    }
    return NULL;
}
static void power_start(void) {
    sem_init(&power_sem, 0, 0);
    power_on = access(POWER_BEFORE, F_OK) == 0;      // an earlier stream left it at full power
    last_burst = now_ms();
    pthread_attr_t a; struct sched_param sp = { 0 }; pthread_t t;
    pthread_attr_init(&a);
    pthread_attr_setinheritsched(&a, PTHREAD_EXPLICIT_SCHED);       // not real-time like the picture
    pthread_attr_setschedpolicy(&a, SCHED_OTHER); pthread_attr_setschedparam(&a, &sp);
    pthread_attr_setdetachstate(&a, PTHREAD_CREATE_DETACHED);
    if (pthread_create(&t, &a, power_thread, NULL)) fprintf(stderr, "revive-kms-present: no power thread\n");
    pthread_attr_destroy(&a);
}
static void power_set(int on) {
    if (on == power_on) return;
    power_on = power_want = on;
    fprintf(stderr, "revive-kms-present: %s\n", on ? "the picture moves: full power" : "the picture stands still: normal power");
    sem_post(&power_sem);
}
static void power_picture(void) {      // a picture has come
    double t = now_ms(), oldest = burst[burst_i];
    burst[burst_i] = t; burst_i = (burst_i + 1) % 12;
    if (oldest > 0 && t - oldest < 500) { last_burst = t; if (!want_off()) power_set(1); }
}
static void power_check(void) { if (power_on && (now_ms() - last_burst > 8000 || want_off())) power_set(0); }

static int is_off = 0;
static void on_wake(int s) { (void)s; }           // just interrupts poll()
static void wait_flip(drmEventContext *ev);

// Panel off: every tile's plane, CRTC and connector released (the eDP link goes down, backlight with it).
// Quick sleep (2026-12-17, Mike: "wake needs to be instant"): "Sleep iMac Display" shows black with the backlight at
// its lowest; the panel and its link stay up, so waking is one commit (well under a second) instead of the ~8 s the
// 2015 panel needs to power up. After 10 minutes asleep the panel is switched fully off (screen_off) to save power.
static int commit(int b);
static void screen_off(drmEventContext *ev);
static int quick_off = 0;
static double quick_since;
static uint32_t black_fb, black_handle;
static int bw, bh;
static int saved_bl = -1;
static const char *BL = "/run/reviveos/backlight/brightness";   // revive-brightness: 0-100, 0 = backlight off

static int read_bl(void) { FILE *f = fopen(BL, "r"); int v = -1; if (f) { if (fscanf(f, "%d", &v) != 1) v = -1; fclose(f); } return v; }
static void write_bl(int v) { FILE *f = fopen(BL, "w"); if (f) { fprintf(f, "%d", v); fclose(f); } }
// The brightness before a quick sleep is kept in a file too (the same one revive-screen uses): the stream or capture
// can end while the screen sleeps, and the value in this program's memory was lost with it (2026-12-18, TEST stayed
// at the lowest backlight after waking).
static const char *SAVED_BL = "/run/reviveos/saved-bl";
static void save_bl_file(int v) { FILE *f = fopen(SAVED_BL, "w"); if (f) { fprintf(f, "%d\n", v); fclose(f); } }
// The brightness to wake up with: what this program saved, else what the file says (another picture program put the
// screen to sleep: a stream that reconnected, 2026-12-25), else 80 %. Never 0.
static int bl_to_wake_with(void) {
    int v = saved_bl, max = 0;
    FILE *f;
    if (v <= 0 && (f = fopen(SAVED_BL, "r"))) { if (fscanf(f, "%d", &v) != 1) v = -1; fclose(f); }
    if (v <= 0) {
        f = fopen("/run/reviveos/backlight/max_brightness", "r"); if (f) { if (fscanf(f, "%d", &max) != 1) max = 0; fclose(f); }
        if (max > 0) v = max * 4 / 5;
    }
    return v;
}
// The screen is awake (again) and the backlight is still at the lowest: back to the brightness from before the sleep.
// A brightness somebody set meanwhile is left alone, and 0 on the slider stays off.
// Mike, 2026-12-25: the picture ran and the screen was dark. The Mac had reconnected a few times while the screen slept;
// the program that woke the screen was not the one that had put it to sleep, had "nothing saved" in its own memory and
// left the backlight at 0, with 80 in the file.
static void wake_bl(const char *why) {
    if (read_bl() != 0 || access("/run/reviveos/bl-user-off", F_OK) == 0) return;
    int v = bl_to_wake_with();
    if (v > 0) { write_bl(v); fprintf(stderr, "revive-kms-present: backlight was at the lowest (%s): back to %d\n", why, v); }
}
static void restore_lost_bl(void) {
    if (want_off()) return;
    wake_bl("a picture starts");
}

static void quick_sleep(drmEventContext *ev) {
    if (!black_fb) {
        // half the tile's size: the display engine refuses large stretch factors (64x64 -> 2560x2880: "out of range")
        bw = out[0].mode.hdisplay / 2; bh = out[0].mode.vdisplay / 2;
        struct drm_mode_create_dumb c = { .width = (uint32_t)bw, .height = (uint32_t)bh, .bpp = 32 };
        if (drmIoctl(fd, DRM_IOCTL_MODE_CREATE_DUMB, &c)) return;
        struct drm_mode_map_dumb m = { .handle = c.handle };
        if (!drmIoctl(fd, DRM_IOCTL_MODE_MAP_DUMB, &m)) {
            void *p = mmap(0, c.size, PROT_READ | PROT_WRITE, MAP_SHARED, fd, m.offset);
            if (p != MAP_FAILED) { memset(p, 0, c.size); munmap(p, c.size); }
        }
        uint32_t h[4] = { c.handle }, pi[4] = { c.pitch }, o[4] = { 0 };
        if (drmModeAddFB2(fd, bw, bh, DRM_FORMAT_XRGB8888, h, pi, o, &black_fb, 0)) { black_fb = 0; return; }
        black_handle = c.handle;
    }
    wait_flip(ev);
    drmModeAtomicReq *req = drmModeAtomicAlloc();
    for (int i = 0; i < nout; i++) {
        struct output *o = &out[i];
        add(req, o->plane, DRM_MODE_OBJECT_PLANE, "FB_ID", black_fb);
        add(req, o->plane, DRM_MODE_OBJECT_PLANE, "SRC_X", 0);
        add(req, o->plane, DRM_MODE_OBJECT_PLANE, "SRC_Y", 0);
        add(req, o->plane, DRM_MODE_OBJECT_PLANE, "SRC_W", (uint64_t)bw << 16);
        add(req, o->plane, DRM_MODE_OBJECT_PLANE, "SRC_H", (uint64_t)bh << 16);
    }
    int r = drmModeAtomicCommit(fd, req, 0, NULL);
    drmModeAtomicFree(req);
    if (r) { fprintf(stderr, "revive-kms-present: quick sleep failed (%s): panel off instead\n", strerror(-r)); screen_off(ev); return; }
    int cur = read_bl();
    if (cur > 0) { saved_bl = cur; save_bl_file(cur); }
    write_bl(0);
    quick_off = 1; quick_since = now_ms();
    modeset_done = 0;                      // the picture's source rectangles go back on at the next commit
    fprintf(stderr, "revive-kms-present: screen asleep (black, backlight lowest)\n");
}

static void quick_wake(void) {
    quick_off = 0;
    wake_bl("screen awake");
    if (shown >= 0) commit(shown);
    fprintf(stderr, "revive-kms-present: screen awake (quick)\n");
}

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

// Recording for walkthrough videos: while /run/reviveos/record.fifo exists (mkfifo) and something reads it, the Mac's
// H.264 stream goes there as it arrives (the reader timestamps it, e.g. ffmpeg -use_wallclock_as_timestamps 1).
// Never holds the picture up: non-blocking, and dropped when the reader is slow or gone.
static void record(const uint8_t *d, ssize_t n) {
    static int rfd = -1; static double tried = 0;
    if (rfd < 0) {
        if (now_ms() - tried < 1000) return;
        tried = now_ms();
        if (access("/run/reviveos/record.fifo", F_OK)) return;
        rfd = open("/run/reviveos/record.fifo", O_WRONLY | O_NONBLOCK | O_CLOEXEC);
        if (rfd < 0) return;
        fcntl(rfd, F_SETPIPE_SZ, 1 << 20);
        fprintf(stderr, "revive-kms-present: recording the stream\n");
    }
    if (write(rfd, d, (size_t)n) < 0 && errno != EAGAIN) { close(rfd); rfd = -1; }
}

// Taking the screen from the picture session (cage) without a black moment: cage is the DRM master. A switch to
// a console of our own (in graphics mode, so the text console never draws) makes logind pause cage's session, which
// leaves cage's last frame (Ready) on the panel and frees the screen. The first frame of ours replaces it without a
// mode set, and only then is cage stopped (stopping it first removed its frame: black, then a mode set).
// When this program ends, the console goes back to the session's (tty1), so Ready can come back.
static int seamless_logged = 0, took_vt = 0, vt_fd = -1, handed_over = 0;
#define OWN_VT 7
static void give_vt_back(void) {
    if (!took_vt || vt_fd < 0) return;
    ioctl(vt_fd, KDSETMODE, KD_TEXT);
    int t1 = open("/dev/tty1", O_WRONLY | O_NOCTTY | O_CLOEXEC);   // an empty console, never old text
    if (t1 >= 0) { if (write(t1, "\033c", 2) < 0) { /* ignore */ } close(t1); }
    ioctl(vt_fd, VT_ACTIVATE, 1);
    took_vt = 0;
}
static void on_term(int sig) { give_vt_back(); _exit(128 + sig); }
static void take_screen(void) {
    if (drmSetMaster(fd) == 0) return;                // nobody has the screen
    vt_fd = open("/dev/tty" "7", O_RDWR | O_CLOEXEC);
    if (vt_fd < 0) { fprintf(stderr, "revive-kms-present: no console of its own (%s)\n", strerror(errno)); return; }
    ioctl(vt_fd, KDSETMODE, KD_GRAPHICS);
    if (ioctl(vt_fd, VT_ACTIVATE, OWN_VT) == 0) {
        took_vt = 1;
        atexit(give_vt_back);
        struct sigaction st = { 0 };
        st.sa_handler = on_term;
        sigaction(SIGTERM, &st, NULL);
        sigaction(SIGINT, &st, NULL);
    }
    for (int i = 0; i < 40; i++) {                    // logind pauses the session's screen within moments
        if (drmSetMaster(fd) == 0) { fprintf(stderr, "revive-kms-present: screen taken over from the picture session\n"); return; }
        usleep(50000);
    }
    fprintf(stderr, "revive-kms-present: the screen is still busy after 2 s\n");
}
// After the first frame of ours is on the panel: the paused picture session can go.
static void session_handed_over(void) {
    if (!took_vt || handed_over) return;
    handed_over = 1;
    // paused, it doesn't answer SIGTERM (stop timed out after 2 s and counted as failed): SIGKILL, a normal end for it
    if (system("systemctl kill --signal=SIGKILL revive-display.service >/dev/null 2>&1; "
               "systemctl --no-block stop revive-display.service >/dev/null 2>&1") == -1) { /* ignore */ }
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
        add(req, o->plane, DRM_MODE_OBJECT_PLANE, "FB_ID", buf[b].fb);
    }
    flags = modeset_done ? (DRM_MODE_ATOMIC_NONBLOCK | DRM_MODE_PAGE_FLIP_EVENT) : DRM_MODE_ATOMIC_ALLOW_MODESET;
    int r;
    // The screen already runs this mode (Ready or the boot screen on it): just swap the picture in, no mode set.
    // A mode set re-syncs both halves of the 5K panel: about a second of black (iMac3, 2026-12-19). The kernel
    // refuses this when a mode set is really needed (another mode, the screen off): then the full one.
    if (!modeset_done && drmModeAtomicCommit(fd, req, 0, NULL) == 0) {
        r = 0;
        if (!seamless_logged) { fprintf(stderr, "revive-kms-present: picture swapped in without a mode set\n"); seamless_logged = 1; }
    } else r = drmModeAtomicCommit(fd, req, flags, NULL);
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
        session_handed_over();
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
static int capture_mode = 0;       // --v4l2: nobody to tell (stdin isn't the Mac's socket)
static void ack(int b) {
    if (capture_mode) return;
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

static enum AVPixelFormat pick_vaapi(AVCodecContext *c, const enum AVPixelFormat *fmts) {
    (void)c;
    for (const enum AVPixelFormat *f = fmts; *f != AV_PIX_FMT_NONE; f++) if (*f == AV_PIX_FMT_VAAPI) return *f;
    fprintf(stderr, "revive-kms-present: the graphics chip can't decode this stream: CPU\n");
    return fmts[0];
}

// ---- HDMI capture stick (--v4l2) ----

static int xioctl(int f, unsigned long req, void *arg) { int r; do r = ioctl(f, req, arg); while (r < 0 && errno == EINTR); return r; }

// Best mode of the stick: 50 Hz or more first, then the most pixels (up to 2560x1440: half the 5K panel, scaled up
// exactly 2x), then uncompressed over MJPEG (no decoding, no compression artefacts).
struct capmode { uint32_t fourcc, w, h, num, den; };
static int better(const struct capmode *a, const struct capmode *b) {
    double fa = a->num ? (double)a->den / a->num : 0, fb = b->num ? (double)b->den / b->num : 0;
    int ha = fa >= 49, hb = fb >= 49;
    if (ha != hb) return ha > hb;
    uint64_t pa = (uint64_t)a->w * a->h, pb = (uint64_t)b->w * b->h;
    if (pa != pb) return pa > pb;
    int ua = a->fourcc != V4L2_PIX_FMT_MJPEG, ub = b->fourcc != V4L2_PIX_FMT_MJPEG;
    if (ua != ub) return ua > ub;
    return fa > fb;
}
static int pick_mode(int vfd, struct capmode *best) {
    int found = 0;
    const uint32_t ok[] = { V4L2_PIX_FMT_NV12, V4L2_PIX_FMT_YUYV, V4L2_PIX_FMT_UYVY, V4L2_PIX_FMT_MJPEG };
    for (struct v4l2_fmtdesc fd_ = { .type = V4L2_BUF_TYPE_VIDEO_CAPTURE }; xioctl(vfd, VIDIOC_ENUM_FMT, &fd_) == 0; fd_.index++) {
        int usable = 0;
        for (unsigned k = 0; k < sizeof ok / sizeof ok[0]; k++) if (fd_.pixelformat == ok[k]) usable = 1;
        if (!usable) continue;
        for (struct v4l2_frmsizeenum fs = { .pixel_format = fd_.pixelformat }; xioctl(vfd, VIDIOC_ENUM_FRAMESIZES, &fs) == 0; fs.index++) {
            if (fs.type != V4L2_FRMSIZE_TYPE_DISCRETE) break;        // capture sticks list their sizes one by one
            uint32_t w = fs.discrete.width, h = fs.discrete.height;
            if (w > 2560 || h > 1440) continue;
            struct v4l2_frmivalenum fi = { .pixel_format = fd_.pixelformat, .width = w, .height = h };
            struct capmode m = { fd_.pixelformat, w, h, 1, 30 };
            int any = 0;
            for (; xioctl(vfd, VIDIOC_ENUM_FRAMEINTERVALS, &fi) == 0; fi.index++) {
                if (fi.type != V4L2_FRMIVAL_TYPE_DISCRETE) break;
                struct capmode c = { fd_.pixelformat, w, h, fi.discrete.numerator, fi.discrete.denominator };
                if (!any || better(&c, &m)) { m = c; any = 1; }
            }
            if (!found || better(&m, best)) { *best = m; found = 1; }
        }
    }
    return found;
}

static int run_capture(const char *dev) {
    capture_mode = 1;
    int vfd = open(dev, O_RDWR | O_NONBLOCK | O_CLOEXEC);
    if (vfd < 0) { fprintf(stderr, "revive-kms-present: can't open %s (%s)\n", dev, strerror(errno)); return 1; }
    struct capmode m = { 0 };
    struct v4l2_format f = { .type = V4L2_BUF_TYPE_VIDEO_CAPTURE };
    if (pick_mode(vfd, &m)) {
        f.fmt.pix.width = m.w; f.fmt.pix.height = m.h; f.fmt.pix.pixelformat = m.fourcc; f.fmt.pix.field = V4L2_FIELD_ANY;
        if (xioctl(vfd, VIDIOC_S_FMT, &f)) fprintf(stderr, "revive-kms-present: capture: can't set the format (%s)\n", strerror(errno));
        struct v4l2_streamparm sp = { .type = V4L2_BUF_TYPE_VIDEO_CAPTURE };
        sp.parm.capture.timeperframe.numerator = m.num; sp.parm.capture.timeperframe.denominator = m.den;
        xioctl(vfd, VIDIOC_S_PARM, &sp);
    }
    if (xioctl(vfd, VIDIOC_G_FMT, &f)) { fprintf(stderr, "revive-kms-present: capture: no format (%s)\n", strerror(errno)); return 1; }
    uint32_t fourcc = f.fmt.pix.pixelformat, W = f.fmt.pix.width, H = f.fmt.pix.height, bpl = f.fmt.pix.bytesperline;
    struct v4l2_streamparm gp = { .type = V4L2_BUF_TYPE_VIDEO_CAPTURE };
    double fps = 0;
    if (xioctl(vfd, VIDIOC_G_PARM, &gp) == 0 && gp.parm.capture.timeperframe.numerator)
        fps = (double)gp.parm.capture.timeperframe.denominator / gp.parm.capture.timeperframe.numerator;
    fprintf(stderr, "revive-kms-present: capture %s: %c%c%c%c %ux%u at %.0f Hz\n", dev,
            fourcc & 0xff, (fourcc >> 8) & 0xff, (fourcc >> 16) & 0xff, fourcc >> 24, W, H, fps);
    enum AVPixelFormat raw = fourcc == V4L2_PIX_FMT_NV12 ? AV_PIX_FMT_NV12 : fourcc == V4L2_PIX_FMT_YUYV ? AV_PIX_FMT_YUYV422 :
                             fourcc == V4L2_PIX_FMT_UYVY ? AV_PIX_FMT_UYVY422 : AV_PIX_FMT_NONE;
    if (fourcc != V4L2_PIX_FMT_MJPEG && raw == AV_PIX_FMT_NONE) { fprintf(stderr, "revive-kms-present: capture: unknown format\n"); return 1; }

    // MJPEG sticks: the CPU decodes (4 slice threads)
    AVCodecContext *jd = NULL;
    if (fourcc == V4L2_PIX_FMT_MJPEG) {
        const AVCodec *c = avcodec_find_decoder(AV_CODEC_ID_MJPEG);
        jd = avcodec_alloc_context3(c);
        jd->thread_count = 4; jd->thread_type = FF_THREAD_SLICE; jd->flags |= AV_CODEC_FLAG_LOW_DELAY;
        if (avcodec_open2(jd, c, NULL) < 0) die("MJPEG decoder");
    }

    // buffers from the stick (memory-mapped), all queued
    struct v4l2_requestbuffers rb = { .count = 4, .type = V4L2_BUF_TYPE_VIDEO_CAPTURE, .memory = V4L2_MEMORY_MMAP };
    if (xioctl(vfd, VIDIOC_REQBUFS, &rb) || rb.count < 2) die("capture buffers");
    void *vmap[8] = { 0 }; size_t vlen[8] = { 0 };
    for (uint32_t i = 0; i < rb.count && i < 8; i++) {
        struct v4l2_buffer b = { .type = V4L2_BUF_TYPE_VIDEO_CAPTURE, .memory = V4L2_MEMORY_MMAP, .index = i };
        if (xioctl(vfd, VIDIOC_QUERYBUF, &b)) die("capture buffer");
        vlen[i] = b.length;
        vmap[i] = mmap(NULL, b.length, PROT_READ | PROT_WRITE, MAP_SHARED, vfd, b.m.offset);
        if (vmap[i] == MAP_FAILED) die("capture mmap");
        if (xioctl(vfd, VIDIOC_QBUF, &b)) die("capture queue");
    }
    enum v4l2_buf_type type = V4L2_BUF_TYPE_VIDEO_CAPTURE;
    if (xioctl(vfd, VIDIOC_STREAMON, &type)) die("capture start");

    {   // as for a stream: real time, locked in memory
        struct sched_param sp = { .sched_priority = 20 };
        if (sched_setscheduler(0, SCHED_FIFO, &sp) == 0) fprintf(stderr, "revive-kms-present: real-time priority\n");
        mlockall(MCL_CURRENT | MCL_FUTURE);
    }
    // Colours: env REVIVE_CAPTURE_RANGE=full|limited and REVIVE_CAPTURE_MATRIX=709|601 override (for tests); otherwise
    // uncompressed HD sticks send BT.709 in video range (16-235), MJPEG (JFIF) is BT.601 full range.
    const char *er = getenv("REVIVE_CAPTURE_RANGE"), *em = getenv("REVIVE_CAPTURE_MATRIX");
    drmEventContext ev = { .version = 3, .page_flip_handler2 = on_flip };
    AVFrame *fr = av_frame_alloc();
    AVPacket *pkt = av_packet_alloc();
    struct SwsContext *sws = NULL;
    int sws_w = 0, sws_h = 0, sws_fmt = -1;
    unsigned long frames = 0;
    struct pollfd pfd[2] = { { .fd = vfd, .events = POLLIN }, { .fd = fd, .events = POLLIN } };
    for (;;) {
        int off = want_off();
        if (off && !is_off && !quick_off) quick_sleep(&ev);
        else if (off && quick_off && now_ms() - quick_since > 600000) { quick_off = 0; wake_bl("panel off after 10 minutes asleep"); screen_off(&ev); }
        else if (!off && quick_off) quick_wake();
        if (!off && is_off && shown >= 0 && buf[shown].map) { if (commit(shown) == 0) { is_off = 0; wake_bl("screen on"); fprintf(stderr, "revive-kms-present: screen on\n"); } }
        int pr = poll(pfd, 2, pending >= 0 ? 100 : 1000);
        if (pr < 0) { if (errno == EINTR) continue; die("poll"); }
        if (pfd[1].revents & POLLIN) drmHandleEvent(fd, &ev);
        if (pr == 0) { wait_flip(&ev); if (waiting >= 0) { int w = waiting; waiting = -1; commit(w); } continue; }
        if (pfd[0].revents & (POLLERR | POLLHUP)) { fprintf(stderr, "revive-kms-present: the capture stick is gone\n"); break; }
        if (!(pfd[0].revents & POLLIN)) continue;
        // the newest frame only: older ones still queued go straight back (lag never builds up)
        struct v4l2_buffer b = { .type = V4L2_BUF_TYPE_VIDEO_CAPTURE, .memory = V4L2_MEMORY_MMAP }, nb;
        if (xioctl(vfd, VIDIOC_DQBUF, &b)) {
            if (errno == EAGAIN) continue;
            fprintf(stderr, "revive-kms-present: capture: %s\n", strerror(errno)); break;
        }
        for (;;) {
            nb = (struct v4l2_buffer){ .type = V4L2_BUF_TYPE_VIDEO_CAPTURE, .memory = V4L2_MEMORY_MMAP };
            if (xioctl(vfd, VIDIOC_DQBUF, &nb)) break;
            xioctl(vfd, VIDIOC_QBUF, &b); n_replaced++;
            b = nb;
        }
        double d0 = now_ms();
        AVFrame *src = NULL;
        int full = 0, bt709 = H >= 720;
        if (jd) {
            av_packet_unref(pkt);
            pkt->data = vmap[b.index]; pkt->size = (int)b.bytesused;
            if (avcodec_send_packet(jd, pkt) == 0 && avcodec_receive_frame(jd, fr) == 0) {
                src = fr;
                full = fr->color_range == AVCOL_RANGE_JPEG || fr->format == AV_PIX_FMT_YUVJ420P || fr->format == AV_PIX_FMT_YUVJ422P ||
                       fr->format == AV_PIX_FMT_YUVJ444P || fr->color_range == AVCOL_RANGE_UNSPECIFIED;
                bt709 = fr->colorspace == AVCOL_SPC_BT709;
            }
        } else {
            av_frame_unref(fr);
            fr->format = raw; fr->width = (int)W; fr->height = (int)H;
            // swscale's fast code reads a little past the end of the picture. A stick buffer that ends right at a
            // page boundary (Cam Link 4K, NV12 3840x2160: exactly 12441600 bytes) then crashed it (segfault,
            // 2026-12-18): such frames are copied into a buffer with room to spare first (about 2 ms at 4K).
            size_t need = raw == AV_PIX_FMT_NV12 ? (size_t)bpl * H * 3 / 2 : (size_t)bpl * H;
            uint8_t *base = vmap[b.index];
            if (vlen[b.index] < need + 4096) {
                static uint8_t *pad; static size_t pad_len;
                if (pad_len < need) { av_free(pad); pad = av_malloc(need + 4096); pad_len = pad ? need : 0; }
                // never read past the stick's buffer: it can be smaller than the format says (2026-12-18, iMac2:
                // NV12 3840x2160 "at 60 Hz", the copy itself crashed); the missing rest stays black
                size_t have = vlen[b.index] < need ? vlen[b.index] : need;
                if (b.bytesused && b.bytesused < have) have = b.bytesused;
                if (pad) {
                    memcpy(pad, base, have);
                    if (have < need) memset(pad + have, 0, need - have);
                    memset(pad + need, 0, 4096);
                    base = pad;
                    static int told;
                    if (have < need && !told++) fprintf(stderr, "revive-kms-present: capture buffer %zu bytes, picture needs %zu: the rest stays black\n", have, need);
                }
            }
            fr->data[0] = base; fr->linesize[0] = (int)bpl;
            if (raw == AV_PIX_FMT_NV12) { fr->data[1] = base + (size_t)bpl * H; fr->linesize[1] = (int)bpl; }
            src = fr;
        }
        if (er) full = !strcmp(er, "full");
        if (em) bt709 = !strcmp(em, "709");
        if (!src) { xioctl(vfd, VIDIOC_QBUF, &b); continue; }
        timing(&t_dec, &m_dec, NULL, now_ms() - d0);
        if (!buf[0].map || buf[0].w != src->width || buf[0].h != src->height) {
            wait_flip(&ev);
            make_buffers(src->width, src->height);
            fprintf(stderr, "revive-kms-present: capture picture %dx%d, %s range, BT.%s\n", src->width, src->height,
                    full ? "full" : "video", bt709 ? "709" : "601");
        }
        if (!sws || sws_w != src->width || sws_h != src->height || sws_fmt != src->format) {
            sws_freeContext(sws);
            sws = sws_alloc_context();
            av_opt_set_int(sws, "srcw", src->width, 0); av_opt_set_int(sws, "srch", src->height, 0);
            av_opt_set_int(sws, "src_format", src->format, 0);
            av_opt_set_int(sws, "dstw", src->width, 0); av_opt_set_int(sws, "dsth", src->height, 0);
            av_opt_set_int(sws, "dst_format", AV_PIX_FMT_BGR0, 0);
            av_opt_set_int(sws, "sws_flags", SWS_BILINEAR | SWS_ACCURATE_RND, 0);   // smooth colour edges, no scaling here
            av_opt_set_int(sws, "threads", 4, 0);
            if (sws_init_context(sws, NULL, NULL) < 0) die("swscale");
            sws_w = src->width; sws_h = src->height; sws_fmt = src->format;
            const int *in = sws_getCoefficients(bt709 ? SWS_CS_ITU709 : SWS_CS_ITU601);
            sws_setColorspaceDetails(sws, in, full, sws_getCoefficients(SWS_CS_DEFAULT), 1, 0, 1 << 16, 1 << 16);
        }
        int k = free_buffer();
        buf[k].frame_no = (uint32_t)frames;
        uint8_t *dst[4] = { buf[k].map };
        int dst_stride[4] = { (int)buf[k].pitch };
        double c0 = now_ms();
        sws_scale(sws, (const uint8_t *const *)src->data, src->linesize, 0, src->height, dst, dst_stride);
        timing(&t_conv, &m_conv, &n_dec, now_ms() - c0);
        xioctl(vfd, VIDIOC_QBUF, &b);                 // the stick's buffer is free again
        if (jd) av_frame_unref(fr);
        if (is_off || quick_off) { shown = k; }
        else if (pending >= 0) { if (waiting >= 0) n_replaced++; waiting = k; }
        else if (commit(k)) { waiting = -1; }
        if (++frames == 1) fprintf(stderr, "revive-kms-present: first capture frame on screen\n");
        report();
    }
    xioctl(vfd, VIDIOC_STREAMOFF, &type);
    for (int i = 0; i < 8; i++) if (vmap[i]) munmap(vmap[i], vlen[i]);
    close(vfd);
    wait_flip(&ev);
    fprintf(stderr, "revive-kms-present: capture ended after %lu frames\n", frames);
    return 0;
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
    // --check: only says whether this program can work with the graphics driver (the old "radeon" can't), touches nothing
    if (argc > 1 && !strcmp(argv[1], "--check")) return 0;
    take_screen();
    find_outputs();
    if (!(argc > 1 && !strcmp(argv[1], "--blank"))) restore_lost_bl();   // a picture starts on an awake screen
    if (argc > 2 && !strcmp(argv[1], "--v4l2")) return run_capture(argv[2]);
    if (argc > 1 && !strcmp(argv[1], "--blank")) {          // hold the screen off until SIGUSR2 / SIGTERM
        while (!is_off) { screen_off(NULL); if (!is_off) usleep(200000); }
        // No Mac is connected (it sleeps, restarts or is off), so nobody else reads the iMac's keyboard: a key or a
        // click here wakes the screen and the Mac (revive-screen on sends the wake packet), like a Mac's own display.
        int kfd[32], nk = 0;
        for (int i = 0; i < 32 && nk < 32; i++) {
            char path[32]; snprintf(path, sizeof path, "/dev/input/event%d", i);
            int f = open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC);
            if (f >= 0) kfd[nk++] = f;
        }
        while (want_off()) {
            struct pollfd pk[32];
            for (int i = 0; i < nk; i++) { pk[i].fd = kfd[i]; pk[i].events = POLLIN; }
            if (poll(pk, nk, 200) <= 0) continue;
            for (int i = 0; i < nk; i++) {
                if (!pk[i].revents) continue;
                struct input_event ev[64];
                ssize_t got = read(kfd[i], ev, sizeof ev);
                for (ssize_t k = 0; got > 0 && k < got / (ssize_t)sizeof ev[0]; k++)
                    if (ev[k].type == EV_KEY && ev[k].value == 1 && ev[k].code != KEY_POWER) {
                        fprintf(stderr, "revive-kms-present: key pressed, waking the screen and the Mac\n");
                        if (system("/usr/lib/reviveos/revive-screen on >/dev/null 2>&1 &") == -1) { /* ignore */ }
                        usleep(1000000);
                        break;
                    }
            }
        }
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
    power_start();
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
    double last_data = 0;                         // when the Mac last sent something (stream)
    unsigned long frames = 0;
    struct pollfd pfd[2] = { { .fd = 0, .events = POLLIN }, { .fd = fd, .events = POLLIN } };

    for (;;) {
        int off = want_off();
        if (off && !is_off && !quick_off) quick_sleep(&ev);
        else if (off && quick_off && now_ms() - quick_since > 600000) { quick_off = 0; wake_bl("panel off after 10 minutes asleep"); screen_off(&ev); }
        else if (!off && quick_off) quick_wake();
        power_check();
        // on again: newest frame, full mode set (its buffer in the CPU's or the graphics chip's memory: checking only
        // the CPU's left the panel dark after "Sleep iMac Display" with chip decoding, 2026-12-17)
        if (!off && is_off && shown >= 0 && (buf[shown].map || buf[shown].gpu)) {
            if (commit(shown) == 0) { is_off = 0; wake_bl("screen on"); fprintf(stderr, "revive-kms-present: screen on\n"); }
        }
        int pr = poll(pfd, 2, (pending >= 0 || (off && !quick_off && !is_off)) ? 100 : quick_off ? 1000 : 500);
        if (pr < 0) { if (errno == EINTR) continue; die("poll"); }
        // A link that dies without a word (cable pulled, the network gone) keeps the socket open for many seconds:
        // the frozen last picture stayed on for 17 s before HDMI came (2026-12-18, iMac2). The Mac sends at least a
        // frame a second while the screen is awake, so 3 s of nothing means it's gone. Not while asleep (the Mac
        // may be asleep too and send nothing on purpose).
        if (!off && last_data > 0 && now_ms() - last_data > 3000) {
            fprintf(stderr, "revive-kms-present: nothing from the Mac for 3 s: the link is gone\n");
            break;
        }
        if (pr == 0) { wait_flip(&ev); if (waiting >= 0) { int w = waiting; waiting = -1; commit(w); } continue; }
        if (pfd[1].revents & POLLIN) drmHandleEvent(fd, &ev);
        if (!(pfd[0].revents & (POLLIN | POLLHUP))) continue;
        ssize_t n = read(0, in, sizeof in);
        if (n <= 0) break;                         // the Mac stopped sending
        last_data = now_ms();
        record(in, n);
        // acknowledge at once (stdin is the TCP socket): the Mac's network stack never holds a frame back waiting
        // for a delayed acknowledgement. Linux turns quick-ack off again by itself, so after every read.
        { int one = 1; setsockopt(0, IPPROTO_TCP, TCP_QUICKACK, &one, sizeof one); }
        uint8_t *data = in;
        while (n > 0) {
            int used = av_parser_parse2(parser, ctx, &pkt->data, &pkt->size, data, (int)n,
                                        AV_NOPTS_VALUE, AV_NOPTS_VALUE, 0);
            data += used; n -= used;
            if (!pkt->size) continue;
            power_picture();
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
                    if (!buf[0].gpu || buf[0].w != frame->width || buf[0].h != frame->height) {
                        wait_flip(&ev);
                        if (make_gpu_buffers(frame->width, frame->height)) { gpu_ok = 0; free_buffers(); }
                        else fprintf(stderr, "revive-kms-present: stream %dx%d\n", frame->width, frame->height);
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
                            if (is_off || quick_off) { shown = b; ack(b); }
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
                if (is_off || quick_off) { shown = b; ack(b); }     // screen off: keep decoding, show it when on again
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
