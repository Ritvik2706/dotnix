#!/usr/bin/env python3
"""make-theme — the GRUB menu in the island's look, from the current wallpaper.

  make-theme.py [OUT_DIR]     (default: dotnix/grub/theme)

Reads the wallpaper and palette wallpaper-theme.py last applied
(~/.cache/lumen/theme.json) and writes a GRUB theme: the wallpaper, one dark,
nearly clear frosted panel (squircle, exponent 4) in the middle, a white glass
capsule gliding over the chosen row, SF Pro text, Nerd Font glyphs for the
systems. No drop shadows. GRUB can't blur or animate, so the frost is baked
into the background: re-run this after changing wallpaper (install.sh theme).

Sizes are for the 2560x1440 panel at the session's 1.6 scale (logical px ×1.6).
"""
import json
import subprocess
import sys
from pathlib import Path

from PIL import Image, ImageDraw, ImageFilter, ImageFont

HERE = Path(__file__).resolve().parent
OUT = Path(sys.argv[1]) if len(sys.argv) > 1 else HERE / "theme"
THEME = json.loads((Path.home() / ".cache/lumen/theme.json").read_text())
R = THEME["roles"]
WALL = Path(THEME["source"])

W, H = 2560, 1440
S = 1.6                                  # niri output scale
SF = Path("/usr/share/fonts/apple")
NERD = "/usr/share/fonts/TTF/JetBrainsMonoNerdFontMono-Regular.ttf"

# Layout (physical px). The panel holds a title, up to 5 rows, the countdown
# and the key hints.
PW, PH = int(600 * S), int(380 * S)
PX, PY = (W - PW) // 2, (H - PH) // 2
PAD = int(28 * S)
# GRUB draws a pixmap's corner slices OUTSIDE the row, so the chosen pill
# (PILL_H tall) = row (ROW_H) + PILL_V above and below, PILL_R either side.
PILL_H, PILL_V = int(40 * S), int(6 * S)
ROW_H = PILL_H - 2 * PILL_V
PILL_R = PILL_H // 2
ROW_GAP = 2 * PILL_V + int(4 * S)
BAR_H, BAR_BOX = 6, 28
ICON = int(22 * S)
MENU_Y = PY + int(92 * S)
MENU_H = 5 * ROW_H + 4 * ROW_GAP + 2 * PILL_V


def rgb(hexs, a=255):
    h = hexs.lstrip("#")
    return tuple(int(h[i:i + 2], 16) for i in (0, 2, 4)) + (a,)


def squircle(w, h, r, n=4.0, ss=4):
    """Mask of a superellipse-cornered rectangle (the island's squircle)."""
    W2, H2, R2 = w * ss, h * ss, r * ss
    m = Image.new("L", (W2, H2), 0)
    px = m.load()
    for y in range(H2):
        dy = max(R2 - y - 0.5, y + 0.5 - (H2 - R2), 0) / R2
        if dy == 0:
            for x in range(W2):
                px[x, y] = 255
            continue
        # |dx|^n + |dy|^n <= 1  →  the corner's half-width at this row
        dx = (1 - dy ** n) ** (1 / n) if dy < 1 else 0
        inset = int(R2 * (1 - dx))
        for x in range(inset, W2 - inset):
            px[x, y] = 255
    return m.resize((w, h), Image.LANCZOS)


