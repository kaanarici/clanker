# python3 scripts/icons/make_empty_assets.py <outdir>
# Dimple assets for the empty Dock states: a recessed well, its concave shading, and quieter glyphs.
import math, sys
from PIL import Image, ImageDraw, ImageFilter
out = sys.argv[1]
N = 1024; cx = cy = 512; R = 499.5

# Concave shading: the upper inner wall falls into shadow, the lower lip catches light, the floor
# darkens slightly toward the top. One RGBA layer, black-to-white with alpha.
shade = Image.new("RGBA", (N, N))
px = shade.load()
for y in range(N):
    for x in range(N):
        dx, dy = x + 0.5 - cx, y + 0.5 - cy
        d = math.hypot(dx, dy) / R
        if d > 1.0:
            continue
        ny = dy / R
        rim = max(0.0, min(1.0, (d - 0.62) / 0.38)) ** 2.2
        dark = rim * max(0.0, min(1.0, 0.55 - ny * 0.9)) * 0.7 + 0.10 * max(0.0, -ny)
        light = rim ** 1.6 * max(0.0, min(1.0, ny * 1.3 - 0.15)) * 0.5
        a = dark + light - dark * light
        if a <= 0.002:
            continue
        c = int(255 * light / (dark + light))
        edge = max(0.0, min(1.0, (1.0 - d) * R / 1.2))  # antialiased outer edge
        px[x, y] = (c, c, c, int(255 * min(1.0, a) * edge))
shade = shade.filter(ImageFilter.GaussianBlur(2.5))
shade.save(f"{out}/well_shade.png")

def mask_draw(fn):
    big = Image.new("L", (N * 4, N * 4)); fn(ImageDraw.Draw(big), 4)
    img = Image.new("RGBA", (N, N), (255, 255, 255, 0)); img.putalpha(big.resize((N, N), Image.LANCZOS)); return img

# A slimmer, smaller chevron: about two thirds the old width, a lighter stroke, round ends.
def chevron(d, s):
    w, h, t = 200 * s, 96 * s, 44 * s
    x0, y0 = cx * s - w / 2, 518 * s - h / 2
    pts = [(x0, y0), (cx * s, y0 + h), (x0 + w, y0)]
    d.line(pts, fill=255, width=int(t), joint="curve")
    for p in (pts[0], pts[2]):
        d.ellipse([p[0] - t / 2, p[1] - t / 2, p[0] + t / 2, p[1] + t / 2], fill=255)
mask_draw(chevron).save(f"{out}/chevron.png")

def stop(d, s):
    side, r = 150 * s, 34 * s
    d.rounded_rectangle([cx * s - side / 2, cy * s - side / 2, cx * s + side / 2, cy * s + side / 2], radius=r, fill=255)
mask_draw(stop).save(f"{out}/stop.png")
