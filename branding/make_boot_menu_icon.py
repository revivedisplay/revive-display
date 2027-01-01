#!/usr/bin/env python3
"""Boot-menu icon for the Mac's Option-key menu (also the Mac app's icon): a generic monitor in the wire style with
the "Revive Display" wordmark on its screen (placeholder until there is a logo; the wolf head is gone, Mike
2026-12-13). Not an iMac shape (Apple trademark): plain screen, neck, base.

    python3 make_boot_menu_icon.py      -> boot-menu/wolf-display-icon.svg (+ .png preview, VolumeIcon.icns)
"""
import os, re, subprocess, shutil, tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
src = open(os.path.join(HERE, "wolf-os-icon.svg")).read()
defs = re.search(r"<defs>.*?</defs>", src, re.S).group(0)
body = src[src.index("</defs>") + len("</defs>"):src.rindex("</svg>")]
body = re.sub(r'<rect width="512" height="512"[^>]*/>', "", body, count=1)   # no black square behind the wolf

PURPLE, LIGHT = "#6e00ff", "#a77bff"
svg = f'''<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 1024 1024" width="1024" height="1024">
  {defs}
  <defs><filter id="frameglow" x="-20%" y="-20%" width="140%" height="140%"><feGaussianBlur stdDeviation="9"/></filter></defs>
  <!-- stand: neck and base -->
  <g fill="none" stroke-linejoin="round" stroke-linecap="round">
    <path d="M478 662 L466 800 L558 800 L546 662" stroke="{PURPLE}" stroke-width="22" opacity="0.5" filter="url(#frameglow)"/>
    <path d="M478 662 L466 800 L558 800 L546 662" stroke="{LIGHT}" stroke-width="9"/>
    <rect x="352" y="800" width="320" height="30" rx="15" stroke="{PURPLE}" stroke-width="22" opacity="0.5" filter="url(#frameglow)"/>
    <rect x="352" y="800" width="320" height="30" rx="15" fill="#0b0b10" stroke="{LIGHT}" stroke-width="9"/>
  </g>
  <!-- the display -->
  <rect x="96" y="150" width="832" height="512" rx="34" fill="none" stroke="{PURPLE}" stroke-width="26" opacity="0.55" filter="url(#frameglow)"/>
  <rect x="96" y="150" width="832" height="512" rx="34" fill="#0b0b10" stroke="{LIGHT}" stroke-width="10"/>
  <rect x="130" y="184" width="764" height="444" rx="10" fill="#000000"/>
  <!-- the wordmark on the screen -->
  <text x="512" y="452" text-anchor="middle" font-family="Helvetica Neue, Helvetica, Arial" font-weight="700"
        font-size="96" letter-spacing="-2" fill="#ffffff">Revive Display</text>
</svg>
'''
# The same monitor with an empty screen: the boot screen's picture (make_boot_static.py puts the name under it).
plain = re.sub(r'  <!-- the wordmark on the screen -->.*?</text>\n', '', svg, flags=re.S)
out = os.path.join(HERE, "boot-menu")
os.makedirs(out, exist_ok=True)
with open(os.path.join(out, "display-icon-plain.svg"), "w") as f:
    f.write(plain)
subprocess.run(["rsvg-convert", "-w", "1024", "-h", "1024", os.path.join(out, "display-icon-plain.svg"),
                "-o", os.path.join(out, "display-icon-plain.png")], check=True)
os.makedirs(out, exist_ok=True)
with open(os.path.join(out, "wolf-display-icon.svg"), "w") as f:
    f.write(svg)
png = os.path.join(out, "wolf-display-icon.png")
subprocess.run(["rsvg-convert", "-w", "1024", "-h", "1024", os.path.join(out, "wolf-display-icon.svg"), "-o", png], check=True)
tmp = os.path.join(HERE, "..", "_tmp", "iconset-work"); os.makedirs(tmp, exist_ok=True)   # project _tmp, not /tmp
iconset = os.path.join(tmp, "wolf.iconset")
os.makedirs(iconset)
for s in (16, 32, 128, 256, 512):
    for scale, suffix in ((1, ""), (2, "@2x")):
        subprocess.run(["sips", "-z", str(s * scale), str(s * scale), png, "--out",
                        os.path.join(iconset, f"icon_{s}x{s}{suffix}.png")], check=True, capture_output=True)
subprocess.run(["iconutil", "-c", "icns", iconset, "-o", os.path.join(out, "VolumeIcon.icns")], check=True)
shutil.rmtree(tmp)
print("boot-menu/wolf-display-icon.svg, .png, VolumeIcon.icns")
