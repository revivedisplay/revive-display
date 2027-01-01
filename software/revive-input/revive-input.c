// revive-input: keyboards and mice plugged into the iMac (Revive Display), sent to the Mac that uses it as a display.
// The Revive Display app on the Mac types and clicks with them.
//
// Started by revive-input.socket (TCP 47830) for each Mac that connects; the TCP stream is stdin/stdout.
// While a Mac is connected the devices are grabbed (only the Mac gets them); they are released when it goes.
// Stream to the Mac: 8-byte records, big endian: u16 type, u16 code, s32 value (Linux input event types and
// codes: EV_KEY keys and buttons, EV_REL mouse movement and wheels, EV_SYN/SYN_REPORT ends one report).
// Devices plugged in later are picked up within 2 s.
// Wheels also come in 1/120 of a notch (REL_WHEEL_HI_RES, REL_HWHEEL_HI_RES), next to the whole notches older apps use.
// Record type 0x7e code 2, before the end of a report that moved or scrolled: when it happened, in microseconds
// (wraps): the network bunches reports up, and the app works out the hand's speed from this.
// The pointer on the iMac (2026-12-17): every mouse movement also goes straight to the picture program
// (revive-kms-present, datagrams on /run/reviveos/cursor.sock: "d dx dy seq"), which moves the graphics chip's
// hardware pointer at once, without waiting for the Mac's picture. The Mac sends back, as text lines on this
// connection, where its pointer really is ("pos x y seq w h": in points of the iMac's screen on the Mac, seq = the
// last of our movements it has applied), "hide" when it left the iMac's screen, and the pointer's shape
// ("shape w h hotx hoty <base64 BGRA>"); those go to the picture program as they are. Record type 0x7f code 1 tells
// the Mac that this iMac draws its own pointer.
#define _GNU_SOURCE
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <linux/input.h>
#include <poll.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <time.h>
#include <unistd.h>

#define MAXDEV 32
#define BITS_PER_LONG (sizeof(long) * 8)
#define NLONGS(x) (((x) + BITS_PER_LONG - 1) / BITS_PER_LONG)
#define TEST_BIT(bit, array) ((array[(bit) / BITS_PER_LONG] >> ((bit) % BITS_PER_LONG)) & 1)

struct dev { int fd; char path[300]; };
static struct dev devs[MAXDEV];
static int ndev;

// A keyboard (has letter keys) or a mouse (relative X movement + left button).
static int wanted(int fd) {
    unsigned long ev[NLONGS(EV_MAX + 1)] = {0}, keys[NLONGS(KEY_MAX + 1)] = {0}, rel[NLONGS(REL_MAX + 1)] = {0};
    if (ioctl(fd, EVIOCGBIT(0, sizeof ev), ev) < 0) return 0;
    if (TEST_BIT(EV_KEY, ev)) ioctl(fd, EVIOCGBIT(EV_KEY, sizeof keys), keys);
    if (TEST_BIT(EV_REL, ev)) ioctl(fd, EVIOCGBIT(EV_REL, sizeof rel), rel);
    int keyboard = TEST_BIT(EV_KEY, ev) && TEST_BIT(KEY_A, keys) && TEST_BIT(KEY_SPACE, keys);
    int mouse = TEST_BIT(EV_REL, ev) && TEST_BIT(REL_X, rel) && TEST_BIT(BTN_LEFT, keys);
    return keyboard || mouse;
}

static void scan(void) {
    DIR *d = opendir("/dev/input");
    if (!d) return;
    struct dirent *e;
    while ((e = readdir(d)) && ndev < MAXDEV) {
        if (strncmp(e->d_name, "event", 5)) continue;
        char path[300];
        snprintf(path, sizeof path, "/dev/input/%s", e->d_name);
        int known = 0;
        for (int i = 0; i < ndev; i++) if (!strcmp(devs[i].path, path)) known = 1;
        if (known) continue;
        int fd = open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC);
        if (fd < 0) continue;
        if (!wanted(fd)) { close(fd); continue; }
        char name[128] = "?";
        ioctl(fd, EVIOCGNAME(sizeof name), name);
        ioctl(fd, EVIOCGRAB, 1);           // only the Mac gets this device now
        int clk = CLOCK_MONOTONIC;
        ioctl(fd, EVIOCSCLOCKID, &clk);    // event times that never jump when the clock is set
        devs[ndev].fd = fd;
        snprintf(devs[ndev].path, sizeof devs[ndev].path, "%s", path);
        ndev++;
        fprintf(stderr, "revive-input: %s (%s)\n", name, path);
    }
    closedir(d);
}

static void drop(int i) {
    fprintf(stderr, "revive-input: %s gone\n", devs[i].path);
    close(devs[i].fd);
    devs[i] = devs[--ndev];
}

