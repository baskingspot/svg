# Changelog

All notable changes to svg are recorded here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/).

## [Unreleased]

### Added

- `Document`, which parses an SVG file as resvg does and draws it at any size, in five pixel formats, with your allocator. `Document.unsupported` lists what it left out.
- `Document` draws `<mask>`, `mix-blend-mode` and `isolation`, so they no longer set `Document.unsupported`.
- `Document` draws `<filter>` elements with all effects of the Filter Effects standard, and the CSS filter functions such as `blur()`. `feImage` shows elements and, as `<image>` does, image files.
- `Document.Target.memory_max` bounds the bytes that a render has allocated at a time. Beyond it, `render` returns `error.LimitExceeded`.
- `Document` draws markers and patterns, also through `context-fill` and `context-stroke`, so `marker` and `pattern` are gone from `Document.Feature`.
- `Document` draws `<image>` with SVG files, and with PNG, JPEG, GIF and WebP files if you build with `.image = true`. `Options.loader` gets the files that a document links to.
- `Document.parse` reads gzip-compressed files (`.svgz`) if you build with `.gzip = true`. Without it, they fail with `error.UnsupportedGzip`.
- `Document` draws text, also in vertical lines and along paths, if you build with `.text = true` and pass `Options.fonts`, which chooses a font for each request. Color fonts work, with the tables COLR, SVG, sbix and CBDT.
- `Limits.pixels` and `Limits.unpacked` bound what images and compressed files expand to.

### Changed

- `Document.render` takes about half the time on large files, and `Document.parse` no longer decodes images. `render` decodes those that show, each time, and counts them toward `memory_max` and `work_max`.
- `Document.render` takes less time again on curves and on strokes with many corners. Edges of curves change by a few levels.
- `Document.render` draws straight into your pixels, which saves four bytes for each, except for `.a8` and rows with padding. An error leaves them undefined, so draw into a buffer of your own if you must keep the old image.

### Fixed

- svg compiles for macOS on ARM, where it failed with `Invalid type for value`.
- `Document.render` no longer panics with `integer overflow` in ReleaseSafe builds on ARM.

### Removed

- `render`, `mask`, `Scratch` and `side_max`. Use `Document.parse` and `Document.render`, with `.format = .bgra8_premul` for what `render` wrote and `.format = .a8` for what `mask` wrote. Files that they refused may now draw in part, so check `Document.unsupported`.
