"""Six icon styles, each as a matched pair: CortEX (a reader: book) and StashApp (video: play).

    python design/make_pairs.py   -> design/pairs/<n>-cortex.png, <n>-stash.png, preview.png
"""
import math
import os

from PIL import Image, ImageDraw, ImageFilter

from make_icons import S, glow, gradient, hexc, play, shadowed

OUT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "pairs")
WHITE = (255, 255, 255, 255)


def rgba(h, a=255):
    return hexc(h) + (a,)


def rpoly(d, pts, r, fill):
    """A filled polygon with rounded corners."""
    d.polygon(pts, fill=fill)
    d.line(pts + [pts[0]], fill=fill, width=int(r * 2), joint="curve")
    for x, y in pts:
        d.ellipse([x - r, y - r, x + r, y + r], fill=fill)


def book_pages(cx, cy, w, h, gap=None, dip=None):
    """The two pages of an open book: outer edges high, the spine lower."""
    gap = w * 0.035 if gap is None else gap
    dip = h * 0.13 if dip is None else dip
    top, bot = cy - h / 2 - dip / 2, cy + h / 2 - dip / 2
    left = [(cx - w / 2, top), (cx - gap, top + dip), (cx - gap, bot + dip), (cx - w / 2, bot)]
    right = [(cx + w / 2, top), (cx + gap, top + dip), (cx + gap, bot + dip), (cx + w / 2, bot)]
    return left, right


def book(d, cx, cy, w, h, fill, r=None):
    r = w * 0.03 if r is None else r
    for page in book_pages(cx, cy, w, h):
        rpoly(d, page, r, fill)


def play_points(cx, cy, size):
    h = size * 0.5
    return [(cx - h * 0.70, cy - h), (cx + h * 1.02, cy), (cx - h * 0.70, cy + h)]


def neon(img, strokes, colour, width):
    """Glowing outlines: `strokes` is a list of closed point lists."""
    def draw(alpha, w):
        layer = Image.new("RGBA", img.size, (0, 0, 0, 0))
        d = ImageDraw.Draw(layer)
        for pts in strokes:
            d.line(pts + [pts[0], pts[1]], fill=rgba(colour, alpha), width=int(w), joint="curve")
        return layer
    out = Image.alpha_composite(img, draw(200, width * 2.2).filter(ImageFilter.GaussianBlur(width * 1.6)))
    out = Image.alpha_composite(out, draw(255, width * 1.3).filter(ImageFilter.GaussianBlur(width * 0.35)))
    core = Image.new("RGBA", img.size, (0, 0, 0, 0))
    d = ImageDraw.Draw(core)
    for pts in strokes:
        d.line(pts + [pts[0], pts[1]], fill=(255, 255, 255, 235), width=int(width * 0.45), joint="curve")
    return Image.alpha_composite(out, core)


def rounded_rect_points(x0, y0, x1, y1, r, steps=10):
    pts = []
    for cx, cy, a0 in ((x1 - r, y0 + r, -90), (x1 - r, y1 - r, 0), (x0 + r, y1 - r, 90), (x0 + r, y0 + r, 180)):
        for i in range(steps + 1):
            a = math.radians(a0 + 90 * i / steps)
            pts.append((cx + r * math.cos(a), cy + r * math.sin(a)))
    return pts


def arc_letter(d, arcs, r, wd, fill):
    """Thick arcs with round ends: arcs = [(cx, cy, start, end)], PIL angles (clockwise from 3 o'clock)."""
    for cx, cy, a0, a1 in arcs:
        o = r + wd / 2
        d.arc([cx - o, cy - o, cx + o, cy + o], a0, a1, fill=fill, width=int(wd))
        for a in (a0, a1):
            ex, ey = cx + r * math.cos(math.radians(a)), cy + r * math.sin(math.radians(a))
            d.ellipse([ex - wd / 2, ey - wd / 2, ex + wd / 2, ey + wd / 2], fill=fill)


# ---- 1. Soft gradient: a white mark with a shadow on a vivid diagonal gradient --------------------

def s1(kind):
    if kind == "cortex":
        img = glow(gradient("#B14DFF", "#F0468C", 60), (S * 0.28, S * 0.2), S * 0.5, "#E6C2FF", 0.45)
        return shadowed(img, lambda d, f: book(d, S * 0.5, S * 0.5, S * 0.56, S * 0.38, f or WHITE))
    img = glow(gradient("#3D7BFF", "#1FC8C8", 60), (S * 0.28, S * 0.2), S * 0.5, "#C2E4FF", 0.45)
    return shadowed(img, lambda d, f: play(d, S * 0.5, S * 0.5, S * 0.4, f or WHITE))


