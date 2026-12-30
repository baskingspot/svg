<h1>
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/static/logo-dark.svg">
    <img src="docs/static/logo.svg" alt="svg" height="48">
  </picture>
</h1>

An SVG renderer in Zig that draws what resvg draws to caller-owned pixels, with no C.

svg parses an SVG file into a `Document` and draws it at any size into pixels you own, with your allocator. The document holds the tree, so one parse can draw at several sizes and from several threads at once. It opens no files and finds no fonts: `Options.loader` and `Options.fonts` supply both.

```zig
const Document = @import("svg").Document;

var document: Document = try .parse(gpa, bytes, .{});
defer document.deinit(gpa);
var pixels: [24 * 24 * 4]u8 = undefined;
try document.render(gpa, .{ .pixels = &pixels, .width = 24, .height = 24 });
```

Before 1.0 the API can change, so pin a commit. An error leaves the target pixels undefined, and `Document.unsupported` names what a file uses that svg leaves out.

## What is in it

- [Drawing](https://baskingspot.dev/svg/#drawing): `Document.parse` reads bytes into a `Document`, and `Document.render` draws it as large as fits into caller-owned pixels in five formats.
- [What it draws](https://baskingspot.dev/svg/#what-it-draws): shapes, strokes, gradients, patterns, markers, `<use>`, clip paths, masks, blend modes, filters, CSS style sheets, and nested SVG.
- [Text and fonts](https://baskingspot.dev/svg/#text-and-fonts): `Options.fonts` chooses faces and `Document.Fonts.fallback` covers missing characters; text needs the `.text` build option, and parse turns it into outlines so render needs no fonts.
- [Images and files](https://baskingspot.dev/svg/#images-and-files): `Options.loader` gets linked files and `Limits.pixels` bounds them; `.image` and `.gzip` add raster decoders and compressed input.
- [Conformance](https://baskingspot.dev/svg/#conformance): draws what resvg 0.51.0 draws; `just score` compares all 1,820 files of its test suite.

Not implemented:

- `<foreignObject>` and `vector-effect` are left out; `Document.unsupported` contains `.foreign_object` or `.vector_effect`.
- Animation and scripts are ignored.
- Text needs `.text = true` and `Options.fonts`; without either, or for a font that cannot shape a run, `Document.unsupported` contains `.text`.
- PNG, JPEG, GIF, and WebP images need `.image = true`; without it, `Document.unsupported` contains `.image`.
- Gzip-compressed files need `.gzip = true`; without it, `Document.parse` returns `error.UnsupportedGzip`.
- `Options.limits`, `Target.work_max`, and `Target.memory_max` return `error.LimitExceeded` past their bounds; a zero target side or one above `Document.side_max` returns `error.InvalidSize`.

## Install

```sh
zig fetch --save https://baskingspot.dev/svg/v0.1.0.tar.gz
```

Add the module in `build.zig`:

```zig
const svg = b.dependency("svg", .{ .target = target, .optimize = optimize });
exe.root_module.addImport("svg", svg.module("svg"));
```

PNG, JPEG, GIF, and WebP images need `.image = true`, gzip-compressed files need `.gzip = true`, and text needs `.text = true`. All three are off by default, and each adds its own dependencies. Pass them to `b.dependency`, for example `.text = true`.

svg builds with Zig 0.17.1 or later in the 0.17 series.

## Documentation

- The [guide](https://baskingspot.dev/svg/) covers drawing, text and fonts, images and files, conformance, and limits.
- The [API reference](https://baskingspot.dev/svg/api/) documents every public symbol.
- [`docs/examples/`](docs/examples/) is a separate consumer of the package. `just doc-examples` compiles and runs the guide's examples.

## Work on it

```sh
just ci
```

Direnv loads the dev shell from `.envrc`, which provides the toolchain and the site tools. `just` lists the recipes, and `just ci` runs what CI runs. `just score` compares the renderer with resvg on its test suite, which it downloads first. `just campaign` compares seeded files with pixels painted from their geometry. `just doc-examples` runs the guide's examples, `just guide` serves the guide with live reload, and `just doc` builds the site into `zig-out/site/svg/`.

## License

MIT. See [`LICENSE`](LICENSE). The logo files in `docs/static/` are baskingspot marks and are not covered by it. See [`docs/static/LICENSE`](docs/static/LICENSE).

## How it's made

Built with LLM assistance. [How, in detail](https://github.com/baskingspot/.github/blob/main/docs/AI.md).

<a href="https://github.com/baskingspot"><img src="https://raw.githubusercontent.com/baskingspot/.github/main/brand/assets/badge.svg" alt="baskingspot" height="24"></a>
