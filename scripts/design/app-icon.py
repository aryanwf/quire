#!/usr/bin/env python3
"""Draw the app icon: a quire, which is a few sheets folded into each other, seen from the end. Needs Pillow."""

from pathlib import Path

from PIL import Image, ImageDraw

OUT = Path(__file__).resolve().parents[2] / "Quire/Resources/Assets.xcassets/AppIcon.appiconset"
SIZE, SCALE = 1024, 4
SHEETS, THICKNESS, GAP, LENGTH = 4, 43, 41, 292

PAPER, INK, OXBLOOD, OXBLOOD_DARK = (0xF6, 0xF3, 0xEC), (0x16, 0x15, 0x0F), (0x6E, 0x1F, 0x2A), (0xD9, 0x8E, 0x96)


def draw(name, background, sheet, innermost):
    image = Image.new("RGB", (SIZE * SCALE, SIZE * SCALE), background)
    canvas = ImageDraw.Draw(image)
    box = lambda *values: [value * SCALE for value in values]
    outer = GAP / 2 + SHEETS * THICKNESS + (SHEETS - 1) * GAP
    fold = (SIZE - outer - LENGTH) / 2 + outer
    for index in range(SHEETS):
        radius = outer - index * (THICKNESS + GAP)
        color = innermost if index == SHEETS - 1 else sheet
        middle = SIZE / 2
        canvas.pieslice(box(fold - radius, middle - radius, fold + radius, middle + radius), 90, 270, fill=color)
        inner = radius - THICKNESS
        canvas.pieslice(box(fold - inner, middle - inner, fold + inner, middle + inner), 90, 270, fill=background)
        for top in (middle - radius, middle + inner):
            canvas.rectangle(box(fold - 0.25, top, fold + LENGTH, top + THICKNESS), fill=color)
    image.resize((SIZE, SIZE), Image.LANCZOS).save(OUT / name, optimize=True)


# The release feed also shows this one, by this name.
draw("AppIcon-1024.png", PAPER, INK, OXBLOOD)
draw("AppIcon-Dark.png", INK, PAPER, OXBLOOD_DARK)
draw("AppIcon-Tinted.png", (0, 0, 0), (0xB4, 0xB4, 0xB4), (0xFF, 0xFF, 0xFF))
