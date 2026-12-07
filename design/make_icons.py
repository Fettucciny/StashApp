"""Draws the app icon drafts (1024 px, full-bleed squares; iOS rounds the corners itself).

    python design/make_icons.py        -> design/drafts/icon-A.png ... and preview.png
"""
import math
import os

import numpy as np
from PIL import Image, ImageDraw, ImageFilter

S = 2048            # drawn at 2x, scaled down for smooth edges
OUT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "drafts")


def hexc(h):
    h = h.lstrip("#")
    return tuple(int(h[i:i + 2], 16) for i in (0, 2, 4))


def gradient(c1, c2, angle=90.0, size=S):
    """Linear gradient from c1 to c2; angle 90 = top to bottom, 0 = left to right."""
    a = math.radians(angle)
    ys, xs = np.mgrid[0:size, 0:size].astype(np.float32) / (size - 1)
    t = (xs - 0.5) * math.cos(a) + (ys - 0.5) * math.sin(a)
    t = (t - t.min()) / (t.max() - t.min())
    c1, c2 = np.array(hexc(c1), np.float32), np.array(hexc(c2), np.float32)
    return Image.fromarray((c1 + (c2 - c1) * t[..., None]).astype(np.uint8), "RGB").convert("RGBA")


def glow(img, centre, radius, colour, strength=0.5):
    """A soft light spot, for some depth in a flat background."""
    layer = Image.new("RGBA", img.size, (0, 0, 0, 0))
    d = ImageDraw.Draw(layer)
    x, y = centre
    d.ellipse([x - radius, y - radius, x + radius, y + radius], fill=hexc(colour) + (int(255 * strength),))
    return Image.alpha_composite(img, layer.filter(ImageFilter.GaussianBlur(radius * 0.45)))


def play(d, cx, cy, size, fill, round_=0.16):
    """A play triangle with rounded corners, optically centred on (cx, cy)."""
    r = size * round_
    h = size * 0.5
    pts = [(cx - h * 0.72, cy - h), (cx + h * 1.0, cy), (cx - h * 0.72, cy + h)]
    pts = [(x + size * 0.02, y) for x, y in pts]
    d.polygon(pts, fill=fill)
    d.line(pts + [pts[0]], fill=fill, width=int(r * 2), joint="curve")
    for x, y in pts:
        d.ellipse([x - r, y - r, x + r, y + r], fill=fill)


def shadowed(base, draw_fn, offset=(0, 28), blur=40, alpha=110):
    """Draws a shape (draw_fn(draw, fill)) with a soft drop shadow under it."""
    sh = Image.new("RGBA", base.size, (0, 0, 0, 0))
    draw_fn(ImageDraw.Draw(sh), (0, 0, 0, alpha))
    sh = sh.filter(ImageFilter.GaussianBlur(blur))
    moved = Image.new("RGBA", base.size, (0, 0, 0, 0))
    moved.paste(sh, offset, sh)
    out = Image.alpha_composite(base, moved)
    top = Image.new("RGBA", base.size, (0, 0, 0, 0))
    draw_fn(ImageDraw.Draw(top), None)
    return Image.alpha_composite(out, top)


def icon_a():
    """Violet: a plain white play mark."""
    img = gradient("#8E6BFF", "#3B1FA8", 70)
    img = glow(img, (S * 0.3, S * 0.22), S * 0.5, "#C7B5FF", 0.45)
    return shadowed(img, lambda d, f: play(d, S * 0.5, S * 0.5, S * 0.44, f or (255, 255, 255, 255)))


