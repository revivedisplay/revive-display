#!/usr/bin/env python3
"""Cover image for the Buy Me a Coffee page (buymeacoffee.com/revivedisplay), in the website's look:
black, purple #6e00ff, the wire monitor icon (boot-menu/display-icon-plain.svg) and bold Helvetica.
Writes revive-display-cover.svg and revive-display-cover.png (2400 x 800, 3:1; everything important sits in
the middle, so a page that crops the edges keeps it). Run: python3 make_bmc_cover.py"""
import pathlib, re, subprocess

HERE = pathlib.Path(__file__).parent
W, H = 2400, 800

icon = (HERE / "boot-menu" / "display-icon-plain.svg").read_text()
inner = icon[icon.index(">", icon.index("<svg")) + 1:icon.rindex("</svg>")]

ICON = 560                      # icon size on the cover
GAP = 70
TEXT_W = 1180                   # rough width of the text block (headline at 150 px)
x0 = (W - (ICON + GAP + TEXT_W)) // 2
iy = (H - ICON) // 2 - 10
tx = x0 + ICON + GAP

svg = f"""<svg xmlns="http://www.w3.org/2000/svg" width="{W}" height="{H}" viewBox="0 0 {W} {H}">
  <rect width="{W}" height="{H}" fill="#000"/>
  <!-- faint grid, as on the installer and the website -->
  <g stroke="#ffffff" stroke-opacity="0.07" stroke-width="2">
    {''.join(f'<line x1="{x}" y1="0" x2="{x}" y2="{H}"/>' for x in range(0, W + 1, 200))}
    {''.join(f'<line x1="0" y1="{y}" x2="{W}" y2="{y}"/>' for y in range(0, H + 1, 200))}
  </g>
  <svg x="{x0}" y="{iy}" width="{ICON}" height="{ICON}" viewBox="0 0 1024 1024">{inner}</svg>
  <g font-family="Helvetica Neue, Helvetica, Arial, sans-serif">
    <text x="{tx}" y="{H/2 - 40}" font-size="150" font-weight="800" fill="#f2f2f8" letter-spacing="-5">Revive Display</text>
    <text x="{tx}" y="{H/2 + 60}" font-size="62" font-weight="700" fill="#f2f2f8" letter-spacing="-1.5">Your old iMac. <tspan fill="#6e00ff">Your Mac's new display.</tspan></text>
    <text x="{tx}" y="{H/2 + 150}" font-size="40" fill="#9a9aaa">Free, with the full source code · revivedisplay.com</text>
  </g>
</svg>
"""
(HERE / "revive-display-cover.svg").write_text(svg)
subprocess.run(["rsvg-convert", "-w", str(W), "-h", str(H), "-o", str(HERE / "revive-display-cover.png"),
                str(HERE / "revive-display-cover.svg")], check=True)
print("wrote revive-display-cover.png", W, "x", H)
