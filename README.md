# svg

An SVG renderer in Zig that draws what [resvg](https://github.com/linebender/resvg) draws to caller-owned pixels, with no C.

It draws icons as well as large files, at any size, with your allocator. An error leaves the output as it was.

```zig
const Document = @import("svg").Document;

var document: Document = try .parse(gpa, bytes, .{ .current_color = 0xff336699 });
defer document.deinit(gpa);
var pixels: [24 * 24 * 4]u8 = undefined;
try document.render(gpa, .{ .pixels = &pixels, .width = 24, .height = 24 });
```

This project is incubating. It is unstable and its API will change, so pin a commit.

## What is in it

- `Document.parse` reads a file. You can then draw it many times, from several threads at once.
- `Document.width` and `height` are the size that the file asks for, in pixels.
- `Document.render` draws the file as large as fits, in the middle. `format` is straight or premultiplied RGBA or BGRA, or `.a8` for only alpha, such as for an icon you tint when you draw it.
- `Document.unsupported` names what the file uses that was left out. Check it if half an image is worse than none.
- `Options.loader` gets the files that a document links to. svg opens none itself.
- `Options.fonts` chooses the fonts for text. svg does not look for any either, so without it all text is left out.
- `Target.in_place` saves memory by drawing straight into your pixels. An error then leaves them half drawn.
- `Options.limits`, `Target.work_max` and `Target.memory_max` bound what a file from a stranger can cost.

It draws shapes, strokes, gradients, patterns, markers, `<use>`, nested files, clip paths, masks, blend modes, filters, images and text, also vertical and with emoji, with style sheets inside the file.

To draw many small files, pass the allocator of an arena and reset it after each one.

Not implemented:

- `<foreignObject>` and `vector-effect`. `Document.unsupported` names them.
- Animation and scripts.

## Install

```sh
zig fetch --save git+https://github.com/baskingspot/svg
```

```zig
const svg = b.dependency("svg", .{ .target = target, .optimize = optimize });
exe.root_module.addImport("svg", svg.module("svg"));
```

PNG, JPEG, GIF and WebP images need a decoder, and so do compressed files (`.svgz`). Text needs a shaper. All are off by default. Pass `.image = true`, `.gzip = true` or `.text = true` to `b.dependency` to have them.

To draw text, give `parse` a font for each request:

```zig
fn select(_: ?*anyopaque, _: Allocator, request: *const Document.Fonts.Request) Allocator.Error!?Document.Fonts.Face {
    return .{ .bytes = if (request.weight >= 600) bold else regular };
}

var document: Document = try .parse(gpa, bytes, .{ .fonts = .{ .select = select } });
```

svg builds with Zig 0.17. It depends on [raster](https://github.com/baskingspot/raster).

## Work on it

Direnv loads the dev shell, and `just ci` runs what CI runs.

`just score` compares the renderer with resvg on resvg's own test suite, which it downloads first. `just campaign` compares many seeded files with pixels painted from their geometry, and `just campaign -Dseed=42` replays one. [`bench/README.md`](bench/README.md) describes the comparisons with resvg and librsvg.

## License

MIT. See `LICENSE`.