def icon_b():
    """Night blue: a stack of cards, the front one playing."""
    img = gradient("#141A2E", "#0A0D18", 90)
    img = glow(img, (S * 0.5, S * 0.45), S * 0.55, "#3657C9", 0.35)
    w, h, r = S * 0.56, S * 0.38, S * 0.07
    cards = [(-0.085, -0.12, "#3A4A86"), (0.0, -0.02, "#5B74D6"), (0.085, 0.08, None)]
    for dx, dy, colour in cards:
        cx, cy = S * (0.5 + dx * 0.6), S * (0.5 + dy)
        box = [cx - w / 2, cy - h / 2, cx + w / 2, cy + h / 2]
        if colour:
            img = shadowed(img, lambda d, f, box=box, colour=colour: d.rounded_rectangle(box, r, fill=f or hexc(colour) + (255,)))
        else:
            face = gradient("#7BE0FF", "#7C5CFF", 30)
            mask = Image.new("L", img.size, 0)
            ImageDraw.Draw(mask).rounded_rectangle(box, r, fill=255)
            img = shadowed(img, lambda d, f, box=box: d.rounded_rectangle(box, r, fill=f or (0, 0, 0, 0)))
            img.paste(face, (0, 0), mask)
            d = ImageDraw.Draw(img)
            play(d, cx, cy, h * 0.5, (255, 255, 255, 255))
    return img


def icon_c():
    """Sunset: an S for Stash."""
    img = gradient("#FF8A3D", "#E0306F", 60)
    img = glow(img, (S * 0.28, S * 0.2), S * 0.5, "#FFD38A", 0.45)
    r, wd = S * 0.137, S * 0.094
    cx, top, bottom = S * 0.5, S * 0.5 - r, S * 0.5 + r

    def letter(d, f):
        fill = f or (255, 255, 255, 255)
        for cy, a0, a1 in ((top, 90, 330), (bottom, -90, 150)):
            o = r + wd / 2
            d.arc([cx - o, cy - o, cx + o, cy + o], a0, a1, fill=fill, width=int(wd))
            for a in (a0, a1):
                ex, ey = cx + r * math.cos(math.radians(a)), cy + r * math.sin(math.radians(a))
                d.ellipse([ex - wd / 2, ey - wd / 2, ex + wd / 2, ey + wd / 2], fill=fill)

    return shadowed(img, letter)


def icon_d():
    """Graphite: the library grid, one tile lit and playing."""
    img = gradient("#2A2D34", "#131519", 90)
    img = glow(img, (S * 0.68, S * 0.66), S * 0.4, "#FFB020", 0.22)
    gap, tile, r = S * 0.05, S * 0.29, S * 0.06
    x0 = y0 = (S - 2 * tile - gap) / 2
    for i in range(2):
        for j in range(2):
            x, y = x0 + i * (tile + gap), y0 + j * (tile + gap)
            box = [x, y, x + tile, y + tile]
            if (i, j) == (1, 1):
                face = gradient("#FFC94D", "#FF8A1F", 60)
                mask = Image.new("L", img.size, 0)
                ImageDraw.Draw(mask).rounded_rectangle(box, r, fill=255)
                img = shadowed(img, lambda d, f, box=box: d.rounded_rectangle(box, r, fill=f or (0, 0, 0, 0)))
                img.paste(face, (0, 0), mask)
                play(ImageDraw.Draw(img), x + tile / 2, y + tile / 2, tile * 0.42, (30, 24, 16, 255))
            else:
                ImageDraw.Draw(img).rounded_rectangle(box, r, fill=hexc("#474C57") + (255,))
    return img


def icon_e():
    """Teal: a play mark cut out of a white disc."""
    img = gradient("#19C6B4", "#0B6E8F", 75)
    img = glow(img, (S * 0.3, S * 0.2), S * 0.5, "#B4FFF0", 0.4)
    c, rad = S * 0.5, S * 0.3
    img = shadowed(img, lambda d, f: d.ellipse([c - rad, c - rad, c + rad, c + rad], fill=f or (255, 255, 255, 255)))
    play(ImageDraw.Draw(img), c, c, rad * 0.86, hexc("#0D7F97") + (255,))
    return img


def mix(c1, c2, t):
    a, b = hexc(c1), hexc(c2)
    return tuple(int(a[i] + (b[i] - a[i]) * t) for i in range(3))


