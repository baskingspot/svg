#!/usr/bin/env -S uv run --with fonttools==4.60.1
"""Write the fonts of text_test.zig. Their glyphs are rectangles, so that tests
know every pixel. An em has 16 units, as has every advance.
"""

import pathlib

from fontTools.fontBuilder import FontBuilder
from fontTools.pens.ttGlyphPen import TTGlyphPen


def box(width, height):
    pen = TTGlyphPen(None)
    if width:
        pen.moveTo((0, 0))
        for point in ((0, height), (width, height), (width, 0)):
            pen.lineTo(point)
        pen.closePath()
    return pen.glyph()


def write(name, sizes):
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
    font.save(pathlib.Path(__file__).with_name(name))


write("blocks.ttf", {" ": (0, 0), "a": (16, 16), "b": (16, 8), "א": (8, 16)})
write("other.ttf", {"a": (8, 8), "z": (16, 16)})
