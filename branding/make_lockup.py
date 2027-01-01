"""Wolf OS lockup: wireframe wolf head (front view) + wireframe "OS". Also writes the head alone as an icon.

Usage: python3 make_lockup.py <icon.svg>  (the lockup SVG is now maintained in Illustrator)
"""
import sys

V = {
    "E1t": (438, 138), "E1a": (425, 216), "E1b": (480, 200),
    "E2t": (562, 138), "E2a": (520, 200), "E2b": (575, 216),
    "F0": (500, 188), "F1": (430, 215), "F2": (570, 215),
    "C1": (416, 265), "C2": (584, 265),
    "M1": (452, 262), "M2": (548, 262), "M0": (500, 258),
    "J1": (440, 305), "J2": (560, 305),
    "K1": (466, 330), "K2": (534, 330),
    "NO": (500, 320), "N": (500, 352),
}

TRIS = [
    ("E1a", "E1t", "E1b"), ("E2a", "E2t", "E2b"),
    ("F1", "F0", "M0"), ("F1", "M0", "M1"), ("F0", "F2", "M0"), ("M0", "F2", "M2"),
    ("E1b", "F0", "F1"), ("E2a", "F2", "F0"),
    ("C1", "F1", "M1"), ("C1", "M1", "J1"), ("J1", "M1", "K1"),
    ("C2", "F2", "M2"), ("C2", "M2", "J2"), ("J2", "M2", "K2"),
    ("M1", "M0", "NO"), ("M0", "M2", "NO"), ("M1", "NO", "K1"), ("M2", "NO", "K2"),
    ("K1", "NO", "N"), ("NO", "K2", "N"),
]

FONT = "Helvetica Neue, Helvetica, Arial, sans-serif"
DEFS = '''  <defs>
    <filter id="glow" x="-50%" y="-50%" width="200%" height="200%"><feGaussianBlur stdDeviation="4"/></filter>
    <filter id="eyeglow" x="-200%" y="-200%" width="500%" height="500%"><feGaussianBlur stdDeviation="6"/></filter>
  </defs>'''


def edges():
    seen = set()
    for a, b, c in TRIS:
        for p, q in ((a, b), (b, c), (c, a)):
            key = tuple(sorted((p, q)))
            if key not in seen:
                seen.add(key)
                yield key


def head(scale, tx, ty):
    """The head as SVG, placed by x' = scale*x + tx, y' = scale*y + ty (stroke widths stay constant)."""
    def P(n):
        x, y = V[n]
        return round(scale * x + tx, 1), round(scale * y + ty, 1)

    def pts(coords):
        return " ".join(f"{round(scale * x + tx, 1)},{round(scale * y + ty, 1)}" for x, y in coords)

    lines = "\n".join(
        f'      <line x1="{P(p)[0]}" y1="{P(p)[1]}" x2="{P(q)[0]}" y2="{P(q)[1]}"/>' for p, q in edges())
    dots = "\n".join(f'      <circle cx="{P(n)[0]}" cy="{P(n)[1]}" r="3"/>' for n in sorted(V))
    grin = pts([(470, 336), (500, 342), (530, 336)])
    fang1 = pts([(480, 338), (483, 347), (486, 339)])
    fang2 = pts([(514, 339), (517, 347), (520, 338)])
    nose = pts([(488, 316), (512, 316), (500, 330)])
    eye1 = pts([(455, 252), (485, 247), (480, 265), (460, 267)])
    eye2 = pts([(515, 247), (545, 252), (540, 267), (520, 265)])
    eye1i = pts([(458, 254), (482, 250), (478, 262), (462, 264)])
    eye2i = pts([(518, 250), (542, 254), (538, 264), (522, 262)])
    return f'''  <g stroke-linecap="round">
    <g stroke="#6e00ff" stroke-width="7" opacity="0.55" filter="url(#glow)">
{lines}
    </g>
    <g stroke="#e8e6f4" stroke-width="2.2">
{lines}
    </g>
    <g fill="#ffffff">
{dots}
    </g>
  </g>
  <polygon fill="#e8e6f4" points="{nose}"/>
  <polygon fill="#6e00ff" filter="url(#eyeglow)" points="{eye1}"/>
  <polygon fill="#6e00ff" filter="url(#eyeglow)" points="{eye2}"/>
  <polygon fill="#efe6ff" points="{eye1i}"/>
  <polygon fill="#efe6ff" points="{eye2i}"/>'''


def lockup():
    # Head: ear tips at y 110, grin bottom on the letters' baseline (y 430).
    s = 1.4
    tx, ty = 180 - s * 416, 110 - s * 138
    word = f'font-family="{FONT}" font-weight="700" font-size="380" letter-spacing="20"'
    return f'''<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 1200 520" width="1200" height="520" role="img" aria-label="Wolf OS">
{DEFS}
  <rect width="1200" height="520" fill="#000000"/>
{head(s, tx, ty)}
  <text x="455" y="430" {word} fill="none" stroke="#6e00ff" stroke-width="9" opacity="0.6" filter="url(#glow)">OS</text>
  <text x="455" y="430" {word} fill="none" stroke="#e8e6f4" stroke-width="2.6">OS</text>
</svg>
'''


def icon():
    # Head alone, centred in a 512 square.
    s = 1.6
    tx = 256 - s * 500
    ty = 256 - s * 252
    return f'''<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 512 512" width="512" height="512" role="img" aria-label="Wolf OS">
{DEFS}
  <rect width="512" height="512" rx="96" fill="#000000"/>
{head(s, tx, ty)}
</svg>
'''


if __name__ == "__main__":
    # wolf-os-lockup.svg is now edited by hand in Illustrator (bigger head, no mouth): it is the master.
    # This script only writes the icon unless --lockup <file> is given, and never to wolf-os-lockup.svg.
    args = sys.argv[1:]
    if len(args) == 1:
        with open(args[0], "w") as f:
            f.write(icon())
    elif len(args) == 3 and args[0] == "--lockup" and not args[1].endswith("wolf-os-lockup.svg"):
        with open(args[1], "w") as f:
            f.write(lockup())
        with open(args[2], "w") as f:
            f.write(icon())
    else:
        sys.exit("usage: make_lockup.py <icon.svg>   |   make_lockup.py --lockup <draft-lockup.svg> <icon.svg>")
