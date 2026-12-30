+++
title = "svg"
+++

An SVG renderer in Zig that draws what resvg draws to caller-owned pixels, with no C.

svg parses an SVG file into a `Document` and draws it at any size into pixels you own, with your allocator. The document holds the tree, so one parse can draw at several sizes and from several threads at once. It opens no files and finds no fonts: `Options.loader` and `Options.fonts` supply both.

- [Drawing](#drawing): `Document.parse` reads bytes into a `Document`, and `Document.render` draws it as large as fits into caller-owned pixels in five formats.
- [What it draws](#what-it-draws): shapes, strokes, gradients, patterns, markers, `<use>`, clip paths, masks, blend modes, filters, CSS style sheets, and nested SVG.
- [Text and fonts](#text-and-fonts): `Options.fonts` chooses faces and `Document.Fonts.fallback` covers missing characters; parse turns text into outlines, so render needs no fonts.
- [Images and files](#images-and-files): `Options.loader` gets linked files, `Limits.pixels` bounds them, and the `.image` and `.gzip` build options add raster decoders and compressed input.
- [Conformance](#conformance): draws what resvg 0.51.0 draws; `just score` compares all 1,820 files of its test suite.
- [Limits](#limits): the parse limits, render budgets, and unsupported features that return `error.LimitExceeded` or set `Document.unsupported`.

The [API reference](api/) documents every public symbol.

# Getting started

## Install

Add the package to `build.zig.zon`:

```sh
zig fetch --save https://baskingspot.dev/svg/v0.1.0.tar.gz
```

Then wire the module in `build.zig`:

```zig
const svg = b.dependency("svg", .{ .target = target, .optimize = optimize });
exe.root_module.addImport("svg", svg.module("svg"));
```

`.image = true` adds PNG, JPEG, GIF, and WebP decoders, `.gzip = true` reads gzip-compressed files, and `.text = true` lays out text. All three are off by default, and each adds its own dependencies:

```zig
const svg = b.dependency("svg", .{
    .target = target,
    .optimize = optimize,
    .image = true,
    .gzip = true,
    .text = true,
});
```

svg builds with Zig 0.17.1 or later in the 0.17 series.

## Import it

```zig
const svg = @import("svg");
const Document = svg.Document;
```

`std` has no `svg` namespace, so the import name does not collide. The module exports `Document`. Its nested types include `Document.Options`, `Document.Target`, `Document.Format`, `Document.Limits`, `Document.Loader`, `Document.Fonts`, `Document.Feature`, `Document.ParseError`, and `Document.RenderError`.

## Read the examples

`docs/examples/` is a separate consumer of the package. It has its own `build.zig.zon` with a path dependency on this repository, and `just doc-examples` compiles and runs every example in this guide.

# Drawing

`Document` owns the parsed tree and the size that the file asks for in pixels. `Document.render` scales the tree to fit a target and draws it in the middle. Threads may draw the same document at once.

## Parse a document

`Document.parse(gpa, bytes, options)` reads SVG bytes and returns a `Document`. `bytes` can be gzip-compressed when the build has `.gzip`. The document keeps nothing of `bytes` or of `options`, so both can go away after the call. Call `document.deinit(gpa)` when finished. To reuse memory across documents, pass an arena allocator and reset the arena instead of calling `deinit`.

`Document.width` and `Document.height` are the size that the file asks for, in pixels. `Options.current_color` is `0xAARRGGBB`, by default `0xff000000`, for `currentColor` outside the file. `Options.font_size` is the initial size in pixels, by default `12`, for lengths in `em` and `ex`. `Options.languages` lists the languages that `systemLanguage` can match, by default `&.{"en"}`; a language without a region matches any region.

```zig
var document: Document = try .parse(gpa, bytes, .{
    .current_color = 0xff336699,
    .font_size = 16,
    .languages = &.{ "en", "fr" },
});
defer document.deinit(gpa);
```

`parse` returns `error.InvalidXml` for malformed XML, `error.InvalidSvg` when the root element is not `<svg>`, `error.InvalidSize` for an unusable document size, `error.InvalidGzip` for broken compressed bytes, `error.UnsupportedGzip` when the build lacks `.gzip`, and `error.LimitExceeded` past `Options.limits`.

## Render to pixels

`Document.render(gpa, target)` replaces the target pixels with the document, scaled as large as fits and centered. `Target.pixels` is a mutable byte slice, `Target.width` and `Target.height` are in pixels, and `Target.format` defaults to `.rgba8`. The example draws an 8 x 8 opaque rectangle and leaves `0x33, 0x66, 0x99, 0xff` at the first pixel.

```zig
const Document = @import("svg").Document;

const source =
    \\<svg xmlns="http://www.w3.org/2000/svg" width="8" height="8">
    \\  <rect width="8" height="8" fill="#336699"/>
    \\</svg>
;
var document: Document = try .parse(gpa, source, .{});
defer document.deinit(gpa);
var pixels: [8 * 8 * 4]u8 = undefined;
try document.render(gpa, .{ .pixels = &pixels, .width = 8, .height = 8 });
```

An error leaves `pixels` undefined. Keep a copy of the previous image when a failed render must leave it intact.

## Choose a size and format

`Document.render` accepts width and height up to `Document.side_max` and returns `error.InvalidSize` for zero or a larger side. It returns `error.OutputTooSmall` when `stride` is shorter than `width * Format.bytesPerPixel()` or when `pixels` cannot hold `height` rows. `Target.stride` defaults to the row length, and padding bytes between the row length and `stride` stay untouched.

`Target.format` selects the layout:

- `.rgba8`: straight alpha, four bytes per pixel. This is the default.
- `.rgba8_premul`: premultiplied alpha, four bytes per pixel.
- `.bgra8`: straight alpha, four bytes per pixel.
- `.bgra8_premul`: premultiplied alpha, four bytes per pixel.
- `.a8`: alpha only, one byte per pixel.

`Format.bytesPerPixel` returns `1` for `.a8` and `4` for the others. This example writes alpha into padded rows:

```zig
var alpha: [4 * 8]u8 = undefined;
try document.render(gpa, .{
    .pixels = &alpha,
    .width = 4,
    .height = 4,
    .stride = 8,
    .format = .a8,
});
```

## Check what the file leaves out

`Document.unsupported` is a `Document.Features`, an `EnumSet` of `Document.Feature`. It names what parse left out without failing the whole document. Check it when half an image is worse than none:

```zig
var document: Document = try .parse(gpa, bytes, .{});
defer document.deinit(gpa);
if (document.unsupported.contains(.foreign_object)) return error.ForeignObject;
```

The features are `.foreign_object`, `.vector_effect`, `.text`, and `.image`. [Unsupported features](#unsupported-features) says what sets each.

# What it draws

`Document` draws the static SVG that resvg 0.51.0 draws: shapes, text, images, and the effects around them. CSS style sheets in `<style>` and `style` attributes go through the same cascade, including `!important`, selectors, and `currentColor`.

## Shapes and paint

`path`, `rect`, `circle`, `ellipse`, `line`, `polyline`, and `polygon` fill under `fill-rule` and stroke with `stroke-width`, line caps, joins, `miter-limit`, dashes, and `pathLength`. Paint is a color or a `<linearGradient>`, `<radialGradient>`, or `<pattern>`, including `context-fill` and `context-stroke` on markers and `<use>`. `<use>` reads a definition again with the style and size of its reference. Nested `<svg>` and `<clipPath>` viewports clip their content. Markers, patterns, clip paths, and masks handle references in a circle as resvg does.

## Clipping, masks, and blending

`clipPath` and `mask` multiply coverage, and nested clip paths multiply again. A group with `opacity` gets a layer when its children overlap, so the opacity counts once. `mix-blend-mode` blends against the backdrop, and `isolation: isolate` keeps a group apart.

## Filters

`<filter>` draws every effect of the Filter Effects standard: `feBlend`, `feColorMatrix`, `feComponentTransfer`, `feComposite`, `feConvolveMatrix`, `feDiffuseLighting`, `feDisplacementMap`, `feDistantLight`, `feDropShadow`, `feFlood`, `feGaussianBlur`, `feImage`, `feMerge`, `feMorphology`, `feOffset`, `fePointLight`, `feSpecularLighting`, `feSpotLight`, `feTile`, and `feTurbulence`. CSS filter functions such as `blur()`, `invert()`, and `opacity()` apply in turn. `feImage` shows elements and image files. A missing filter hides its element.

# Text and fonts

Text needs the `.text` build option and `Options.fonts`. Parse lays each text element out with the faces you return, turns glyphs into outlines, and keeps only the paths, so `render` needs no fonts. Without the option or `Options.fonts`, text draws nothing and `Document.unsupported` contains `.text`.

## Choose a face

`Options.fonts` is a `Document.Fonts` value with `select` and an optional `fallback`. `select(context, arena, request)` returns a `Document.Fonts.Face` or `null` to leave the text out. `Face` holds the font `bytes` and a collection `index`, default `0`. The bytes must last until `parse` returns; bytes that come from the `arena` allocator do.

`Request` gives `families` in order with an empty slice when the file names none, `weight` from 1 to 1000 where 400 is normal and 700 is bold, `stretch`, and `slant`. `Family` is `serif`, `sans_serif`, `cursive`, `fantasy`, `monospace`, or `name`. svg sets the `opsz`, `wght`, `wdth`, `ital`, and `slnt` axes from the style and then applies `font-variation-settings`.

`fallback(context, arena, request, character, tried)` gets the missing character and the faces tried so far, and returns another face or `null`. Without `fallback`, a missing character draws the glyph 0 box. A run that a face cannot shape leaves its text out and sets `.text` in `Document.unsupported`.

```zig
const Document = @import("svg").Document;

fn select(
    _: ?*anyopaque,
    _: std.mem.Allocator,
    request: *const Document.Fonts.Request,
) std.mem.Allocator.Error!?Document.Fonts.Face {
    return .{ .bytes = if (request.weight >= 600) bold else regular };
}

var document: Document = try .parse(gpa, bytes, .{
    .fonts = .{ .select = select },
});
defer document.deinit(gpa);
```

`regular` and `bold` are the font bytes for each weight.

## Layout and color

Text covers `textPath`, `tspan`, `tref`, `text-anchor`, `text-decoration`, `letter-spacing`, `word-spacing`, `dx`, `dy`, `rotate`, `textLength`, and `lengthAdjust`. `writing-mode` lays out vertical columns, including the font's `vert` forms, and bidi ordering and script runs split mixed text. A fallback face that has the whole chunk draws all of it, as in resvg. Color glyphs come from the first table that has the glyph, in the order COLR, SVG, sbix, and CBDT.

# Images and files

svg never opens a file. A link inside the document that is a `data:` URI is read from the document, and a `#id` reference stays in the document. Any other link goes to `Options.loader`.

## Load linked files

`Options.loader` has `context` and `load(context, arena, link)`. `link` is the href as written, after entity expansion. Return the bytes or `null` to draw nothing. The bytes must last until `parse` returns; `arena.dupe` owns a copy for that long. After `parse`, the document keeps what it drew, so the returned bytes can go away.

```zig
fn load(
    _: ?*anyopaque,
    arena: std.mem.Allocator,
    link: []const u8,
) std.mem.Allocator.Error!?[]const u8 {
    if (!std.mem.eql(u8, link, "icon.svg")) return null;
    return try arena.dupe(u8, icon);
}

var document: Document = try .parse(gpa, source, .{
    .loader = .{ .load = load },
});
defer document.deinit(gpa);
```

PNG, JPEG, GIF, and WebP images need `.image = true`. Without it, or for a data link of an image type svg does not know, the reference draws nothing and `Document.unsupported` contains `.image`. SVG images do not need the decoder: svg parses the nested document, inherits nothing from the parent, resets `currentColor` to black, and clips it to the `<image>` box. A broken image file draws nothing.

An image at its own size uses the nearest pixel. Otherwise the default is a Mitchell cubic. `image-rendering` picks the filter: `auto`, `optimizeQuality`, and `high-quality` use the cubic, `smooth` uses linear, and `optimizeSpeed`, `crisp-edges`, and `pixelated` sample the nearest pixel.

## Compressed files

With `.gzip = true`, `Document.parse` accepts gzip-compressed bytes, such as a `.svgz` file. `Limits.unpacked` caps the expanded size, by default 64 MiB. Without `.gzip`, top-level compressed bytes return `error.UnsupportedGzip`; malformed compressed bytes return `error.InvalidGzip`. A compressed image inside a document sets `.image` in `Document.unsupported` when the build lacks `.gzip`.

# Conformance

svg targets [resvg](https://github.com/linebender/resvg) 0.51.0. Where SVG leaves a choice or a file gets SVG wrong, it does what resvg does. `just score` draws all 1,820 SVG files of resvg's test suite and compares each with the image resvg keeps beside it. A file passes when the images match within the tolerances in [bench/resvg/README.md](https://github.com/baskingspot/svg/blob/main/bench/resvg/README.md), or when [bench/resvg/excused.txt](https://github.com/baskingspot/svg/blob/main/bench/resvg/excused.txt) gives a reason and an image of ours stands in. The check fails when a listed match stops matching or an excused file stops looking like our image.

## Parser choices

XML must be well formed, and svg refuses a document that an entity closes from outside where resvg accepts it. CSS recovery drops only a declaration or selector that cannot be read, so `;fill:red` still fills. Keywords ignore case, and whitespace may follow a length. Entities nest 10 deep and expand to `Limits.entities`.

## Text differences

Text is divided by script, so Devanagari after a Latin word joins. A position in the middle of a letter and its marks, or of an emoji, does nothing instead of tearing them apart. A font with an `opsz` axis sets the underline position at the text size, where resvg uses the default. Vertical text follows Unicode `Vertical_Orientation`, and differs from resvg on small kana, the corner of the comma and full stop, and the next line after `dx` moves a vertical line to the right.

## Image and structure differences

An SVG image is clipped to its `<image>` box, as SVG asks and browsers do, where resvg lets it draw outside. A broken image file draws nothing, even where resvg shows the readable part of a JPEG. An animation shows its first frame. Color profiles and EXIF orientation are ignored, as in resvg.

## Effect differences

Where the hue, saturation, and luminosity blend modes leave the range, svg follows the standard and resvg cuts off negative channels. A mask or clip path reused in another viewport keeps the viewport in its key, where resvg keys it by id alone. A pattern does not pass `context-fill` into its content, where resvg passes what its first user has. Results stay 8-bit in the space they were made in, as in resvg, so two correct renderers can differ by 13 of 255 after the way back to sRGB.

# Limits

Parsing and rendering are bounded. A file that passes a limit returns `error.LimitExceeded` instead of a partial result. A render error leaves the target pixels undefined.

## Bound a parse

`Options.limits` is a `Document.Limits` value. Each field counts one kind of work during `parse`, and a value over the limit returns `error.LimitExceeded`:

- `elements`: elements in the document, by default 1,000,000.
- `attributes`: attributes on one element, by default 256.
- `entities`: bytes that entities expand to, by default 8 MiB.
- `style`: steps to compare style selectors with elements, by default 268,435,456.
- `nodes`: elements drawn, by default 1,000,000. A reference counts once for each time it is read, and long text, paths, and dashed strokes count as several elements.
- `depth`: elements and references inside each other, by default 256; it also bounds the drawing stack.
- `pixels`: pixels of all images, by default 67,108,864.
- `unpacked`: bytes that a compressed SVG expands to, by default 64 MiB.

```zig
var document: Document = try .parse(gpa, bytes, .{
    .limits = .{ .nodes = 10_000, .depth = 64, .pixels = 4 << 20 },
});
defer document.deinit(gpa);
```

An SVG image shares the limits of the document around it, with no second budget.

## Bound a render

`Target.work_max` and `Target.memory_max` bound one `render`. Both are optional, and `null` uses the default.

- `work_max`: about how many pixels and edges to draw in all. The default is 1,073,741,824 plus 1,024 times the target area. Past it, `render` returns `error.LimitExceeded`.
- `memory_max`: bytes that render may hold at one time. The default is 1 GiB plus 64 layers as large as the target. Past it, `render` returns `error.LimitExceeded`.

```zig
var pixels: [64 * 64 * 4]u8 = undefined;
try document.render(gpa, .{
    .pixels = &pixels,
    .width = 64,
    .height = 64,
    .work_max = 10_000_000,
    .memory_max = 16 << 20,
});
```

## Unsupported features

`Document.unsupported` is a set of `Document.Feature`. Each value names what parse left out:

- `.foreign_object`: the file has a `<foreignObject>`, which draws nothing.
- `.vector_effect`: a stroke has a `vector-effect` other than `none`; the stroke draws without the effect.
- `.text`: text was left out. This happens without the `.text` build option, without `Options.fonts`, for a font that fails to open or shape a run, or for a glyph that the font cannot draw.
- `.image`: an image was left out. This happens without the `.image` build option, for a data link of an image type svg does not know, or for a compressed image without `.gzip`.

Animation and scripts are ignored, and have no `Document.Feature` value. `Document.side_max` names the largest target side that `render` accepts, 67,108,863; a side of zero or above it returns `error.InvalidSize`.
