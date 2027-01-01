#!/usr/bin/env python3
"""YouTube channel banner, in the look of the Buy Me a Coffee cover (make_bmc_cover.py): black, faint grid, purple
#6e00ff, the wire monitor icon and bold Helvetica. 2560 x 1440 (YouTube's size). YouTube crops it differently on TV,
desktop and phone: everything that matters sits in the 1546 x 423 middle that every device shows.
Writes youtube-banner.svg and youtube-banner.png. Run: python3 make_youtube_banner.py"""
import pathlib, subprocess

HERE = pathlib.Path(__file__).parent
W, H = 2560, 1440
SAFE_W, SAFE_H = 1546, 423

icon = (HERE / "boot-menu" / "display-icon-plain.svg").read_text()
inner = icon[icon.index(">", icon.index("<svg")) + 1:icon.rindex("</svg>")]

ICON = 400
GAP = 40
TEXT_W = 1080
x0 = (W - (ICON + GAP + TEXT_W)) // 2
iy = (H - ICON) // 2
tx = x0 + ICON + GAP
cy = H / 2

svg = f"""<svg xmlns="http://www.w3.org/2000/svg" width="{W}" height="{H}" viewBox="0 0 {W} {H}">
  <rect width="{W}" height="{H}" fill="#000"/>
  <g stroke="#ffffff" stroke-opacity="0.07" stroke-width="2">
    {''.join(f'<line x1="{x}" y1="0" x2="{x}" y2="{H}"/>' for x in range(80, W + 1, 200))}
    {''.join(f'<line x1="0" y1="{y}" x2="{W}" y2="{y}"/>' for y in range(20, H + 1, 200))}
  </g>
  <svg x="{x0}" y="{iy}" width="{ICON}" height="{ICON}" viewBox="0 0 1024 1024">{inner}</svg>
  <g font-family="Helvetica Neue, Helvetica, Arial, sans-serif">
    <text x="{tx}" y="{cy - 20}" font-size="124" font-weight="800" fill="#f2f2f8" letter-spacing="-4">Revive Display</text>
    <text x="{tx}" y="{cy + 58}" font-size="46" font-weight="700" fill="#f2f2f8" letter-spacing="-1.1">Your old iMac. <tspan fill="#6e00ff">A new display for your Mac or PC.</tspan></text>
    <text x="{tx}" y="{cy + 130}" font-size="34" fill="#9a9aaa">Free, with the full source code · revivedisplay.com</text>
  </g>
</svg>
"""
(HERE / "youtube-banner.svg").write_text(svg)
subprocess.run(["rsvg-convert", "-w", str(W), "-h", str(H), "-o", str(HERE / "youtube-banner.png"),
                str(HERE / "youtube-banner.svg")], check=True)
print("wrote youtube-banner.png", W, "x", H)
