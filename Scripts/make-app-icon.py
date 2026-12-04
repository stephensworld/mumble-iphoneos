#!/usr/bin/env python3
# Erzeugt das Platzhalter-Icon der App (Funkmast mit Wellen, ohne Logo)
# als App/Mumble/Assets.xcassets/AppIcon.appiconset/AppIcon.png.
# Voraussetzung: Python 3 mit Pillow (pip install pillow).
import sys
from pathlib import Path
from PIL import Image, ImageDraw
S = 4096
img = Image.new("RGB", (S, S))
d = ImageDraw.Draw(img)
top, bottom = (11, 45, 110), (24, 120, 200)
for y in range(S):
    t = y / (S - 1)
    d.line([(0, y), (S, y)], fill=tuple(int(a + (b - a) * t) for a, b in zip(top, bottom)))
white = (255, 255, 255)
cx, cy = S // 2, int(S * 0.42)
w = int(S * 0.035)
# Wellen links und rechts (je drei Bögen)
for i, r in enumerate([0.12, 0.21, 0.30]):
    R = int(S * r)
    box = [cx - R, cy - R, cx + R, cy + R]
    d.arc(box, start=135 + 8, end=225 - 8, fill=white, width=w)
    d.arc(box, start=-45 + 8, end=45 - 8, fill=white, width=w)
# Strahler
er = int(S * 0.055)
d.ellipse([cx - er, cy - er, cx + er, cy + er], fill=white)
# Mast als schlankes Dreieck mit Querstreben
base_y = int(S * 0.86)
half = int(S * 0.13)
mw = int(S * 0.03)
left, right = (cx - half, base_y), (cx + half, base_y)
apex = (cx, cy + er)
d.line([apex, left], fill=white, width=mw)
d.line([apex, right], fill=white, width=mw)
for f in (0.45, 0.75):
    y = int(apex[1] + (base_y - apex[1]) * f)
    dx = int(half * f)
    d.line([(cx - dx, y), (cx + dx, y)], fill=white, width=int(mw * 0.8))
d.line([(cx - half - mw, base_y), (cx + half + mw, base_y)], fill=white, width=mw)
img = img.resize((1024, 1024), Image.LANCZOS)
target = sys.argv[1] if len(sys.argv) > 1 else str(Path(__file__).resolve().parent.parent / "App/Mumble/Assets.xcassets/AppIcon.appiconset/AppIcon.png")
img.save(target, optimize=True)
