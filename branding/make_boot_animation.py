"""Wolf OS boot animation preview.

  1. The wolf head fades in; its eyes blink awake and light up.
  2. A laser traces "O" (outer ring, inner ring) and then "S", leaving the glowing line behind
     (the same draw-on idea as the Electronic Beats logo: outlines drawn as lines).
  3. "OS" settles into the logo and flashes brighter for about a second.
  4. Everything fades out and the system screen comes in.

Built from the master lockup (wolf-os-lockup.svg, edited in Illustrator). The same layers and timeline feed the
Plymouth boot theme on Wolf OS.

Usage: python3 make_boot_animation.py <out.mp4>      (needs rsvg-convert, ffmpeg, Pillow)
"""
import math
import os
import random
import re
import shutil
import subprocess
import sys

from PIL import Image, ImageDraw, ImageFilter, ImageFont

HERE = os.path.dirname(os.path.abspath(__file__))
MASTER = os.path.join(HERE, "wolf-os-lockup.svg")
W, H, FPS = 1920, 1080, 30
LOGO_W = 1600                       # the 1200 x 520 lockup is drawn 1600 px wide, centred
SCALE = LOGO_W / 1200.0
X0, Y0 = (W - LOGO_W) / 2, (H - 520 * SCALE) / 2
OS_ORIGIN = (455, 430)              # the OS paths' transform in the master SVG
SS = 2                              # supersampling for the hand-drawn laser layer
FONT = "/System/Library/Fonts/HelveticaNeue.ttc"
PURPLE = (110, 0, 255)
LINE = (232, 230, 244)

# ---------------------------------------------------------------- timeline (seconds)
# Timeline (s): squeezed on 2026-12-12 so the whole logo (wolf, O, S, flash) is drawn within ~2.7 s;
# Wolf OS boots to the Ready screen in about 3–4 s, before the old 4.6 s timeline finished.
HEAD_IN = (0.0, 0.3)
BLINKS = (0.45, 0.65)
EYES_ON = 0.8
TRACE = (0.95, 2.1)                  # the laser draws O outer, O inner, S inside this window
SETTLE = (2.1, 2.25)                 # traced line -> exact logo styling
OS_FLASH = (2.25, 0.1, 0.4, 0.1)   # start, ramp up, hold, ramp down: about 0.6 s brighter
FADE_OUT = (3.0, 3.4)
SYSTEM_IN = (3.4, 3.8)
DURATION = 4.2

# 15 % faster overall (Mike, 2026-12-12: "needs to flow more and speed up 15%").
SPEED = 1.15
def _faster(v):
    return tuple(x / SPEED for x in v) if isinstance(v, tuple) else v / SPEED
HEAD_IN, BLINKS, EYES_ON, TRACE, SETTLE = map(_faster, (HEAD_IN, BLINKS, EYES_ON, TRACE, SETTLE))
OS_FLASH, FADE_OUT, SYSTEM_IN, DURATION = map(_faster, (OS_FLASH, FADE_OUT, SYSTEM_IN, DURATION))


# ---------------------------------------------------------------- layers from the master SVG
def split_layers(svg):
    header = svg[: svg.index("</defs>")]
    header_end = "  </defs>\n"
    m = re.search(r'\s*<g class="st0">.*?<polygon class="st7"[^>]*/>\s*<polygon class="st7"[^>]*/>', svg, re.S)
    eyes = m.group(0)
    os_paths = re.findall(r'<path class="st[23]" transform="translate\(455 430\)" d="[^"]*"/>', svg)
    assert len(os_paths) == 2
    head = svg.replace(eyes, "")
    for p in os_paths:
        head = head.replace(p, "")
    head = head.replace('<rect width="1200" height="520"/>', "")
    bright_defs = ('    <filter id="glowBright" x="-50%" y="-50%" width="200%" height="200%">'
                   '<feGaussianBlur stdDeviation="9"/></filter>\n')
    os_bright = [
        os_paths[0].replace('class="st3"', 'fill="none" stroke="#9b4dff" stroke-width="18" filter="url(#glowBright)"'),
        os_paths[1].replace('class="st2"', 'fill="none" stroke="#ffffff" stroke-width="4.5"'),
    ]
    os_d = re.search(r' d="([^"]*)"', os_paths[1]).group(1)
    texts = {
        "head": head,
        "eyes": header + header_end + eyes + "\n</svg>\n",
        "os": header + header_end + "\n".join(os_paths) + "\n</svg>\n",
        "os_bright": header + bright_defs + header_end + "\n".join(os_bright) + "\n</svg>\n",
    }
    return texts, os_d