# ---- 2. Neon: glowing outlines on near-black -------------------------------------------------------

def s2(kind):
    img = gradient("#14121F", "#07060C", 90)
    if kind == "cortex":
        img = glow(img, (S * 0.5, S * 0.52), S * 0.42, "#FF2E97", 0.22)
        left, right = book_pages(S * 0.5, S * 0.5, S * 0.58, S * 0.40, gap=S * 0.03)
        return neon(img, [left, right], "#FF2E97", S * 0.022)
    img = glow(img, (S * 0.5, S * 0.52), S * 0.42, "#19E3FF", 0.22)
    frame = rounded_rect_points(S * 0.2, S * 0.29, S * 0.8, S * 0.71, S * 0.07)
    return neon(img, [frame, play_points(S * 0.5, S * 0.5, S * 0.2)], "#19E3FF", S * 0.022)


# ---- 3. Paper stack: layered sheets in soft colours -------------------------------------------------

def s3(kind):
    if kind == "cortex":
        img = gradient("#FFE3D3", "#FFC2D1", 90)
        tones, w, h, ink = ["#F29CB0", "#F7B9C6", "#FFFFFF"], S * 0.40, S * 0.52, "#E0607F"
    else:
        img = gradient("#D8F0FF", "#C3D6FF", 90)
        tones, w, h, ink = ["#7FA3EE", "#A9C2F5", "#FFFFFF"], S * 0.56, S * 0.38, "#4A74DA"
    r = S * 0.05
    for n, tone in enumerate(tones):
        k = n - 1
        cx, cy = S * 0.5 + k * S * 0.045, S * 0.5 + k * S * 0.045
        box = [cx - w / 2, cy - h / 2, cx + w / 2, cy + h / 2]
        img = shadowed(img, lambda d, f, box=box, tone=tone: d.rounded_rectangle(box, r, fill=f or rgba(tone)),
                       offset=(0, 14), blur=26, alpha=60)
    d = ImageDraw.Draw(img)
    cx, cy = S * 0.545, S * 0.545
    if kind == "cortex":
        for i, frac in enumerate((0.62, 0.38, 0.62, 0.48, 0.3)):
            y = cy - h * 0.3 + i * h * 0.15
            x0 = cx - w * 0.33
            d.rounded_rectangle([x0, y - S * 0.011, x0 + w * frac, y + S * 0.011], S * 0.011, fill=rgba(ink))
    else:
        play(d, cx, cy, h * 0.46, rgba(ink))
    return img


# ---- 4. Monogram: one bold letter on a deep colour -------------------------------------------------

def s4(kind):
    cream = rgba("#FFF4E0")
    if kind == "cortex":
        img = glow(gradient("#7A1535", "#3C0A22", 80), (S * 0.3, S * 0.25), S * 0.5, "#C8325A", 0.4)
        r, wd = S * 0.2, S * 0.1
        return shadowed(img, lambda d, f: arc_letter(d, [(S * 0.5, S * 0.5, 50, 310)], r, wd, f or cream))
    img = glow(gradient("#0F4C5C", "#062630", 80), (S * 0.3, S * 0.25), S * 0.5, "#1F8FA6", 0.4)
    r, wd = S * 0.125, S * 0.092
    arcs = [(S * 0.5, S * 0.5 - r, 90, 330), (S * 0.5, S * 0.5 + r, -90, 150)]
    return shadowed(img, lambda d, f: arc_letter(d, arcs, r, wd, f or cream))


# ---- 5. Shelf and grid: flat blocks on graphite, one lit -------------------------------------------

