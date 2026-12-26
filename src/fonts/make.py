#!/usr/bin/env -S uv run --with fonttools==4.60.1
"""Write the fonts of text_test.zig. Their glyphs are rectangles, so that tests
know every pixel. An em has 16 units, as has every advance.
"""

import pathlib

from fontTools.colorLib import builder
from fontTools.fontBuilder import FontBuilder
from fontTools.ttLib import newTable
from fontTools.pens.ttGlyphPen import TTGlyphPen


def box(width, height):
    pen = TTGlyphPen(None)
    if width:
        pen.moveTo((0, 0))
        for point in ((0, height), (width, height), (width, 0)):
            pen.lineTo(point)
        pen.closePath()
    return pen.glyph()


def colors(font):
    """`c` and `d` share an SVG document. `e` is a gradient under a smaller box."""
    font.setupCPAL([[(1, 0, 0, 1), (0, 0, 1, 1)]])
    linear = {
        "Format": 4, "ColorLine": {"ColorStop": [(0.5, 0), (0.5, 1)], "Extend": "pad"},
        "x0": 0, "y0": 0, "x1": 16, "y1": 0, "x2": 0, "y2": 16,
    }  # fmt: skip
    box = {"Format": 10, "Glyph": "uni0065", "Paint": linear}
    solid = {"Format": 2, "PaletteIndex": 1, "Alpha": 1}
    small = {"Format": 14, "dx": 0, "dy": -8, "Paint": {"Format": 10, "Glyph": "uni0065", "Paint": solid}}
    both = {"Format": 32, "SourcePaint": small, "CompositeMode": "src_over", "BackdropPaint": box}
    font.font["COLR"] = builder.buildCOLR({"uni0065": both}, version=1)
    table = font.font["SVG "] = newTable("SVG ")
    text = (
        "<svg xmlns='http://www.w3.org/2000/svg'><g fill='red'><path id='glyph1' d='M0-16h16v16h-16'/></g>"
        "<path id='glyph2' d='M0-8h16v8h-16' fill='blue'/></svg>"
    )
    table.docList = [(text, 1, 2)]


def write(name, sizes, finish=lambda font: None):
    names = {".notdef": (4, 4)} | {f"uni{ord(c):04X}": size for c, size in sizes.items()}
    font = FontBuilder(16)
    font.setupGlyphOrder(list(names))
    font.setupCharacterMap({ord(c): f"uni{ord(c):04X}" for c in sizes})
    font.setupGlyf({glyph: box(*size) for glyph, size in names.items()})
    font.setupHorizontalMetrics({glyph: (16, 0) for glyph in names})
    font.setupHorizontalHeader(ascent=16, descent=0)
    font.setupOS2(sxHeight=8, yStrikeoutPosition=8)
    font.setupPost(underlinePosition=-8, underlineThickness=16, keepGlyphNames=False)
    font.font["head"].created = font.font["head"].modified = 0
    font.font.recalcTimestamp = False
    finish(font)
    font.save(pathlib.Path(__file__).with_name(name))


write("blocks.ttf", {" ": (0, 0), "a": (16, 16), "b": (16, 8), "א": (8, 16)})
write("other.ttf", {"a": (8, 8), "z": (16, 16)})
write("colors.ttf", {"c": (0, 0), "d": (0, 0), "e": (16, 16)}, colors)
