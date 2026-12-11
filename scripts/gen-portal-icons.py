#!/usr/bin/env python3
"""gen-portal-icons.py — application icons + PWA manifest for the portal page.

Pure standard-library drawing is too fiddly for nice icons, and Pillow IS
available on the Pi, so this uses PIL and writes a small supersampled rounded-
square "globe" badge (SVG + PNGs) plus the web manifest.

Everything lands in the portal/qr directory on purpose: that is the ONE static
directory already bind-mounted read-only into the nginx container (see
docker-compose.yml), so adding icons costs no compose change and no container
recreation. The page references them by relative URL (qr/…), which resolves to
/http://<host>/qr/… where visitors reach them.

Usage:  python3 scripts/gen-portal-icons.py /path/to/portal/qr
"""
import json
import sys
from pathlib import Path

from PIL import Image, ImageDraw

OUT = Path(sys.argv[1] if len(sys.argv) > 1 else "portal/qr")
OUT.mkdir(parents=True, exist_ok=True)

# NexVault palette: ink, paper, one crimson accent.
TOP = (28, 28, 31)       # near-black, slight lift at the top
BOT = (10, 10, 12)       # deeper ink
PAPER = (244, 241, 234)  # #f4f1ea
CRIMSON = (197, 26, 74)  # #c51a4a


def draw_base(size: int) -> Image.Image:
    """Supersampled rounded-square with a vertical gradient and a gloss band."""
    SS = size * 4
    img = Image.new("RGBA", (SS, SS), (0, 0, 0, 0))

    # Rounded-rect alpha mask.
    mask = Image.new("L", (SS, SS), 0)
    ImageDraw.Draw(mask).rounded_rectangle(
        [0, 0, SS - 1, SS - 1], radius=int(SS * 0.22), fill=255)

    # Vertical gradient built as a 1px column, resized up (smooth, no per-pixel loop).
    col = Image.new("RGBA", (1, SS))
    cd = ImageDraw.Draw(col)
    for y in range(SS):
        t = y / (SS - 1)
        cd.point((0, y),
                 fill=tuple(int(a + (b - a) * t) for a, b in zip(TOP, BOT)) + (255,))
    grad = col.resize((SS, SS), Image.Resampling.NEAREST)
    grad.putalpha(mask)
    img = Image.composite(grad, Image.new("RGBA", (SS, SS), (0, 0, 0, 0)), mask)

    # Soft gloss near the top so the badge reads as a polished app icon.
    d = ImageDraw.Draw(img)
    gloss = Image.new("L", (SS, SS), 0)
    ImageDraw.Draw(gloss).ellipse(
        [-int(SS * 0.25), -int(SS * 0.32), int(SS * 1.25), int(SS * 0.38)],
        fill=38)
    img.paste((255, 255, 255, 255), (0, 0), gloss)
    img = Image.alpha_composite(Image.new("RGBA", (SS, SS), (0, 0, 0, 0)),
                                Image.composite(img, img, mask))
    return img


def draw_glyph(img: Image.Image, size: int) -> Image.Image:
    """A heavy paper N and the crimson accent square, drawn supersampled."""
    SS = img.width
    d = ImageDraw.Draw(img)
    left, right = int(SS * 0.27), int(SS * 0.73)
    top, bottom = int(SS * 0.25), int(SS * 0.75)
    stroke = max(2, int(SS * 0.102))
    d.line([(left, bottom), (left, top)], fill=PAPER + (255,), width=stroke)
    d.line([(left, top), (right, bottom)], fill=PAPER + (255,), width=stroke)
    d.line([(right, bottom), (right, top)], fill=PAPER + (255,), width=stroke)
    # Small crimson block in the top-right, echoing the page's "issued" mark.
    x0, y0 = int(SS * 0.70), int(SS * 0.15)
    d.rectangle([x0, y0, x0 + int(SS * 0.13), y0 + int(SS * 0.13)],
                fill=CRIMSON + (255,))
    return img.resize((size, size), Image.Resampling.LANCZOS)


def save(size: int, name: str) -> None:
    draw_glyph(draw_base(size), size).save(OUT / name, "PNG")


save(180, "apple-touch-icon.png")
save(192, "icon-192.png")
save(512, "icon-512.png")

# The same badge as hand-writable vector markup (favicon + manifest "any" size).
icon_svg = """<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 128 128">
  <defs>
    <linearGradient id="g" x1="0" y1="0" x2="0" y2="1">
      <stop offset="0" stop-color="#1c1c1f"/>
      <stop offset="1" stop-color="#0a0a0c"/>
    </linearGradient>
  </defs>
  <rect x="4" y="4" width="120" height="120" rx="26" fill="url(#g)"/>
  <path d="M35 96V32L93 96V32" fill="none" stroke="#f4f1ea" stroke-width="13"
        stroke-linecap="square" stroke-linejoin="miter"/>
  <rect x="90" y="19" width="17" height="17" fill="#c51a4a"/>
</svg>
"""
(OUT / "icon.svg").write_text(icon_svg.strip() + "\n")

manifest = {
    "name": "NexVault",
    "short_name": "NexVault",
    "description": "Your cloud. Your control. A private cloud in this room.",
    "start_url": "/",
    "scope": "/",
    "display": "standalone",
    "background_color": "#f4f1ea",
    "theme_color": "#101012",
    "icons": [
        {"src": "icon.svg", "sizes": "any", "type": "image/svg+xml", "purpose": "any"},
        {"src": "icon-192.png", "sizes": "192x192", "type": "image/png",
         "purpose": "any maskable"},
        {"src": "icon-512.png", "sizes": "512x512", "type": "image/png",
         "purpose": "any maskable"},
    ],
}
(OUT / "manifest.webmanifest").write_text(json.dumps(manifest, indent=2) + "\n")

print(f"icons + manifest written to {OUT}: "
      f"apple-touch-icon.png, icon-192.png, icon-512.png, icon.svg, manifest.webmanifest")