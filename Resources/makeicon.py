#!/usr/bin/env python3
from PIL import Image, ImageDraw, ImageFilter

SS = 2
S = 1024 * SS

def lerp(a, b, t):
    return tuple(int(a[i] + (b[i] - a[i]) * t) for i in range(3))

top = (74, 154, 220)
bot = (36, 104, 184)

def gradient(size):
    g = Image.new("RGB", (size, size))
    p = g.load()
    for y in range(size):
        c = lerp(top, bot, y / (size - 1))
        for x in range(size):
            p[x, y] = c
    return g

bg = gradient(S)
grad_ref = bg.copy()                       # clean copy for corner overpaint
d = ImageDraw.Draw(bg, "RGBA")

# ---- article page geometry ----
pw, ph = int(S * 0.50), int(S * 0.62)
pr = int(S * 0.045)
px0 = (S - pw) // 2 - int(S * 0.02)
py0 = int(S * 0.15)
px1, py1 = px0 + pw, py0 + ph
fold = int(S * 0.135)

# soft drop shadow
sh = Image.new("RGBA", (S, S), (0, 0, 0, 0))
ImageDraw.Draw(sh).rounded_rectangle([px0 + 12, py0 + 24, px1 + 12, py1 + 24],
                                     radius=pr, fill=(0, 0, 0, 80))
sh = sh.filter(ImageFilter.GaussianBlur(26))
bg.paste(sh, (0, 0), sh)

# page body
d.rounded_rectangle([px0, py0, px1, py1], radius=pr, fill=(255, 255, 255, 255))

# dog-ear: overpaint the true corner with the background gradient (diagonal cut)
tri_remove = Image.new("L", (S, S), 0)
ImageDraw.Draw(tri_remove).polygon(
    [(px1 - fold, py0 - 2), (px1 + 2, py0 - 2), (px1 + 2, py0 + fold)], fill=255)
bg.paste(grad_ref, (0, 0), tri_remove)
# folded flap (slightly darker sheet)
d.polygon([(px1 - fold, py0), (px1, py0 + fold), (px1 - fold, py0 + fold)],
          fill=(206, 221, 234, 255))

# ---- text lines ----
lx = px0 + int(S * 0.055)
gap = int(S * 0.060)
ly = py0 + int(S * 0.115)
title = (59, 143, 209, 255)
gray = (203, 213, 223, 255)
full = int(pw * 0.80)
widths = [int(pw * 0.52), full, full, full, int(pw * 0.63), full, int(pw * 0.42)]
for i, w in enumerate(widths):
    col = title if i == 0 else gray
    th = int(S * (0.030 if i == 0 else 0.021))
    d.rounded_rectangle([lx, ly, lx + w, ly + th], radius=th / 2, fill=col)
    ly += gap

# ---- green download badge ----
green = (44, 201, 132, 255)
bcx, bcy = px1 - int(S * 0.015), py1 - int(S * 0.015)
br = int(S * 0.118)
d.ellipse([bcx - br - 11, bcy - br - 11, bcx + br + 11, bcy + br + 11], fill=(255, 255, 255, 255))
d.ellipse([bcx - br, bcy - br, bcx + br, bcy + br], fill=green)
stem_w = int(br * 0.15)
stem_top = bcy - int(br * 0.52)
stem_bot = bcy + int(br * 0.06)
aw, ah = int(br * 0.40), int(br * 0.50)
d.rounded_rectangle([bcx - stem_w, stem_top, bcx + stem_w, stem_bot],
                    radius=stem_w, fill=(255, 255, 255, 255))
d.polygon([(bcx - aw, stem_bot - stem_w), (bcx + aw, stem_bot - stem_w),
           (bcx, stem_bot - stem_w + ah)], fill=(255, 255, 255, 255))

# ---- squircle mask + downscale ----
mask = Image.new("L", (S, S), 0)
ImageDraw.Draw(mask).rounded_rectangle([0, 0, S - 1, S - 1],
                                       radius=int(S * 0.2237), fill=255)
out = Image.new("RGBA", (S, S), (0, 0, 0, 0))
out.paste(bg, (0, 0), mask)
out.resize((1024, 1024), Image.LANCZOS).save("icon_1024.png")
print("wrote icon_1024.png")
