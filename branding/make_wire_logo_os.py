"""Wolf OS logo: a wireframe wolf sitting on the WOLF OS wordmark, facing left. No apple.

Usage: python3 make_wire_logo_os.py out.svg
"""
import sys

# Sitting wolf, profile facing left. Base line y = 612; the SVG shifts it onto the wordmark cap height.
V = {
    # ears
    "Ent": (468, 150), "Enf": (452, 228), "Enb": (500, 222),
    "Eft": (512, 162), "Efa": (506, 226), "Efb": (530, 236),
    # head
    "St": (486, 236), "Sf": (430, 262), "Sb": (402, 284), "Nn": (364, 302),
    "Lf": (374, 322), "Jw": (404, 332), "Ch": (420, 338), "Ck": (462, 300),
    "Bh": (534, 278), "Th": (470, 362), "Nk": (560, 330),
    # body
    "Bt": (592, 382), "Bm": (642, 452), "Ht": (670, 500), "Hb": (692, 560), "Bb": (682, 612),
    "Cf": (452, 412), "Cl": (464, 480), "Sh": (520, 420), "El": (500, 500),
    "Hp": (592, 520), "Hf": (602, 580),
    # front legs, straight down
    "A1": (468, 480), "A2": (504, 500), "A3": (470, 600), "A4": (492, 600), "A5": (452, 612), "A6": (500, 612),
    "G1": (520, 500), "G2": (548, 506), "G3": (532, 600), "G4": (552, 600), "G5": (524, 612), "G6": (564, 612),
    # hind foot, folded forward on the ground
    "Fb": (650, 612), "Ff": (580, 612),
    # tail, bushy, lying on the ground behind and curling up
    "Tb1": (682, 580), "Tb2": (690, 612), "Tj": (708, 558), "Tm1": (738, 566), "Tm2": (750, 612),
    "Te1": (790, 546), "Te2": (802, 600), "Tf": (812, 522), "Tt": (832, 554),
}

TRIS = [
    # ears
    ("Enf", "Ent", "Enb"), ("Efa", "Eft", "Efb"),
    # head
    ("Sf", "Enf", "St"), ("Enf", "Enb", "St"), ("Enb", "Efb", "Bh"), ("Enb", "Bh", "St"),
    ("Sf", "St", "Ck"), ("St", "Bh", "Ck"),
    ("Sf", "Sb", "Ck"), ("Sb", "Nn", "Lf"), ("Sb", "Lf", "Jw"), ("Sb", "Jw", "Ck"),
    ("Ck", "Jw", "Ch"), ("Ck", "Ch", "Th"), ("Ck", "Th", "Bh"), ("Bh", "Th", "Nk"),
    # neck and body
    ("Th", "Cf", "Sh"), ("Th", "Sh", "Nk"), ("Nk", "Sh", "Bt"), ("Sh", "Bm", "Bt"),
    ("Cf", "Cl", "Sh"), ("Cl", "El", "Sh"), ("Sh", "El", "Hp"), ("Sh", "Hp", "Bm"),
    ("Bm", "Hp", "Ht"), ("Hp", "Hb", "Ht"), ("Hp", "Hf", "Hb"), ("Hf", "Bb", "Hb"),
    # front legs
    ("A1", "A2", "A3"), ("A2", "A4", "A3"), ("A3", "A4", "A6"), ("A3", "A6", "A5"),
    ("G1", "G2", "G3"), ("G2", "G4", "G3"), ("G3", "G4", "G6"), ("G3", "G6", "G5"),
    # hind foot
    ("Hf", "Fb", "Ff"), ("Hf", "Bb", "Fb"),
    # tail
    ("Tb1", "Tj", "Tm1"), ("Tb1", "Tm1", "Tb2"), ("Tm1", "Tm2", "Tb2"), ("Tm1", "Te1", "Tm2"),
    ("Te1", "Te2", "Tm2"), ("Te1", "Tt", "Te2"), ("Te1", "Tf", "Tt"),
]

FONT = "Helvetica Neue, Helvetica, Arial, sans-serif"


def edges():
    seen = set()
    for a, b, c in TRIS:
        for p, q in ((a, b), (b, c), (c, a)):
            key = tuple(sorted((p, q)))
            if key not in seen:
                seen.add(key)
                yield key


def main(out):
    lines = "\n".join(
        f'      <line x1="{V[p][0]}" y1="{V[p][1]}" x2="{V[q][0]}" y2="{V[q][1]}"/>' for p, q in edges())
    used = sorted({n for t in TRIS for n in t})
    dots = "\n".join(f'      <circle cx="{V[n][0]}" cy="{V[n][1]}" r="2.6"/>' for n in used)
    word = f'font-family="{FONT}" font-weight="700" font-size="120" letter-spacing="16" text-anchor="middle"'
    svg = f'''<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 1000 1000" width="1000" height="1000" role="img" aria-label="Wolf OS: a wireframe wolf sitting on the Wolf OS wordmark">
  <defs>
    <filter id="glow" x="-50%" y="-50%" width="200%" height="200%"><feGaussianBlur stdDeviation="4"/></filter>
    <filter id="eyeglow" x="-200%" y="-200%" width="500%" height="500%"><feGaussianBlur stdDeviation="7"/></filter>
  </defs>
  <rect width="1000" height="1000" fill="#000000"/>
  <!-- wolf: glowing wire mesh, sitting on top of the wordmark -->
  <g transform="translate(-70 62)">
  <g stroke-linecap="round">
    <g stroke="#6e00ff" stroke-width="7" opacity="0.55" filter="url(#glow)">
{lines}
    </g>
    <g stroke="#e8e6f4" stroke-width="2">
{lines}
    </g>
    <g fill="#ffffff">
{dots}
    </g>
  </g>
  <!-- mouth, nose, eye (profile, facing left) -->
  <g fill="none" stroke="#e8e6f4" stroke-width="2" stroke-linejoin="round" stroke-linecap="round">
    <path d="M374,322 L396,327 L408,321"/>
  </g>
  <path fill="#e8e6f4" d="M362,298 L378,302 L366,312 Z"/>
  <path fill="#6e00ff" filter="url(#eyeglow)" d="M420,262 L450,258 L446,274 L424,276 Z"/>
  <path fill="#efe6ff" d="M423,264 L447,260 L443,272 L426,274 Z"/>
  </g>
  <!-- wordmark: wire outline; cap height (y ~674) is the wolf's base line -->
  <text x="500" y="760" {word} fill="none" stroke="#6e00ff" stroke-width="7" opacity="0.6" filter="url(#glow)">WOLF OS</text>
  <text x="500" y="760" {word} fill="none" stroke="#e8e6f4" stroke-width="2">WOLF OS</text>
</svg>
'''
    with open(out, "w") as f:
        f.write(svg)


if __name__ == "__main__":
    main(sys.argv[1])
