#!/usr/bin/env python3
"""Generate the CMD app icon set.

Design: full-bleed black icon with an inset dark console window
(rounded rectangle), white monospace "C:\\>" prompt text and a block
cursor, drawn with PIL + DejaVu Sans Mono Bold.

Outputs:
  ChaiCMD/Assets.xcassets/AppIcon.appiconset/AppIcon.png  (1024)
  ChaiCMD/AppIcon60x60@2x.png                             (120, loose, for GBox)
  ChaiCMD/AppIcon60x60@3x.png                             (180, loose, for GBox)
"""
import os

from PIL import Image, ImageDraw, ImageFont

ROOT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..")
FONT_PATH = "/usr/share/fonts/truetype/dejavu/DejaVuSansMono-Bold.ttf"


def draw_icon(size: int) -> Image.Image:
    # Supersample for smooth edges, then downscale.
    ss = 4
    s = size * ss
    img = Image.new("RGB", (s, s), (0, 0, 0))
    d = ImageDraw.Draw(img)

    # Inset console window: dark charcoal rounded rectangle.
    margin = int(s * 0.07)
    radius = int(s * 0.16)
    d.rounded_rectangle(
        [margin, margin, s - margin, s - margin],
        radius=radius,
        fill=(12, 12, 12),
        outline=(64, 64, 64),
        width=max(2, int(s * 0.006)),
    )

    # Prompt text "C:\>" in white monospace bold.
    font_size = int(s * 0.235)
    font = ImageFont.truetype(FONT_PATH, font_size)
    text = "C:\\>"
    bbox = d.textbbox((0, 0), text, font=font)
    tw = d.textlength(text, font=font)  # advance width
    th = bbox[3] - bbox[1]

    # Cursor block "_" after the prompt, sized like one character cell.
    char_w = tw / len(text)
    gap = char_w * 0.18
    total_w = tw + gap + char_w
    x0 = (s - total_w) / 2
    y0 = (s - th) / 2 - bbox[1]
    d.text((x0, y0), text, font=font, fill=(255, 255, 255))

    # Block cursor: a filled rectangle sitting on the baseline.
    cx0 = x0 + tw + gap
    cursor_h = font_size * 0.16
    baseline = y0 + bbox[3]
    d.rectangle(
        [cx0, baseline - cursor_h, cx0 + char_w, baseline],
        fill=(255, 255, 255),
    )

    return img.resize((size, size), Image.LANCZOS)


def main() -> None:
    master = draw_icon(1024)
    appiconset = os.path.join(
        ROOT, "ChaiCMD", "Assets.xcassets", "AppIcon.appiconset", "AppIcon.png"
    )
    master.save(appiconset)
    print("wrote", appiconset)

    for name, px in (("AppIcon60x60@2x.png", 120), ("AppIcon60x60@3x.png", 180)):
        out = os.path.join(ROOT, "ChaiCMD", name)
        draw_icon(px).save(out)
        print("wrote", out)


if __name__ == "__main__":
    main()
