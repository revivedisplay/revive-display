#!/usr/bin/env python3
"""Revive Display start-up and shutdown pictures (placeholder look until there is a logo: the wolf head is gone,
Mike 2026-12-13): the monitor icon with "Revive Display" small under it (Mike, 2026-12-14), on black.

  wordmark.png      Plymouth's picture (as logo.png), the progress bar under it.
  splash-4k.bmp     first picture, shown by the start file before Linux runs: the same wordmark, centred on a
                    full-screen black 3840x2160 (anything smaller than the screen gets a grey border on Apple
                    computers). 8-bit palette BMP (the start file reads only uncompressed BMP).
  shutdown.png      "Shutting down" text for Plymouth at power-off.
  restart.png       "Restarting" text for Plymouth at restart.
  (The iMac's screens in other languages: branding/make_imac_screens.py.)

Run: python3 branding/boot-static/make_boot_static.py
"""
from pathlib import Path
from PIL import Image, ImageDraw, ImageFont

HERE = Path(__file__).resolve().parent
NAME = "Revive Display"
# On screen the picture is 31.25 % of the screen width (see wolfos/plymouth/wolfos.script).
LOCKUP_FRACTION = 0.16   # the icon + name, on screen


def wordmark(icon_px=560, text_px=64, gap=36):
    """The boot picture: the monitor icon (empty screen) with the name small under it, on transparent."""
    icon = Image.open(HERE.parent / "boot-menu" / "display-icon-plain.png").convert("RGBA")
    icon = icon.crop(icon.getbbox()).resize((icon_px, round(icon_px * icon.height / icon.width)), Image.LANCZOS)
    font = ImageFont.truetype("/System/Library/Fonts/HelveticaNeue.ttc", text_px, index=1)
    l, t, r, b = font.getbbox(NAME)
    w = max(icon.width, r - l) + 40
    img = Image.new("RGBA", (w, icon.height + gap + (b - t) + 40), (0, 0, 0, 0))
    img.alpha_composite(icon, ((w - icon.width) // 2, 20))
    ImageDraw.Draw(img).text(((w - (r - l)) // 2 - l, 20 + icon.height + gap - t), NAME, font=font, fill=(255, 255, 255, 255))
    img.save(HERE / "wordmark.png")
    return img


def splash(mark, w=3840, h=2160):
    scale = w * LOCKUP_FRACTION / mark.width
    m = mark.resize((round(mark.width * scale), round(mark.height * scale)), Image.LANCZOS)
    canvas = Image.new("RGB", (w, h), (0, 0, 0))
    canvas.paste(m, ((w - m.width) // 2, (h - m.height) // 2), m)
    canvas.quantize(colors=256, method=Image.MEDIANCUT, dither=Image.Dither.NONE).save(HERE / "splash-4k.bmp")
    canvas.save(HERE / "splash-preview.png")


def text_png(text, name, px=64):
    # White, bold, tight Helvetica, on transparent: Plymouth centres it on black.
    font = None
    for path, index in (("/System/Library/Fonts/Helvetica.ttc", 1), ("/System/Library/Fonts/HelveticaNeue.ttc", 1)):
        try:
            font = ImageFont.truetype(path, px, index=index)
            break
        except OSError:
            pass
    font = font or ImageFont.load_default()
    l, t, r, b = font.getbbox(text)
    pad = px // 4
    img = Image.new("RGBA", (r - l + 2 * pad, b - t + 2 * pad), (0, 0, 0, 0))
    ImageDraw.Draw(img).text((pad - l, pad - t), text, font=font, fill=(255, 255, 255, 255))
    img.save(HERE / name)


if __name__ == "__main__":
    splash(wordmark())
    text_png("Shutting down", "shutdown.png")
    text_png("Restarting", "restart.png")
    print("wrote wordmark.png, splash-4k.bmp, splash-preview.png, shutdown.png, restart.png")