def s5(kind):
    img = gradient("#2B2E36", "#14161A", 90)
    grey = rgba("#4A4F5B")
    if kind == "cortex":
        img = glow(img, (S * 0.56, S * 0.55), S * 0.4, "#FF4FA3", 0.2)
        d = ImageDraw.Draw(img)
        base = S * 0.72
        spines = [(0.105, 0.40, None), (0.105, 0.46, None), (0.125, 0.52, "accent"), (0.105, 0.36, None)]
        gap = S * 0.03
        total = sum(w for w, _, _ in spines) * S + gap * (len(spines) - 1)
        x = (S - total) / 2
        for w, h, kind_ in spines:
            box = [x, base - h * S, x + w * S, base]
            if kind_:
                face = gradient("#FF7AB8", "#C43DFF", 80)
                mask = Image.new("L", img.size, 0)
                ImageDraw.Draw(mask).rounded_rectangle(box, S * 0.03, fill=255)
                img.paste(face, (0, 0), mask)
                d = ImageDraw.Draw(img)
                d.rounded_rectangle([x + w * S * 0.25, box[1] + S * 0.06, x + w * S * 0.75, box[1] + S * 0.085], S * 0.012, fill=WHITE)
                d.rounded_rectangle([x + w * S * 0.25, box[1] + S * 0.11, x + w * S * 0.75, box[1] + S * 0.135], S * 0.012, fill=WHITE)
            else:
                d.rounded_rectangle(box, S * 0.03, fill=grey)
            x += w * S + gap
        d.rounded_rectangle([S * 0.22, base + S * 0.03, S * 0.78, base + S * 0.055], S * 0.012, fill=grey)
        return img
    img = glow(img, (S * 0.66, S * 0.66), S * 0.4, "#FFB020", 0.2)
    gap, tile, r = S * 0.05, S * 0.27, S * 0.055
    x0 = y0 = (S - 2 * tile - gap) / 2
    for i in range(2):
        for j in range(2):
            x, y = x0 + i * (tile + gap), y0 + j * (tile + gap)
            box = [x, y, x + tile, y + tile]
            if (i, j) == (1, 1):
                face = gradient("#FFC94D", "#FF8A1F", 60)
                mask = Image.new("L", img.size, 0)
                ImageDraw.Draw(mask).rounded_rectangle(box, r, fill=255)
                img.paste(face, (0, 0), mask)
                play(ImageDraw.Draw(img), x + tile / 2, y + tile / 2, tile * 0.42, WHITE)
            else:
                ImageDraw.Draw(img).rounded_rectangle(box, r, fill=grey)
    return img


# ---- 6. Badge: a white disc with the mark in the background's colour -------------------------------

def s6(kind):
    c, rad = S * 0.5, S * 0.31
    if kind == "cortex":
        img = glow(gradient("#FF9A3D", "#F2456B", 70), (S * 0.3, S * 0.2), S * 0.5, "#FFE0A8", 0.45)
        ink = rgba("#F0603F")
    else:
        img = glow(gradient("#22C39A", "#0C7FA8", 70), (S * 0.3, S * 0.2), S * 0.5, "#B6FFE6", 0.45)
        ink = rgba("#0E93A0")
    img = shadowed(img, lambda d, f: d.ellipse([c - rad, c - rad, c + rad, c + rad], fill=f or WHITE))
    d = ImageDraw.Draw(img)
    if kind == "cortex":
        book(d, c, c + rad * 0.02, rad * 1.15, rad * 0.78, ink)
    else:
        play(d, c, c, rad * 0.84, ink)
    return img


STYLES = [("1 Soft gradient", s1), ("2 Neon", s2), ("3 Paper stack", s3),
          ("4 Monogram", s4), ("5 Shelf and grid", s5), ("6 Badge", s6)]


def rounded_tile(icon, size, bg):
    big = icon.resize((size * 2, size * 2), Image.LANCZOS)
    mask = Image.new("L", big.size, 0)
    ImageDraw.Draw(mask).rounded_rectangle([0, 0, size * 2 - 1, size * 2 - 1], int(size * 2 * 0.225), fill=255)
    tile = Image.new("RGB", big.size, bg)
    tile.paste(big, (0, 0), mask)
    return tile.resize((size, size), Image.LANCZOS)


def main():
    os.makedirs(OUT, exist_ok=True)
    cell, pad, small, bg = 300, 36, 96, (28, 28, 30)
    sheet = Image.new("RGB", (pad + len(STYLES) * (cell + pad), pad * 2 + 2 * cell + 24 + small + pad + 20), bg)
    d = ImageDraw.Draw(sheet)
    for n, (name, make) in enumerate(STYLES):
        x = pad + n * (cell + pad)
        d.text((x + 4, 10), name, fill=(235, 235, 240))
        for row, kind in enumerate(("cortex", "stash")):
            icon = make(kind).convert("RGB").resize((1024, 1024), Image.LANCZOS)
            icon.save(os.path.join(OUT, f"{n + 1}-{kind}.png"))
            sheet.paste(rounded_tile(icon, cell, bg), (x, pad + row * (cell + 24)))
            sx = x + cell // 2 - small - 10 + row * (small + 20)
            sheet.paste(rounded_tile(icon, small, bg), (sx, pad + 2 * (cell + 24) + 10))
    sheet.save(os.path.join(OUT, "preview.png"))
    print("wrote", len(STYLES) * 2, "icons and preview.png to", OUT)


if __name__ == "__main__":
    main()