def capsule(w, h, ss=4):
    m = Image.new("L", (w * ss, h * ss), 0)
    ImageDraw.Draw(m).rounded_rectangle((0, 0, w * ss - 1, h * ss - 1), radius=h * ss // 2, fill=255)
    return m.resize((w, h), Image.LANCZOS)


def rim(mask, top_a, bottom_a, width=1.5, ss=4):
    """A glass edge: a hairline lit from above, fading down the sides."""
    w, h = mask.size
    big = mask.resize((w * ss, h * ss), Image.LANCZOS)
    inner = big.filter(ImageFilter.MinFilter(int(width * ss) * 2 + 1))
    ring = Image.eval(Image.composite(Image.new("L", big.size, 0), big, inner), lambda v: v)
    ring = ring.resize((w, h), Image.LANCZOS)
    grad = Image.linear_gradient("L").resize((w, h))          # 0 top → 255 bottom
    alpha = Image.eval(grad, lambda g: int(top_a + (bottom_a - top_a) * g / 255))
    return Image.composite(alpha, Image.new("L", (w, h), 0), ring)


def glass(base, mask, tint, tint_a, sheen_a, rim_top, rim_bottom, frost=0):
    """Paint dark nearly-clear glass of `mask` onto `base` (both same size)."""
    w, h = mask.size
    out = base
    if frost:
        out = Image.composite(base.filter(ImageFilter.GaussianBlur(frost)), base, mask)
    layer = Image.new("RGBA", (w, h), tint[:3] + (0,))
    layer.putalpha(Image.eval(mask, lambda v: v * tint_a // 255))
    out = Image.alpha_composite(out, layer)
    # top sheen: a soft white wash over the upper third
    sheen = Image.linear_gradient("L").resize((w, h)).transpose(Image.FLIP_TOP_BOTTOM)
    sheen = Image.eval(sheen, lambda g: max(0, (g - 150)) * sheen_a // 105)
    white = Image.new("RGBA", (w, h), (255, 255, 255, 0))
    white.putalpha(Image.composite(sheen, Image.new("L", (w, h), 0), mask))
    out = Image.alpha_composite(out, white)
    edge = Image.new("RGBA", (w, h), (255, 255, 255, 0))
    edge.putalpha(rim(mask, rim_top, rim_bottom))
    return Image.alpha_composite(out, edge)


def background():
    im = Image.open(WALL).convert("RGB")
    k = max(W / im.width, H / im.height)              # cover, like awww
    im = im.resize((round(im.width * k), round(im.height * k)), Image.LANCZOS)
    l, t = (im.width - W) // 2, (im.height - H) // 2
    im = im.crop((l, t, l + W, t + H)).convert("RGBA")
    # a light dusk veil so the panel reads at any wallpaper brightness
    veil = Image.new("RGBA", (W, H), rgb(R["deep"], 70))
    im = Image.alpha_composite(im, veil)

    region = im.crop((PX, PY, PX + PW, PY + PH))
    mask = squircle(PW, PH, int(24 * S * 1.6))
    panel = glass(region, mask, rgb(R["shade"]), 150, 18, 70, 18, frost=int(28 * S))
    im.paste(panel, (PX, PY))
    return im.convert("RGB")


def selected_pill(out):
    """A white glass capsule, cut into GRUB's 9-slice select_*.png."""
    w, h = int(200 * S), PILL_H
    m = capsule(w, h)
    base = Image.new("RGBA", (w, h), (0, 0, 0, 0))
    pill = glass(base, m, rgb(R["pearl"]), 44, 30, 120, 30)
    # tint toward the wallpaper's soft accent, as the island's chosen-row pill
    acc = Image.new("RGBA", (w, h), rgb(R["lilac"])[:3] + (0,))
    acc.putalpha(Image.eval(m, lambda v: v * 22 // 255))
    pill = Image.alpha_composite(pill, acc)
    # The side slices are exactly a row tall, so GRUB never stretches the
    # curve; only the flat middle column (2px) stretches sideways.
    c, v = PILL_R, PILL_V
    x0, x1 = w // 2 - 1, w // 2 + 1
    cuts = {
        "nw": (0, 0, c, v), "n": (x0, 0, x1, v), "ne": (w - c, 0, w, v),
        "w": (0, v, c, h - v), "c": (x0, v, x1, h - v), "e": (w - c, v, w, h - v),
        "sw": (0, h - v, c, h), "s": (x0, h - v, x1, h), "se": (w - c, h - v, w, h),
    }
    for k, box in cuts.items():
        piece = pill.crop(box)
        piece.save(out / f"select_{k}.png")
        # Unchosen rows get the same slices, clear: GRUB pads a row by its
        # pixmap's corners, so without these the chosen text drops by PILL_V.
        Image.new("RGBA", piece.size, (0, 0, 0, 0)).save(out / f"item_{k}.png")


def countdown_bar(out):
    """The timeout as a thin capsule: a pressed-in track, a soft glass fill."""
    # GRUB won't draw a progress bar under 28px tall: the capsule (BAR_H)
    # sits in the middle of a clear BAR_BOX strip.
    h, w = BAR_BOX, BAR_H * 4
    for name, fill in (("bar", rgb(R["shade"], 120)), ("hl", rgb(mix(R["pearl"], R["lilac"], 0.42), 230))):
        cap = Image.new("L", (w, h), 0)
        cap.paste(capsule(w, BAR_H), (0, (h - BAR_H) // 2))
        im = Image.new("RGBA", (w, h), fill[:3] + (0,))
        im.putalpha(Image.eval(cap, lambda v, a=fill[3]: v * a // 255))
        # Caps take all but a 2px middle row, so GRUB (highlight_overlay)
        # never stretches the curve; the fill is the same capsule, grown.
        c, v = BAR_H // 2, (h - 2) // 2
        m0, m1 = w // 2 - 1, w // 2 + 1
        cuts = {"nw": (0, 0, c, v), "n": (m0, 0, m1, v), "ne": (w - c, 0, w, v),
                "w": (0, v, c, h - v), "c": (m0, v, m1, h - v), "e": (w - c, v, w, h - v),
                "sw": (0, h - v, c, h), "s": (m0, h - v, m1, h), "se": (w - c, h - v, w, h)}
        for k, b in cuts.items():
            im.crop(b).save(out / f"{name}_{k}.png")


def terminal_box(out):
    """The console (c / e) sits in the same dark glass, 9-sliced."""
    r = int(18 * S)
    size = r * 2 + 4
    m = squircle(size, size, r)
    box = Image.new("RGBA", (size, size), rgb(R["deep"], 0))
    layer = Image.new("RGBA", (size, size), rgb(R["deep"])[:3] + (0,))
    layer.putalpha(Image.eval(m, lambda v: v * 235 // 255))
    box = Image.alpha_composite(box, layer)
    edge = Image.new("RGBA", (size, size), (255, 255, 255, 0))
    edge.putalpha(rim(m, 60, 20))
    box = Image.alpha_composite(box, edge)
    cuts = {
        "nw": (0, 0, r, r), "n": (r, 0, r + 4, r), "ne": (r + 4, 0, size, r),
        "w": (0, r, r, r + 4), "c": (r, r, r + 4, r + 4), "e": (r + 4, r, size, r + 4),
        "sw": (0, r + 4, r, size), "s": (r, r + 4, r + 4, size), "se": (r + 4, r + 4, size, size),
    }
    for k, b in cuts.items():
        box.crop(b).save(out / f"terminal_box_{k}.png")


def icons(out):
    d = out / "icons"
    d.mkdir(exist_ok=True)
    glyphs = {                          # class → Nerd Font glyph
        "arch": "\uf303", "gnu-linux": "\uf17c", "windows": "\ue70f",
        "firmware": "\uf2db", "osx": "\uf179", "restart": "\uf021", "shutdown": "\uf011",
    }
    ss = 4
    f = ImageFont.truetype(NERD, int(ICON * 0.82) * ss)
    for cls, ch in glyphs.items():
        im = Image.new("RGBA", (ICON * ss, ICON * ss), (0, 0, 0, 0))
        dr = ImageDraw.Draw(im)
        dr.text((ICON * ss / 2, ICON * ss / 2), ch, font=f, fill=rgb(R["ink"]), anchor="mm")
        im.resize((ICON, ICON), Image.LANCZOS).save(d / f"{cls}.png")


def fonts(out):
    sizes = {"Lumen Medium": ("SF-Pro-Display-Medium.otf", [int(15 * S)]),
             "Lumen Semibold": ("SF-Pro-Display-Semibold.otf", [int(22 * S)]),
             "Lumen Regular": ("SF-Pro-Text-Regular.otf", [int(11 * S)])}
    for name, (file, pts) in sizes.items():
        for pt in pts:
            dst = out / f"{name.replace(' ', '-').lower()}-{pt}.pf2"
            subprocess.run(["grub-mkfont", "-s", str(pt), "-n", name, "-r",
                            "0x20-0x7e,0xa0-0x17f,0x2010-0x2027,0x2190-0x21ff,0x2318-0x23ce",
                            "-o", str(dst), str(SF / file)],
                           check=True, stderr=subprocess.DEVNULL)
    return int(15 * S), int(22 * S), int(11 * S)


def theme_txt(out, item_pt, title_pt, small_pt):
    ink = R["ink"]
    dim = mix(R["ink"], R["shade"], 0.38)
    faint = mix(R["ink"], R["shade"], 0.58)
    soft = mix(R["pearl"], R["lilac"], 0.42)
    mx = PX + PAD
    mw = PW - 2 * PAD
    hint_y = PY + PH - PAD - int(14 * S)
    t = f"""# Written by dotnix/grub/make-theme.py for {WALL.name}. Don't edit: re-run it.
title-text: ""
desktop-image: "background.png"
desktop-color: "{R['deep']}"
terminal-font: "Lumen Regular Regular {small_pt}"
terminal-box: "terminal_box_*.png"
terminal-left: "{PX}"
terminal-top: "{PY}"
terminal-width: "{PW}"
terminal-height: "{PH}"
terminal-border: "{int(14 * S)}"

+ label {{
    left = {mx} top = {PY + PAD} width = {mw} height = {int(30 * S)}
    text = "Start up" font = "Lumen Semibold Regular {title_pt}" color = "{ink}"
}}
+ label {{
    left = {mx} top = {PY + PAD + int(34 * S)} width = {mw} height = {int(18 * S)}
    text = "Choose a system" font = "Lumen Regular Regular {small_pt}" color = "{dim}"
}}

+ boot_menu {{
    left = {mx - int(10 * S)} top = {MENU_Y} width = {mw + int(20 * S)} height = {MENU_H}
    item_font = "Lumen Medium Regular {item_pt}"
    selected_item_font = "Lumen Medium Regular {item_pt}"
    item_color = "{dim}"
    selected_item_color = "{ink}"
    item_height = {ROW_H}
    item_padding = 0
    item_spacing = {ROW_GAP}
    icon_width = {ICON}
    icon_height = {ICON}
    item_icon_space = {int(12 * S)}
    item_pixmap_style = "item_*.png"
    selected_item_pixmap_style = "select_*.png"
    scrollbar = false
}}

+ progress_bar {{
    id = "__timeout__"
    left = {mx} top = {hint_y - int(14 * S) - BAR_BOX // 2} width = {mw} height = {BAR_BOX}
    show_text = false
    highlight_overlay = true
    bar_style = "bar_*.png"
    highlight_style = "hl_*.png"
}}
+ label {{
    id = "__timeout__"
    left = {mx} top = {hint_y} width = {mw // 2} height = {int(16 * S)}
    text = "Starting in %d s" font = "Lumen Regular Regular {small_pt}" color = "{dim}"
}}
+ label {{
    left = {mx + mw // 2} top = {hint_y} width = {mw // 2} height = {int(16 * S)} align = "right"
    text = "j k  move     l  start     e  edit     c  console"
    font = "Lumen Regular Regular {small_pt}" color = "{faint}"
}}
"""
    (out / "theme.txt").write_text(t)


def mix(a, b, k):
    a, b = rgb(a), rgb(b)
    return "#%02x%02x%02x" % tuple(round(a[i] + (b[i] - a[i]) * k) for i in range(3))


def main():
    OUT.mkdir(parents=True, exist_ok=True)
    background().save(OUT / "background.png", optimize=True)
    selected_pill(OUT)
    terminal_box(OUT)
    countdown_bar(OUT)
    icons(OUT)
    theme_txt(OUT, *fonts(OUT))
    print(f"theme for {WALL.name} → {OUT}")


if __name__ == "__main__":
    main()