def render_layers(tmp):
    texts, os_d = split_layers(open(MASTER).read())
    layers = {}
    for name, text in texts.items():
        src, png = os.path.join(tmp, name + ".svg"), os.path.join(tmp, name + ".png")
        open(src, "w").write(text)
        subprocess.run(["rsvg-convert", "-w", str(LOGO_W), src, "-o", png], check=True)
        img = Image.open(png).convert("RGBA")
        canvas = Image.new("RGBA", (W, H), (0, 0, 0, 0))
        # Plain copy: pasting with the layer as its own mask would square its alpha and kill the glow.
        canvas.paste(img, (int(X0), int(Y0)))
        layers[name] = canvas
    layers["eyes_flare"] = layers["eyes"].filter(ImageFilter.GaussianBlur(14))
    return layers, os_d


# ---------------------------------------------------------------- the OS outlines as polylines
def flatten(d):
    """SVG path (absolute M, L, H, V, Q, Z) -> list of contours, each a list of (x, y) screen pixels."""
    toks = re.findall(r"[MLHVQZ]|-?\d*\.?\d+(?:e-?\d+)?", d)
    contours, cur, i = [], [], 0
    pos = start = (0.0, 0.0)

    def num():
        nonlocal i
        i += 1
        return float(toks[i - 1])

    def screen(p):
        return ((OS_ORIGIN[0] + p[0]) * SCALE + X0, (OS_ORIGIN[1] + p[1]) * SCALE + Y0)

    cmd = None
    while i < len(toks):
        if re.match(r"[MLHVQZ]", toks[i]):
            cmd = toks[i]
            i += 1
        if cmd == "M":
            if cur:
                contours.append(cur)
            pos = start = (num(), num())
            cur = [screen(pos)]
            cmd = "L"  # numbers after a moveto are linetos
        elif cmd == "L":
            pos = (num(), num())
            cur.append(screen(pos))
        elif cmd == "H":
            pos = (num(), pos[1])
            cur.append(screen(pos))
        elif cmd == "V":
            pos = (pos[0], num())
            cur.append(screen(pos))
        elif cmd == "Q":
            c, p = (num(), num()), (num(), num())
            for k in range(1, 9):
                u = k / 8
                cur.append(screen(((1 - u) ** 2 * pos[0] + 2 * (1 - u) * u * c[0] + u * u * p[0],
                                   (1 - u) ** 2 * pos[1] + 2 * (1 - u) * u * c[1] + u * u * p[1])))
            pos = p
        elif cmd == "Z":
            cur.append(screen(start))
            pos = start
            cmd = None
    if cur:
        contours.append(cur)
    return contours


def length(poly):
    return sum(math.dist(poly[k], poly[k + 1]) for k in range(len(poly) - 1))


def order_contours(contours):
    """O outer ring, O inner ring, then S. The S reaches furthest right; the outer ring has the biggest box."""
    def box(c):
        xs, ys = [p[0] for p in c], [p[1] for p in c]
        return min(xs), min(ys), max(xs), max(ys)
    s = max(contours, key=lambda c: box(c)[2])
    o = [c for c in contours if c is not s]
    o.sort(key=lambda c: -(box(c)[2] - box(c)[0]) * (box(c)[3] - box(c)[1]))
    return o + [s]


def partial(poly, frac):
    """The first `frac` of a polyline, and the point where it ends (the laser head)."""
    target, acc = length(poly) * frac, 0.0
    out = [poly[0]]
    for k in range(len(poly) - 1):
        seg = math.dist(poly[k], poly[k + 1])
        if acc + seg >= target:
            u = (target - acc) / seg if seg else 0.0
            head = (poly[k][0] + (poly[k + 1][0] - poly[k][0]) * u, poly[k][1] + (poly[k + 1][1] - poly[k][1]) * u)
            out.append(head)
            return out, head
        out.append(poly[k + 1])
        acc += seg
    return out, poly[-1]


# ---------------------------------------------------------------- easing
def ramp(t, t0, t1):
    if t <= t0:
        return 0.0
    if t >= t1:
        return 1.0
    x = (t - t0) / (t1 - t0)
    return x * x * (3 - 2 * x)


