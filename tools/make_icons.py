#!/usr/bin/env python3
"""Generate the driver's PNG icons (original artwork, simple glyphs)."""
import os
from PIL import Image, ImageDraw

ROOT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..")
OUT = os.path.join(ROOT, "src", "www", "icons")
SIZES = (20, 30, 40, 50, 60, 70, 80, 90, 100, 110, 120, 130, 140, 300)
S = 600  # draw big, downsample

BG = (28, 32, 44, 255)
FG = (240, 242, 246, 255)
ACCENT = (232, 163, 23, 255)


def canvas(bg=True):
    im = Image.new("RGBA", (S, S), (0, 0, 0, 0))
    d = ImageDraw.Draw(im)
    if bg:
        d.rounded_rectangle([20, 20, S - 20, S - 20], radius=120, fill=BG)
    return im, d


def film(d, color=FG):
    d.rounded_rectangle([130, 150, 470, 450], radius=30, outline=color, width=34)
    for y in (185, 255, 325, 395):
        d.rectangle([150, y, 185, y + 30], fill=color)
        d.rectangle([415, y, 450, y + 30], fill=color)


def play(d, color=ACCENT, box=(225, 195, 400, 405)):
    x0, y0, x1, y1 = box
    d.polygon([(x0, y0), (x1, (y0 + y1) // 2), (x0, y1)], fill=color)


def g_device(d):
    film(d)
    play(d)


def g_branding(d):
    play(d, ACCENT, (190, 140, 450, 460))


def g_movies(d):
    film(d)


def g_recent(d):
    d.ellipse([130, 130, 470, 470], outline=FG, width=36)
    d.line([300, 300, 300, 190], fill=ACCENT, width=36)
    d.line([300, 300, 380, 350], fill=ACCENT, width=36)


def g_continue(d):
    play(d, FG, (190, 160, 400, 440))
    d.rectangle([410, 160, 450, 440], fill=ACCENT)


def g_tv(d):
    d.rounded_rectangle([110, 170, 490, 420], radius=30, outline=FG, width=34)
    d.line([230, 480, 370, 480], fill=FG, width=34)
    d.line([240, 110, 300, 170], fill=ACCENT, width=26)
    d.line([360, 110, 300, 170], fill=ACCENT, width=26)


def g_more(d):
    for x in (180, 300, 420):
        d.ellipse([x - 40, 260, x + 40, 340], fill=FG)


def g_play(d):
    play(d, FG, (210, 160, 430, 440))


def g_info(d):
    d.ellipse([130, 130, 470, 470], outline=FG, width=36)
    d.ellipse([272, 180, 328, 236], fill=FG)
    d.rectangle([272, 260, 328, 410], fill=FG)


GLYPHS = {
    "device": (g_device, True),
    "branding": (g_branding, False),
    "tab_movies": (g_movies, False),
    "tab_recent": (g_recent, False),
    "tab_continue": (g_continue, False),
    "tab_tv": (g_tv, False),
    "tab_more": (g_more, False),
    "act_play": (g_play, False),
    "act_info": (g_info, False),
}


def main():
    os.makedirs(OUT, exist_ok=True)
    for name, (fn, bg) in GLYPHS.items():
        im, d = canvas(bg)
        fn(d)
        for s in SIZES:
            im.resize((s, s), Image.LANCZOS).save(os.path.join(OUT, f"{name}_{s}.png"))
    im, d = canvas(True)
    g_device(d)
    im.resize((16, 16), Image.LANCZOS).save(os.path.join(OUT, "device_sm.png"))
    im.resize((32, 32), Image.LANCZOS).save(os.path.join(OUT, "device_lg.png"))
    print("icons written to", OUT)


if __name__ == "__main__":
    main()