def icon_f(c1, c2):
    """CortEX's sibling: the same flat diagonal gradient and white sheet (same size, corners and
    spine ticks), in another colour, with a play mark and a progress bar where CortEX has text lines."""
    img = gradient(c1, c2, 45)
    d = ImageDraw.Draw(img)
    white = (255, 255, 255, 255)
    x0, x1, y0, y1 = S * 0.2754, S * 0.7236, S * 0.251, S * 0.749
    d.rounded_rectangle([x0, y0, x1, y1], S * 0.0235, fill=white)
    tick = S * 0.0195
    d.rectangle([S * 0.5 - tick, S * 0.2305, S * 0.5 + tick, S * 0.7686], fill=white)
    mid = mix(c1, c2, 0.5)
    strong = mid + (255,)
    light = tuple(int(v + (255 - v) * 0.5) for v in mid) + (255,)
    play(d, S * 0.5, S * 0.455, S * 0.2, strong, round_=0.13)
    bar_y, bar_h = S * 0.652, S * 0.0125
    bx0, bx1 = x0 + S * 0.05, x1 - S * 0.05
    d.rounded_rectangle([bx0, bar_y - bar_h, bx1, bar_y + bar_h], bar_h, fill=light)
    knob = bx0 + (bx1 - bx0) * 0.42
    d.rounded_rectangle([bx0, bar_y - bar_h, knob, bar_y + bar_h], bar_h, fill=strong)
    kr = S * 0.026
    d.ellipse([knob - kr, bar_y - kr, knob + kr, bar_y + kr], fill=strong)
    return img


SIBLINGS = {   # name: gradient from the top left to the bottom right (CortEX is #7832C7 -> #E54F96)
    "F1": ("#1F4FD8", "#22C3C9"),   # blue to cyan
    "F2": ("#0E8F7A", "#8BD44A"),   # teal to lime
    "F3": ("#E2452F", "#F7B23B"),   # red to amber
    "F4": ("#2B2F8F", "#4FA3F7"),   # indigo to sky
}

# CortEX's own icon, shown next to the siblings for comparison (skipped when that project isn't there)
CORTEX_ICON = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..", "CortEX", "EhViewer",
                           "Assets.xcassets", "AppIcon.appiconset", "icon_1024.png")


def sheet_of(icons, path):
    """Preview sheet: each icon with iOS-like rounded corners, large and at home-screen size."""
    cell, pad = 360, 40
    bg = (28, 28, 30)
    sheet = Image.new("RGB", (pad + len(icons) * (cell + pad), cell + 220), bg)
    for n, (name, icon) in enumerate(icons.items()):
        for size, y in ((cell, pad), (120, cell + pad + 30)):
            big = icon.resize((size * 2, size * 2), Image.LANCZOS)
            mask = Image.new("L", big.size, 0)
            ImageDraw.Draw(mask).rounded_rectangle([0, 0, size * 2 - 1, size * 2 - 1], int(size * 2 * 0.225), fill=255)
            tile = Image.new("RGB", big.size, bg)
            tile.paste(big, (0, 0), mask)
            tile = tile.resize((size, size), Image.LANCZOS)
            sheet.paste(tile, (pad + n * (cell + pad) + (cell - size) // 2, y))
        ImageDraw.Draw(sheet).text((pad + n * (cell + pad) + 6, pad + 6), name, fill=(255, 255, 255))
    sheet.save(path)


def main():
    os.makedirs(OUT, exist_ok=True)
    drafts = {"A": icon_a, "B": icon_b, "C": icon_c, "D": icon_d, "E": icon_e}
    for name, colours in SIBLINGS.items():
        drafts[name] = lambda colours=colours: icon_f(*colours)
    small = {}
    for name, make in drafts.items():
        icon = make().convert("RGB").resize((1024, 1024), Image.LANCZOS)
        icon.save(os.path.join(OUT, f"icon-{name}.png"))
        small[name] = icon
    sheet_of({k: v for k, v in small.items() if len(k) == 1}, os.path.join(OUT, "preview.png"))
    family = {}
    if os.path.exists(CORTEX_ICON):
        family["CortEX"] = Image.open(CORTEX_ICON).convert("RGB").resize((1024, 1024), Image.LANCZOS)
    family.update({k: v for k, v in small.items() if k in SIBLINGS})
    sheet_of(family, os.path.join(OUT, "preview-cortex-style.png"))
    print("wrote", ", ".join(f"icon-{n}.png" for n in small), "and the preview sheets to", OUT)


if __name__ == "__main__":
    main()
