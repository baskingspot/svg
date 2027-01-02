# Design notes

Moved from Framezero, whose apps draw desktop icons with svg. Strokes are
in the [raster notes](https://github.com/baskingspot/raster/blob/main/docs/slop/design.md).

## Scope

Draw what resvg 0.51.0 draws, with the same choices where SVG leaves one open or
a file gets it wrong. Its test suite gives each file an expected image, so
[the score](../../bench/resvg/README.md)
decides what is right. Where resvg's image is no goal,
[a list](../../bench/resvg/excused.txt) says why, and the score compares with an
image of ours instead, so that every file of the suite can show a regression.

[`Document`](../../src/Document.zig) is the one interface for icons and for large
files. A separate one for icons would have to repeat all of SVG or answer
differently. `Document.unsupported` names what a file uses that we do not draw,
so a caller can fall back to something else instead of showing half an icon.

svg opens no files. The caller passes `Options.loader` for links that leave the
document and `Options.fonts` for text.

The score forgives small differences along edges. [`just campaign`](../../src/search_test.zig)
does not. It makes files from geometry it already knows, paints that in floating
point without any code of ours, and compares every pixel. It also damages the
files, which may fail but must leave the output alone.

## From a file to pixels

Four steps each need only the result of the one before:

1. [`Elements`](../../src/Elements.zig) reads the XML into a tree and applies the
   cascade. Selectors match against this tree, because `+` and `:first-child`
   also see elements that SVG does not know, and none that `<use>` repeats.
   Values stay text, since the same element inherits different ones in
   different places.
2. [`Builder`](../../src/Builder.zig) walks the elements from the top down. It
   inherits styles, follows references and resolves lengths. An element that
   `<use>` repeats is read again with another parent, instead of copied.
3. [`Tree`](../../src/Tree.zig) is what remains: groups and paths in user units,
   with nothing left to look up. A symbol, a nested `<svg>` and a `<switch>` are
   only groups there. The document keeps this tree alone and frees the rest.
4. [`Renderer`](../../src/Renderer.zig) draws the tree to
   [layers](../../src/Layer.zig) at any size. It does not change the tree, so
   threads can draw the same document at once.

We considered drawing while reading, as an earlier renderer for icons did. It needs no
tree, but a box that depends on later children, such as that of a group with a
clip path, means reading ahead, and drawing at a second size means reading
everything again.

A definition inherits from where it stands and not from what refers to it, so
Builder goes down to it again from the closest ancestor that it knows. Gradients
and clip paths in user units are kept for the next reference, as long as the
viewport for percentages is the same. A gradient that fills the box of the
element around a `<use>`, through `context-fill`, waits until all of that
element is there.

## Layers

Every transform leads to the pixels of the canvas, whichever layer they are on.
A layer is only a window on them. A group therefore looks the same on a layer of
its own, and later features can draw any group into one with `Renderer.content`.

A layer covers the pixels that its group can reach within the canvas and its
clip path. Three kinds of group need none, unless they blend:

- One that draws a single color or gradient, since nothing in it overlaps. Its
  opacity and clip path apply to that.
- One whose clip path is a rectangle along pixel edges, as most viewports are.
  It only makes the area smaller.
- One without opacity whose clip path covers no pixel in part.

Otherwise two children that share a pixel at the edge of a clip path would each
let some of the background through.

Shapes in a clip path add up as if drawn over each other, and clip paths inside
each other multiply, both as in resvg. Icons that Cairo exported clip shapes to
their own outline, which makes those edges a little too light. Taking the smaller
coverage instead would fix them and differ from resvg.

Layers have 8 bits per channel and are premultiplied, as in resvg. Gradients
keep floats until a pixel is drawn. Gradients in linearRGB get more stops until
mixing between them in sRGB is within half a level, so drawing needs no powers.
We evaluate a gradient at the center of each pixel, instead of from a table of
its colors as Cairo does. That keeps a hard edge between two stops sharp and
needs no memory.

The tree keeps the points of a path as 32-bit floats, as resvg does, and
transforms as 64-bit ones. So a path 500,000 units from the corner has steps of
1/32 of a unit, which shows only if such a file is also magnified.

`render` draws to a layer of its own and converts that at the end. This costs a
copy, but errors leave the caller's pixels alone, and there is one format to
draw in.

## Masks

A mask becomes coverage, one byte per pixel, like a clip path. The two multiply,
and the rules above then say whether the group needs a layer. Its content is
drawn to a layer that is freed before the next mask in a chain, so only masks
inside the content of others add up in memory.

resvg reuses a mask or clip path by its id alone, even in another viewport where
its percentages mean something else. We compare the viewport too.

## Circles

Masks, patterns, markers and clip paths can refer to each other in a circle, and
one reference in it has to do nothing. Choosing the one that closes the circle
while drawing would make the result depend on which definition is used first.
[`Cycles`](../../src/Cycles.zig) instead follows all definitions once in document
order, as resvg does, and always leaves out the same one. It records pairs of
definitions and not elements, because which ones are open depends only on where
the search is, not on the element that refers to the next. `Builder.isCircular`
answers for the definition in `State.within`. The search starts with the first
reference from inside a definition, so most files never pay for it.
The search leaves out filters. `feImage` refers to elements that also draw on
their own, and resvg takes the filter from them there too, so a pair of
definitions cannot say which reference to leave out. FilterBuilder keeps a set of
those elements. Any other circle through a filter, and a clip path in a clip
path, is cut where drawing meets it.

## Markers

A marker becomes one group per vertex. The groups share their children, so a long
path costs one read of the marker, but each one counts as if it were read again,
since drawing visits it again. Only a gradient or pattern that the marker takes
from the path forces a new copy per vertex, because it stays in place while the
marker moves. The clip path of a marker goes away when its content fits.

[`vertices`](../../src/vertices.zig) finds the directions of a path in a fixed
number of passes and keeps them for the next reference to the same path.

## Patterns

[`Tile`](../../src/Tile.zig) draws one tile to a layer and takes each pixel from
there, as resvg does. The tile has a whole number of pixels per side, so that
copies meet without a seam. Drawing the content again for each copy would be
sharper when tiles are turned, but a small tile would repeat it millions of times.
A tile below half a pixel draws nothing.

Where the pixels of the tile are as large as those of the canvas and nothing is
turned, the nearest one counts, which keeps edges sharp. Otherwise we mix 16 of
them with the filter that resvg uses. A tile larger than what shows of it is only
drawn in part, so its size does not matter for memory. Tiles have at most about
2,000 pixels per side, and larger ones get coarser.

A pattern does not pass `context-fill` on to its content, because its tile does
not depend on who uses it. resvg passes on what its first user has.

## Blending

`mix-blend-mode` always gets a layer, and
[the functions of `feBlend`](../../src/filter/blend.zig) put it on the one below.
A group that contains blending needs a layer too if it has an opacity, clip path,
mask, `isolation` or blend mode, because its content must not see what is below
the group. `Tree.Group.blends` records that, and passes through groups that only
have a transform. A nested `<svg>` that clips counts as such a group, as in resvg.

Where the modes that keep a color's hue, saturation or luminosity leave the
range, we follow the standard. resvg cuts off negative channels there.

## Images

[`Picture`](../../src/Picture.zig) finds what a link leads to and adds it to the
tree, for `<image>` and `<feImage>`. Whatever type a link names, the bytes
decide how to read it, because that type is often wrong. A `data:` link of a type
that resvg does not know draws nothing.

`parse` reads the size of an image and copies its file. The document then needs
neither the link nor the loader. `render` decodes the images that show, once each,
and frees them at the end, so threads can still draw a document at once. A file is
much smaller than its pixels, and many images never show at all: one Adwaita icon
hides nine of them, which took 17 MB. The price is that each `render` decodes
again. An animation shows its first frame. We ignore color
profiles and the orientation in EXIF data, as resvg does. A broken file draws
nothing, even where resvg would show the part of a JPEG that it could read.

An SVG image is a document of its own, and its tree becomes a group in the tree
around it. It inherits nothing, and `currentColor` in it is black. It loads no
files, as SVG and resvg have it, so it cannot contain itself. We clip it to its
box, as SVG asks and browsers do. resvg lets it draw outside.

[`Image`](../../src/Image.zig) samples pixels as resvg does: Mitchell and
Netravali's cubic by default, and the closest pixel for an image in its own size,
which the cubic would blur. An image that shrinks a lot looks rough, since the
cubic looks at 16 pixels however many there are to a pixel of the canvas. An
average over all of them would look better and differ from resvg.

The decoders are most of a small binary, and icons need none. They are behind the
build options `image` and `gzip`, and a build without them fetches nothing.
`Document.unsupported` then has `image` if a file needs one, and a compressed
document fails with `error.UnsupportedGzip`.

## Memory

`render` draws straight into the caller's pixels and converts them at the end, as
resvg does. An error leaves them undefined. A canvas of its own would keep the old
image, but takes four bytes per pixel, most of the memory of a normal file, for an
image that success replaces anyway. Only `.a8` and rows with padding take one.

Shapes are rasterized and blended row by row, so their coverage takes one row of
memory. Only clip paths and masks keep all of theirs.

Blending works on eight pixels at a time and rounds once, to the nearest level.
Avoid `@round` and `@floor` in such loops: x86-64 without SSE4.1, for which most
programs are built, has no instruction for them and calls a function per number.

Everything uses the caller's allocator. `parse` allocates in arenas and `render`
frees in the opposite order, so a fixed buffer works for both. To reuse memory
from one icon to the next, a caller passes an arena and resets it. An interface
of our own for that would do no more. raster's `GrowingScratch` takes what each
path needs and keeps it for the next one, so small icons stay cheap and images
have no fixed limit.

## Text

`parse` lays text out and keeps only the outlines, as paths in the tree. So the
document needs no font later, and clip paths, masks and all else treat text like
shapes. The price is that text of a variable font has the optical size that the
file names, not the one at which it is drawn, as in resvg.

[`TextBuilder`](../../src/TextBuilder.zig) turns a text element into chunks, which
start at an absolute position, and spans with one style.
[`Paragraph`](../../src/Paragraph.zig) gives the glyphs of a chunk.
[`Typefaces`](../../src/Typefaces.zig) keeps what the caller chose and the fonts
it opened, one for each place on their axes. The packages font and text do the
rest: shaping, outlines, and the order of letters from right to left.

The caller chooses fonts, through [`Fonts`](../../src/Fonts.zig), since only it
knows which there are. It gets the whole request, not a family at a time,
because an exact weight in the second family can be better than none in the
first, and that is a matter of taste. svg never guesses a font: without a face,
text is left out, as it is in a browser without fonts.

A chunk is shaped as a whole, once per font in it. A letter can change its form
because of one in the next span, so shaping span by span would tear Arabic
apart. Each span then takes the clusters that start in it. If a font lacks a
character, the caller names another. One that has all of the chunk then draws all
of it, as in resvg, so that words do not mix fonts more than they must. Else it
fills the gaps.

These choices are resvg's, even where a browser differs:

- A gradient on a span fills the box of the whole text, which comes from the
  heights of the fonts and not from the letters.
- `lengthAdjust` stretches the gaps between letters once more, with the letters.
- `dx`, `dy` and `rotate` skip characters that `display` hides, but `x` and `y`
  count them.
- Letters on a path are up to half a pixel off, because the search along a curve
  ends there. An exact search makes 28 files of the suite differ, by as much as
  one sees when the images flicker. The search itself is cheap either way.

Three are not. resvg shapes all text in one direction in the script of its first
letter, so Devanagari after a Latin word does not join. We divide it by script. A
position in the middle of a letter and its marks, or of an emoji, does nothing,
where resvg tears them apart. And a font that follows the size of the text
(`opsz`) gives us the place of an underline at that size, where resvg takes it at
the default.

[`ColorGlyph`](../../src/ColorGlyph.zig) turns a glyph with colors into a picture,
like that of an `<image>`, and the font keeps it for the next time. The layers of
a COLR table are written as an SVG document and read again. That is a detour, but
it needs no second way to paint, and the limits and tests of documents hold. resvg
does the same, so what SVG cannot say is missing in both: sweep gradients draw
nothing, and modes such as `src_in` blend normally. Emoji are shaped apart from
the text around them, since a font for Arabic rarely has any and a font for emoji
has no Arabic.

Vertical text (`writing-mode`) is laid out from left to right and then turned by
90 degrees, as in resvg, which turns each upright letter back. So lists, anchors,
lines and paths need little code of their own. What stands upright comes from
Unicode's Vertical_Orientation, for a letter with its marks. A run ends where that
changes, and upright runs are shaped with the font's `vert` forms. Brackets and
dashes without such a form lie on their side.

The font package has no vertical shaping, and here it would add little: vertical
metrics move a column by a few hundredths of an em. Upright runs are shaped a
second time without `vert`. That tells which letters have no form of their own,
and where marks go, because Noto Sans CJK moves them with `vert` by a whole em, as
only lines that really go down need it.

Two things differ from resvg. It puts small kana on their side, and the comma and
full stop in the wrong corner. And after `dx` moves a vertical line to the right,
resvg starts the next one as far to the left.

## Limits

A small file can ask for endless work, so all of it is counted. `Options.limits`
bounds what `parse` does and `work_max` what `render` does. Beyond them they
return `error.LimitExceeded` instead of a partial image. The defaults are far
above any real file and end after seconds.

References multiply everything, so `limits.nodes` counts each element as often as
it is read. One with long text, a long path or many dashes counts as several.
A definition that is kept for the next reference also keeps how deep it goes, since
`limits.depth` bounds the stack that drawing needs as well as that of reading.
Selectors have a budget of their own, one unit per comparison and byte.
The class index skips rules only if a class is the first test on the element.
For `rect.x`, a different tag costs one comparison and no class bytes.
For `.x`, the index can charge the full cost of a miss without a comparison.
A bit per rule keeps the cascade order even if a class occurs twice.

`render` counts pixels, edges, and visits to nodes. Blended pixels count four
times, and those from a tile 4 or 16 times, about as long as they take. An edge
counts as 16 pixels for itself and for each row it crosses. The default grows
with the image, because so does the work of a normal file.

Layers inside each other add up, so 255 nested groups with an opacity could ask
for 4 GiB. [`Memory`](../../src/Memory.zig) therefore bounds what `render` has
allocated at a time, through the allocator that everything in it uses. New
features take part without counting anything, as long as they allocate with the
renderer's `gpa`. The default is 1 GiB, because one result of a filter can be 25
times as large as the image, and 64 layers of the image's size.

Images have two budgets more, because a file of a few kilobytes can expand to
gigabytes: `limits.pixels` for all images of a document and `limits.unpacked` for
what comes out of gzip. Broken files count too. An SVG image takes all it uses
from the limits of the document around it, or a file with a thousand of them
could do a thousand times the work. A JPEG file may go over its pixels only 100
times. Drawing a pixel of an image costs 3 to 15 units more, which is how much
longer it takes: the cubic reads 16 pixels.

`render` decodes images, so their pixels count toward `memory_max`, and toward
`work_max` as four each. Bitmaps in fonts are decoded by `parse`.

Text counts toward `limits.nodes` by what takes time or memory: characters, which
need about 500 bytes each during layout, each time a font shapes them, opened
fonts and the points of outlines. Outlines matter most, because one letter in the
file repeats all points that it has in the font.

A path that breaks into too many dashes draws nothing, as in resvg. resvg stops
at a million of them. We stop after about as much work, which can be fewer
dashes where each crosses many rows.

## Parsers

[xml.zig](../../src/xml.zig), [css.zig](../../src/css.zig) and
[value.zig](../../src/value.zig) read what resvg 0.51.0 reads, since a file
should draw the same. That includes answers of resvg that the standards do not
give: a percentage as the alpha of `rgb()` is an error, and a shadow with a
negative blur does not blur. Every file, sheet and value in resvg's test suite
reads the same.

Differ where resvg loses something that a file plainly means. One declaration or
selector that cannot be read drops only itself, as CSS asks, so `;fill:red`
still fills. Keywords count in any case, and white space may follow a length.

Refuse XML that is not well formed even where resvg accepts it, such as an
entity that closes an element from outside it. Text is copied only when it holds
an entity or a character to normalize, so an icon costs little. Entities nest
ten deep and expand to 8 MiB, and matching selectors spends a budget that the
caller sets, because small files can ask for endless work.

## Filter effects

[filter.zig](../../src/filter.zig) knows pixels, not elements, so the caller
resolves names, units and defaults before it calls. It follows the Filter
Effects standard, and resvg where the two differ or the standard leaves it open.
Do not read or port filtra, resvg's library, whose license is not ours. Compare
pictures instead.

- Keep results as 8-bit pixels in the space they were made in, as resvg does.
  Dark colors in linearRGB have few steps, so two correct renderers can differ
  by 13 of 255 after the way back to sRGB. More bits would cost two to four times
  the memory.
- Blur with Deriche's recursive filter instead of the standard's three boxes,
  which come out too narrow: 5.5 pixels where 6 are asked for. Its time does not
  depend on the deviation, and the layer needs no margin. Add a trace to its
  sums, since they otherwise fade into denormal numbers in an empty part of the
  layer, which took 15 times as long.
- Take the minimum or maximum over a window by van Herk's method, whose time
  does not depend on the radius either. Leave the picture alone if one of the
  radii is zero, as resvg does.
- Draw the noise of SVG 1.1. The newer standard draws other random numbers when
  a vector is longer than 1, but resvg does not.
- Smooth the edge of a spot light's cone over one pixel, which matches resvg.
- Repeat a tile at the size of its input's subregion even where the filter's
  region cuts it, and leave the cut part empty.
- Count memory and work before drawing, and skip effects whose result nothing
  uses. A file can ask for any number of effects, octaves or kernel entries.

[FilterBuilder.zig](../../src/FilterBuilder.zig) reads filters into the tree, and
[effects.zig](../../src/effects.zig) scales them to pixels.

- The tree keeps an effect as filter.zig has it, with lengths in user units, so
  that there is one list of effects instead of three. Only `feImage` differs,
  because its content is a group until the size is known.
- Draw a filtered group upright at its final size, filter it, and only then turn,
  skew or mirror it. Effects work along the group's own axes, and a blur or a
  light has no other meaning. Sampling the result makes it a little softer, as in
  resvg.
- The layer holds the whole region of the filter, even outside the image, since
  an offset or blur brings that in. It ends at twice the size of the image on
  each side, as in resvg.
- Layers and results of filters that exist at once count toward `memory_max` like
  all others. A filter inside a filter inside a filter needs all of theirs.
- An element whose filter shows it again through `feImage` goes without that
  filter.
