# svg

An SVG icon renderer in Zig: fills, strokes, and gradients to caller-owned pixels, with no C.

It draws the desktop icons in [Framezero](https://tangled.org/rockorager.dev/framezero) apps. It allocates nothing, and an error leaves the output as it was. It refuses what it cannot draw, because an icon drawn wrong is worse than one refused.

```zig
const svg = @import("svg");

var scratch: svg.Scratch = undefined;
var pixels: [24 * 24 * 4]u8 = undefined;
try svg.render(bytes, &scratch, 24, 24, &pixels, 0xff336699);
```

This project is incubating. It is unstable and its API will change, so pin a commit.

## What is in it

- `render` writes premultiplied BGRA8. The last argument is `currentColor` as 0xAARRGGBB.
- `mask` writes a square of 8-bit alpha, for an icon you tint when you draw it.
- `Scratch` is all the working memory, about 1.3 MB. Reuse one per thread.

It draws paths, the basic shapes, `<use>`, groups with transforms and opacity, clip paths, strokes with dashes, linear and radial gradients, and class rules in style sheets. The file needs a view box or pixel dimensions.

Limits are 256 pixels per side, 256 KiB of input, 32 nested elements, 327 shapes, 3,072 commands and 8,192 flattened edges per shape, and 262,144 edges in all.

Not implemented:

- Filters, masks, images, text and external resources.
- Most color names: hex, `rgb()`, `currentColor` and the 16 basic names work.

## Install

```sh
zig fetch --save git+https://github.com/baskingspot/svg
```

```zig
const svg = b.dependency("svg", .{ .target = target, .optimize = optimize });
exe.root_module.addImport("svg", svg.module("svg"));
```

svg builds with Zig 0.17. It depends on [raster](https://github.com/baskingspot/raster).

## Work on it

Direnv loads the dev shell, and `just ci` runs what CI runs.

`just campaign` compares many seeded files with pixels painted from their geometry, and `just campaign -Dseed=42` replays one. [`bench/README.md`](bench/README.md) describes the comparisons with resvg and librsvg.

## License

MIT. See `LICENSE`.
