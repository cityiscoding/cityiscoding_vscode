#!/usr/bin/env python3
"""Draws the Cityiscoding mark: every AppIcon size, the brand PNG/SVG and the monochrome CodeMark symbol.

Usage (from the repository root): python3 Tools/make_icon.py
Needs Pillow. The geometry is the same as IDECodeMarkVector in Sources/Views/Components/IDEVectorIcons.swift.
"""
import glob
import os

from PIL import Image, ImageDraw

OUTER = [(806, 182), (430, 182), (192, 420), (192, 604), (430, 842), (806, 842)]
INNER = [(716, 340), (495, 340), (350, 485), (350, 539), (495, 684), (716, 684)]
FACETS = ["#29A9F2", "#1E8FE0", "#007ACC", "#0A6AB6", "#005A9E"]
CHEVRON = [(472, 420), (580, 512), (472, 604)]
CHEVRON_WIDTH = 58
CURSOR = (626, 574, 776, 626)
MINT = "#4EC9B0"
TILE_TOP, TILE_BOTTOM = (0x25, 0x25, 0x26), (0x14, 0x14, 0x14)

ICONSET = "Sources/Resources/Assets.xcassets/AppIcon.appiconset"
SYMBOL = "Sources/Resources/Assets.xcassets/CodeMark.imageset/CodeMark.svg"


def facet(index):
    return [OUTER[index], OUTER[index + 1], INNER[index + 1], INNER[index]]


def render(side=4096):
    """The square, opaque icon (iOS rounds the corners itself)."""
    k = side / 1024
    gradient = Image.new("RGB", (1, 256))
    for y in range(256):
        gradient.putpixel((0, y), tuple(round(a + (b - a) * y / 255) for a, b in zip(TILE_TOP, TILE_BOTTOM)))
    image = gradient.resize((side, side))
    draw = ImageDraw.Draw(image)
    scale = lambda points: [(x * k, y * k) for x, y in points]
    for index, colour in enumerate(FACETS):
        draw.polygon(scale(facet(index)), fill=colour, outline=colour)
    width = round(CHEVRON_WIDTH * k)
    draw.line(scale(CHEVRON), fill="#FFFFFF", width=width, joint="curve")
    for x, y in scale([CHEVRON[0], CHEVRON[-1]]):
        draw.ellipse((x - width / 2, y - width / 2, x + width / 2, y + width / 2), fill="#FFFFFF")
    draw.rounded_rectangle(tuple(v * k for v in CURSOR), radius=12 * k, fill=MINT)
    return image


def points(values):
    return " ".join(f"{x},{y}" for x, y in values)


def svg(monochrome=False):
    lines = []
    if monochrome:
        lines.append('<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 1024 1024" width="24" height="24" fill="none">')
    else:
        lines.append('<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 1024 1024" width="1024" height="1024">')
        lines.append('  <defs><linearGradient id="bg" x1="0" y1="0" x2="1" y2="1">'
                     '<stop offset="0" stop-color="#252526"/><stop offset="1" stop-color="#141414"/></linearGradient></defs>')
        lines.append('  <rect width="1024" height="1024" rx="228" fill="url(#bg)"/>')
    for index, colour in enumerate(FACETS):
        fill = "#000000" if monochrome else colour
        lines.append(f'  <polygon points="{points(facet(index))}" fill="{fill}" stroke="{fill}" stroke-width="1.5"/>')
    lines.append(f'  <polyline points="{points(CHEVRON)}" fill="none" stroke="{"#000000" if monochrome else "#FFFFFF"}" '
                 f'stroke-width="{CHEVRON_WIDTH}" stroke-linecap="round" stroke-linejoin="round"/>')
    x0, y0, x1, y1 = CURSOR
    lines.append(f'  <rect x="{x0}" y="{y0}" width="{x1 - x0}" height="{y1 - y0}" rx="12" fill="{"#000000" if monochrome else MINT}"/>')
    lines.append("</svg>")
    return "\n".join(lines) + "\n"


def main():
    master = render()
    for path in sorted(glob.glob(os.path.join(ICONSET, "*.png"))):
        with Image.open(path) as old:
            size = old.size
        master.resize(size, Image.LANCZOS).save(path, optimize=True)
    brand = "Resources/Brand/cityiscoding-icon.png"
    with Image.open(brand) as old:
        size = old.size
    master.resize(size, Image.LANCZOS).save(brand, optimize=True)
    with open("Resources/Brand/cityiscoding-icon.svg", "w") as handle:
        handle.write(svg())
    with open(SYMBOL, "w") as handle:
        handle.write(svg(monochrome=True))


if __name__ == "__main__":
    main()
