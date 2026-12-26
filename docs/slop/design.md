# Design notes

Moved from Framezero, whose apps draw desktop icons with this renderer. Strokes are
in the [raster notes](https://github.com/baskingspot/raster/blob/main/docs/slop/design.md).

## Scope

Keep [SVG](../../src/root.zig) independent of icon lookup. A bounded
subset of fills, strokes and gradients shares `raster` with fonts and lets
applications render their own bytes without linking an XML or graphics
library. This leaves some themes incomplete. Files falls back per icon, and a
separate [resvg comparison](../../bench/README.md) measures coverage and alpha
error. The subset covers what icon themes contain besides their shapes. Skip
definitions, titles, hidden elements, editor data and text between elements, and
refuse a file only where it uses one. Read rules for a single class, since KDE's
themes color icons with them. Where a style sheet follows a shape that uses a
class, start over with its rules. An icon may have four sheets. Follow the
file's own colors, as librsvg does, instead of replacing them with the
desktop's, as KDE does. A mask has none. Draw a path up to the first mistake in
it, as the standard asks, and refuse one that is too large.

These are the distinct icons that draw at 48 pixels, of six themes in Debian.
Solid fills alone drew 60,584 of the 83,583:

| Theme      | Symbolic |    Of |  Color |     Of |
| ---------- | -------: | ----: | -----: | -----: |
| Breeze     |      499 |   499 | 13,330 | 13,360 |
| Papirus    |    1,269 | 1,269 | 49,098 | 49,107 |
| elementary |      596 |   596 |  1,680 |  1,708 |
| Yaru       |      824 |   828 |    337 |    347 |
| Deepin     |      604 |   667 |  2,715 | 14,444 |
| MATE       |      453 |   454 |    235 |    304 |

An icon drawn wrong is worse than one refused, so we compared each one with
librsvg. What remains would cost more code than its icons are worth. Filters,
which are blurred shadows in 8,468 of Deepin's icons, need a blur and a chain
of surfaces. Images in 3,227, nearly all Deepin's too, need a PNG decoder. Of
the 30 that Breeze lacks, 19 have a filter, most of them a single blur, and 8
have text.

## References, gradients, groups and clips

Follow `<use>` by reading the document again from the element it names, instead
of building a tree. The first reference records where the elements with an id
start, up to 1,024 of them, so other icons keep their speed. References nest
four deep, which also ends circles.

Bound the work of an icon by the edges it draws, 262,144 in all. Breeze and
Papirus put whole maps and screenshots into one path of up to 2,968 commands and
6,793 edges at 64 pixels, so one path has room for 3,072 and 8,192. References
could repeat such a path hundreds of times, so a limit on shapes alone no longer
bounds the time. A shape, reference or layer counts as 800 edges at least, which
allows 327 of them. Every four pixels that an edge goes down count as one more,
or a small file could repeat a path of long edges for seconds. None of 14,832
installed icons comes near. The canvas keeps the smaller scratch storage for its
paths.
Matching classes with style sheets draws no edges, so it has its own limit of
32 MiB of sheets and names to compare. Finding what a gradient stop or a
clip path inherits reads the document again, which counts as one edge per 64
bytes.

Evaluate a [gradient](../../src/Gradient.zig) at the center of each pixel a
shape covers, instead of caching a table of its colors as Cairo does. That keeps
a hard edge between two stops sharp and needs no storage that outlives the
shape. An icon pays for the pixels under its gradients, and one without them
pays nothing. Refuse what renderers or versions of the standard answer
differently, such as a linear gradient without length or a focus on the circle's
edge, and the defaults that depend on the viewport, which icons do not use.

Paint a group with an opacity on a layer and then put the layer on what lies
below, since children that overlap must not show through each other. The same
holds for a shape whose stroke covers part of its fill. Any other shape
multiplies its opacity into its colors, which needs no layer. Scratch storage
has room for one layer at the largest side of 256 pixels, four at 128 and so on.
That adds 256 KiB. Of 2,093 icons only 11 nest two groups with an opacity, so
refuse deeper ones. Each layer counts like a shape, because an empty one costs
as much time as a full one.

Apply a clip path to the coverage of each shape, as Cairo does, or to a layer
when its element ends. That needs one byte per pixel for each clip path inside
another, and no layer. Another 64 KiB holds one at the largest side and 16 at
64 pixels. Take the smaller coverage where the edge of a clip path crosses a
pixel, since icons exported by Cairo clip shapes to their own outline and a
product would make that edge too light. Refuse units of the shape's box, which
no icon we found uses. A reference to a clip path, mask or filter that is not
there does nothing, as in browsers.

A definition inherits from where it stands, not from what refers to it. That
matters for the clip rule in a clip path and for currentColor in a stop. Read
the document again up to the definition when one of them asks, instead of
keeping the styles of all of them.
