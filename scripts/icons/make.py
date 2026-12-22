#!/usr/bin/env python3
"""python3 scripts/icons/make.py : draws the dimple and glyphs, then renders every Dock state. Needs Xcode, Pillow and NumPy.

Every state shares one dimple (Resources/AppIcon*.icon), so between home, out and stop only the orb or the glyph
differs, to the pixel, in every icon style. Resources/DockStates gets, per style, 512 px with the macOS margin:
home, out and stop. The orb that flies out of the Dock is cut out of these (DockIcon.cutOut), so nothing changes when it lands.
"""
import subprocess, tempfile
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
import numpy as np
from PIL import Image, ImageDraw

RES = Path(__file__).resolve().parents[2] / "Resources"
DOCS = {"home": "AppIcon", "out": "AppIconOut", "stop": "AppIconStop"}
STYLES = ["Default", "Dark", "ClearLight", "ClearDark"] + [f"Tinted{t}-{h}" for t in ("Light", "Dark") for h in range(8)]
N, R = 1024, 480          # the dimple's assets: the rim's radius leaves room for the lit lip outside it


def grid(n, r):
    y, x = np.mgrid[0:n, 0:n] + 0.5
    dx, dy = (x - n / 2) / r, (y - n / 2) / r
    return dy, np.hypot(dx, dy)


def shade(kind):
    """The dish: a soft shadow all the way round the wall, a little deeper at the top; light pooling low on the
    floor; a fine lit lip just outside the edge. Clear and tinted icons show only brightness, not shadow."""
    dy, d = grid(N, R)
    ny, px = dy / np.maximum(d, 1e-6), (d - 1) * R
    wall = np.clip((d - 0.40) / 0.60, 0, 1)
    if kind == "light":
        dark = wall**2.6 * (0.205 - 0.085 * ny)
        light = np.clip((d - 0.3) / 0.5, 0, 1) * np.clip((1 - d) / 0.28, 0, 1) * np.clip(dy, 0, 1) * 0.55
        lip, ink = np.exp(-(((px - 3.8) / 3.5) ** 2)) * np.clip(0.45 + 0.55 * ny, 0, 1), (0.10, 0.14, 0.30)
    elif kind == "dark":
        dark = wall**2.2 * (0.62 - 0.10 * ny)
        light = np.clip((d - 0.2) / 0.6, 0, 1) * np.clip((1 - d) / 0.35, 0, 1) * np.clip(0.25 + dy, 0, 1) * 0.13
        lip, ink = np.exp(-(((px - 3) / 5) ** 2)) * (0.115 + 0.085 * ny), (0, 0, 0.02)
    else:
        dark, light = wall**2 * (0.42 - 0.20 * ny), 0
        lip, ink = np.exp(-(((px - 1) / 5) ** 2)) * (0.26 + 0.16 * ny), (0, 0, 0)
    inside = np.clip((1 - d) * R / 1.4 + 0.5, 0, 1)
    dark, light = dark * inside, np.maximum(light * inside, lip)
    alpha = dark + light - dark * light
    c = light / np.maximum(alpha, 1e-6)
    return picture(np.stack([c + (1 - c) * i for i in ink] + [alpha], -1))


def picture(rgba):
    return Image.fromarray((np.clip(rgba, 0, 1) * 255 + 0.5).astype("uint8"), "RGBA")


def white(alpha):
    return picture(np.stack([np.ones((N, N))] * 3 + [alpha], -1))


def glyph(draw):
    big = Image.new("L", (N * 4, N * 4))
    draw(ImageDraw.Draw(big), 4)
    return white(np.asarray(big.resize((N, N), Image.LANCZOS)) / 255)


def chevron(d, s):
    w, h, t = 200 * s, 96 * s, 44 * s
    x, y = 512 * s - w / 2, 518 * s - h / 2
    ends = [(x, y), (x + w, y)]
    d.line([ends[0], (512 * s, y + h), ends[1]], fill=255, width=t, joint="curve")
    for a, b in ends:
        d.ellipse([a - t / 2, b - t / 2, a + t / 2, b + t / 2], fill=255)


def stop(d, s):
    a, b = (512 - 75) * s, (512 + 75) * s
    d.rounded_rectangle([a, a, b, b], radius=34 * s, fill=255)


def render(tool, state, style, tmp):
    base, _, hue = style.partition("-")
    raw = f"{tmp}/{state}-{style}.png"
    tint = ["--tint-color", str(int(hue) / 8), "--tint-strength", "0.75"] if hue else []
    subprocess.run([tool, f"{RES}/{DOCS[state]}.icon", "--export-image", "--output-file", raw, "--platform", "macOS",
                    "--rendition", base, "--width", "824", "--height", "824", "--scale", "1", *tint],
                   check=True, stdout=subprocess.DEVNULL)
    canvas = Image.new("RGBA", (N, N))
    canvas.alpha_composite(Image.open(raw).convert("RGBA"), (100, 100))
    if (state, style) == ("home", "Default"):
        canvas.save(RES / "AppIcon-1024.png", optimize=True)
    canvas.resize((512, 512), Image.LANCZOS).save(RES / f"DockStates/{state}-{style}.png", optimize=True)


def main():
    _, d = grid(N, 1)
    dish = {"well_base": white(np.clip(R - d + 0.5, 0, 1)), "well_shade": shade("light"),
            "well_shade_dark": shade("dark"), "well_shade_tinted": shade("tinted")}
    for doc in DOCS.values():
        for name, image in dish.items():
            image.save(RES / f"{doc}.icon/Assets/{name}.png", optimize=True)
    glyph(chevron).save(RES / "AppIconOut.icon/Assets/glyph.png")
    glyph(stop).save(RES / "AppIconStop.icon/Assets/glyph.png")

    xcode = subprocess.check_output(["xcode-select", "-p"], text=True).strip()
    tool = f"{xcode}/../Applications/Icon Composer.app/Contents/Executables/ictool"

    with tempfile.TemporaryDirectory() as tmp, ThreadPoolExecutor(6) as pool:
        list(pool.map(lambda job: render(tool, *job, tmp), [(state, style) for style in STYLES for state in DOCS]))


if __name__ == "__main__":
    main()