def pulse(t, t0, t_in, t_hold, t_out):
    return ramp(t, t0, t0 + t_in) * (1 - ramp(t, t0 + t_in + t_hold, t0 + t_in + t_hold + t_out))


def with_alpha(img, a):
    if a >= 0.999:
        return img
    r, g, b, alpha = img.split()
    return Image.merge("RGBA", (r, g, b, alpha.point(lambda v: int(v * a))))


# ---------------------------------------------------------------- the laser
class Laser:
    def __init__(self, contours):
        self.contours = contours
        lens = [length(c) for c in contours]
        gap = 0.08  # short pause between contours
        span = (TRACE[1] - TRACE[0]) - gap * (len(contours) - 1)
        t, self.windows = TRACE[0], []
        for L in lens:  # constant laser speed: each contour gets time by its length
            d = span * L / sum(lens)
            self.windows.append((t, t + d))
            t += d + gap
        self.rng = random.Random(7)
        self.sparks = []  # [x, y, vx, vy, born]

    def draw(self, t, dt):
        """(line layer, glow layer) as W x H RGBA images, or None before the trace starts."""
        if t < TRACE[0]:
            return None
        lines = Image.new("RGBA", (W * SS, H * SS), (0, 0, 0, 0))
        glow = Image.new("RGBA", (W * SS, H * SS), (0, 0, 0, 0))
        dl, dg = ImageDraw.Draw(lines), ImageDraw.Draw(glow)
        head = None
        for contour, (a, b) in zip(self.contours, self.windows):
            p = min(1.0, max(0.0, (t - a) / (b - a)))
            if p <= 0:
                continue
            pts, h = partial(contour, p)
            pts = [(x * SS, y * SS) for x, y in pts]
            dg.line(pts, fill=PURPLE + (255,), width=9 * SS, joint="curve")
            dl.line(pts, fill=LINE + (255,), width=int(2.6 * SS), joint="curve")
            if p < 1:
                head = h

        if head is not None:  # new sparks at the laser head
            for _ in range(3):
                ang, sp = self.rng.uniform(0, 2 * math.pi), self.rng.uniform(80, 260)
                self.sparks.append([head[0], head[1], math.cos(ang) * sp, math.sin(ang) * sp, t])
        alive = []
        for s in self.sparks:
            age = t - s[4]
            if age > 0.35:
                continue
            s[0] += s[2] * dt
            s[1] += s[3] * dt
            s[3] += 300 * dt  # a little gravity
            r = 2.2 * SS
            dl.ellipse([s[0] * SS - r, s[1] * SS - r, s[0] * SS + r, s[1] * SS + r],
                       fill=(255, 235, 255, int(255 * (1 - age / 0.35))))
            alive.append(s)
        self.sparks = alive

        if head is not None:  # white-hot point with a purple bloom
            hx, hy = head[0] * SS, head[1] * SS
            for rad, col in ((34, PURPLE + (200,)), (18, (190, 140, 255, 230))):
                dg.ellipse([hx - rad * SS, hy - rad * SS, hx + rad * SS, hy + rad * SS], fill=col)
            r = 6 * SS
            dl.ellipse([hx - r, hy - r, hx + r, hy + r], fill=(255, 255, 255, 255))
        lines = lines.resize((W, H), Image.LANCZOS)
        glow = glow.resize((W, H), Image.LANCZOS).filter(ImageFilter.GaussianBlur(6))
        return lines, with_alpha(glow, 0.6)


# ---------------------------------------------------------------- frames
def system_screen(w=W, h=H):
    """The "Ready" screen (placeholder until the receiver draws its own). Laid out on 1920 x 1080, scaled."""
    k = h / 1080.0
    img = Image.new("RGBA", (w, h), (0, 0, 0, 255))
    d = ImageDraw.Draw(img)
    big = ImageFont.truetype(FONT, int(64 * k), index=1)
    small = ImageFont.truetype(FONT, int(30 * k), index=0)
    for text, font, y, fill in (
        ("Ready", big, 470, (242, 242, 248)),
        ("Connect HDMI, or AirPlay to “iMac (Wolf OS)”", small, 570, (150, 150, 166)),
    ):
        d.text(((w - d.textlength(text, font=font)) / 2, y * k), text, font=font, fill=fill)
    return img