// Records are collected and leave together (one packet for all that a device had, not one per number: a 1000 Hz mouse
// made 3000 packets a second).
static uint8_t outbuf[8 * 160];
static size_t outlen;
static int flush_out(void) {
    size_t off = 0;
    while (off < outlen) {
        ssize_t w = write(1, outbuf + off, outlen - off);
        if (w < 0 && errno == EINTR) continue;
        if (w <= 0) return -1;
        off += (size_t)w;
    }
    outlen = 0;
    return 0;
}
static int send_event(uint16_t type, uint16_t code, int32_t value) {
    if (outlen + 8 > sizeof outbuf && flush_out()) return -1;
    uint8_t r[8] = { type >> 8, type, code >> 8, code, (uint32_t)value >> 24, (uint32_t)value >> 16,
                     (uint32_t)value >> 8, (uint32_t)value };
    memcpy(outbuf + outlen, r, 8);
    outlen += 8;
    return 0;
}

// to the picture program's pointer (if it is running: otherwise the datagrams are simply dropped)
static int cur = -1;
static struct sockaddr_un cur_to = { .sun_family = AF_UNIX, .sun_path = "/run/reviveos/cursor.sock" };
static void cursor_msg(const char *m, size_t n) {
    if (cur < 0) cur = socket(AF_UNIX, SOCK_DGRAM | SOCK_CLOEXEC | SOCK_NONBLOCK, 0);
    if (cur >= 0) sendto(cur, m, n, 0, (struct sockaddr *)&cur_to, sizeof cur_to);
}

int main(void) {
    signal(SIGPIPE, SIG_IGN);
    fprintf(stderr, "revive-input: Mac connected\n");
    // Not announced yet: on the 2015 iMac's display engine the hardware pointer needs an unscaled 5K picture, and
    // that made every frame take 0.5-1 s to reach the panel (2026-12-17). Next: the iMac draws the pointer into
    // the picture itself. Until then the Mac keeps the pointer in its picture.
    // send_event(0x7f, 1, 1);                         // this iMac draws its own pointer (see top)
    scan();
    static char line[300000];                          // lines from the Mac (a pointer shape is up to ~90 KB)
    size_t have = 0;
    int dx = 0, dy = 0, rel = 0;
    uint32_t seq = 0;
    for (;;) {
        struct pollfd p[MAXDEV + 1];
        p[0].fd = 0; p[0].events = POLLIN;             // the Mac closing the connection
        for (int i = 0; i < ndev; i++) { p[i + 1].fd = devs[i].fd; p[i + 1].events = POLLIN; }
        int n = poll(p, ndev + 1, 2000);
        if (n < 0) { if (errno == EINTR) continue; return 1; }
        if (n == 0) { scan(); continue; }
        if (p[0].revents) {
            ssize_t r = read(0, line + have, sizeof line - have - 1);
            if (r <= 0) break;                         // Mac gone: closing the devices releases them
            have += (size_t)r;
            char *start = line, *nl;
            while ((nl = memchr(start, '\n', have - (size_t)(start - line)))) {
                cursor_msg(start, (size_t)(nl - start));
                start = nl + 1;
            }
            have -= (size_t)(start - line);
            memmove(line, start, have);
            if (have == sizeof line - 1) have = 0;     // a line too long: dropped
        }
        for (int i = ndev - 1; i >= 0; i--) {
            if (!(p[i + 1].revents & (POLLIN | POLLHUP | POLLERR))) continue;
            struct input_event ev[64];
            ssize_t got = read(devs[i].fd, ev, sizeof ev);
            if (got < 0) { if (errno != EAGAIN) drop(i); continue; }
            for (size_t k = 0; k < (size_t)got / sizeof ev[0]; k++) {
                struct input_event *e = &ev[k];
                int keep = e->type == EV_KEY || e->type == EV_REL || (e->type == EV_SYN && e->code == SYN_REPORT);
                if (e->type == EV_REL) rel = 1;
                if (e->type == EV_SYN && e->code == SYN_REPORT && rel) {
                    rel = 0;
                    uint64_t us = (uint64_t)e->input_event_sec * 1000000u + (uint64_t)e->input_event_usec;
                    if (send_event(0x7e, 2, (int32_t)(uint32_t)us)) goto done;
                }
                // Mouse buttons are never repeated: some mice (Apple Optical USB Mouse) have EV_REP, and a repeated
                // button press broke every drag on the Mac.
                if (e->type == EV_KEY && e->value == 2 && e->code >= BTN_MOUSE && e->code < BTN_JOYSTICK) keep = 0;
                // A key on the iMac's keyboard wakes a sleeping iMac screen ("Sleep iMac Display"), like a Mac.
                if (e->type == EV_KEY && e->value == 1 && access("/run/reviveos/screen-off", F_OK) == 0)
                    if (system("/usr/lib/reviveos/revive-screen on >/dev/null 2>&1 &") == -1) { /* ignore */ }
                if (keep && send_event(e->type, e->code, e->value)) goto done;
                if (e->type == EV_REL && e->code == REL_X) dx += e->value;
                if (e->type == EV_REL && e->code == REL_Y) dy += e->value;
                if (e->type == EV_SYN && e->code == SYN_REPORT && (dx || dy)) {
                    char m[64];
                    int len = snprintf(m, sizeof m, "d %d %d %u", dx, dy, ++seq);
                    cursor_msg(m, (size_t)len);
                    dx = dy = 0;
                }
            }
            if (outlen && flush_out()) goto done;
        }
    }
done:
    cursor_msg("hide", 4);
    fprintf(stderr, "revive-input: Mac disconnected\n");
    return 0;
}