def frame(layers, laser, sys_img, t, dt=1.0 / FPS):
    head = ramp(t, *HEAD_IN) * (1 - ramp(t, *FADE_OUT))
    eyes = max(pulse(t, BLINKS[0], 0.04, 0.06, 0.06), pulse(t, BLINKS[1], 0.04, 0.06, 0.06),
               ramp(t, EYES_ON, EYES_ON + 0.06))
    flare = pulse(t, EYES_ON, 0.08, 0.15, 0.45)
    settle = ramp(t, *SETTLE)
    os_bright = pulse(t, *OS_FLASH)
    fade = 1 - ramp(t, *FADE_OUT)

    out = Image.new("RGBA", (W, H), (0, 0, 0, 255))
    out.alpha_composite(with_alpha(layers["head"], head))
    if eyes > 0:
        out.alpha_composite(with_alpha(layers["eyes"], head * eyes))
    if flare > 0:
        for _ in range(2):
            out.alpha_composite(with_alpha(layers["eyes_flare"], head * flare))

    traced = laser.draw(t, dt)
    if traced is not None and settle < 1:
        lines, glow = traced
        out.alpha_composite(with_alpha(glow, (1 - settle) * fade))
        out.alpha_composite(with_alpha(lines, (1 - settle) * fade))
    if settle > 0:
        out.alpha_composite(with_alpha(layers["os"], settle * fade * (1 - os_bright)))
        if os_bright > 0:
            out.alpha_composite(with_alpha(layers["os_bright"], settle * fade * os_bright))

    system = ramp(t, *SYSTEM_IN)
    if system > 0:
        out = Image.blend(out, sys_img, system)
    return out.convert("RGB")


def main(out_mp4):
    tmp = os.path.join(HERE, "..", "_tmp", "boot-frames")  # project temp folder, removed afterwards
    os.makedirs(tmp, exist_ok=True)
    try:
        layers, os_d = render_layers(tmp)
        laser = Laser(order_contours(flatten(os_d)))
        sys_img = system_screen()
        for i in range(int(DURATION * FPS)):
            frame(layers, laser, sys_img, i / FPS).save(os.path.join(tmp, f"f{i:04d}.png"))
        subprocess.run(["ffmpeg", "-y", "-loglevel", "error", "-framerate", str(FPS),
                        "-i", os.path.join(tmp, "f%04d.png"), "-c:v", "libx264", "-pix_fmt", "yuv420p",
                        "-crf", "16", "-movflags", "+faststart", out_mp4], check=True)
    finally:
        shutil.rmtree(tmp)


def export_plymouth(out_dir, fps=25):   # 25 fps: exactly every 2nd of Plymouth's 50 refreshes/s (15 judders)
    """Boot-screen frames for the Plymouth theme: the logo area only, on black, from 0 s until the fade-out.

    The last frame (logo lit after the flash) stays on screen until the system is up."""
    os.makedirs(out_dir, exist_ok=True)
    tmp = os.path.join(HERE, "..", "_tmp", "boot-layers")
    os.makedirs(tmp, exist_ok=True)
    try:
        layers, os_d = render_layers(tmp)
    finally:
        shutil.rmtree(tmp)
    laser = Laser(order_contours(flatten(os_d)))
    crop = (int(X0), int(Y0) - 20, int(X0) + LOGO_W, int(Y0 + 520 * SCALE) + 20)
    count = int(FADE_OUT[0] * fps)
    for i in range(count):
        img = frame(layers, laser, None, i / fps, dt=1.0 / fps).crop(crop)
        # Solid on black (no transparency): Plymouth then copies each frame instead of blending every
        # pixel with the background, which made the animation stutter at 5K.
        if img.mode != "RGB":
            solid = Image.new("RGB", img.size, (0, 0, 0))
            solid.paste(img, mask=img.split()[-1] if img.mode in ("RGBA", "LA") else None)
            img = solid
        img.save(os.path.join(out_dir, f"frame-{i:03d}.png"), optimize=True)
    return count


if __name__ == "__main__":
    if len(sys.argv) == 3 and sys.argv[1] == "--plymouth":
        print(export_plymouth(sys.argv[2]))
    elif len(sys.argv) == 3 and sys.argv[1] == "--ready":
        system_screen(2560, 1440).convert("RGB").save(sys.argv[2], optimize=True)
    elif len(sys.argv) == 2:
        main(sys.argv[1])
    else:
        sys.exit("usage: make_boot_animation.py <out.mp4> | --plymouth <dir> | --ready <out.png>")
