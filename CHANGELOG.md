# Changelog

All notable changes to svg are recorded here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/).

## [Unreleased]

### Changed

- `Document.render` skips three divisions per opaque or fully transparent pixel in `.rgba8` and `.bgra8`.
- `Document.parse` no longer computes tight bounds at each level of nested plain `<g>` elements.
- `Document.parse` skips CSS rules for other classes without a change to `Limits.style`.

## [0.1.0] - 2026-12-30

### Added

- `Document`, which parses an SVG file as resvg does and draws it at any size, in five pixel formats, with your allocator. `Document.render` draws straight into your pixels when their format and rows allow it. An error leaves them undefined. `Document.unsupported` lists what it left out.
- `Document` draws `<mask>`, `mix-blend-mode` and `isolation`, so they no longer set `Document.unsupported`.
- `Document` draws `<filter>` elements with all effects of the Filter Effects standard, and the CSS filter functions such as `blur()`. `feImage` shows elements and, as `<image>` does, image files.
- `Document.Target.memory_max` bounds the bytes that a render has allocated at a time. Beyond it, `render` returns `error.LimitExceeded`.
- `Document` draws markers and patterns, also through `context-fill` and `context-stroke`, so `marker` and `pattern` are gone from `Document.Feature`.
- `Document` draws `<image>` with SVG files, and with PNG, JPEG, GIF and WebP files if you build with `.image = true`. `Options.loader` gets the files that a document links to. `Document.parse` reads their sizes without decoding them. `Document.render` decodes the visible ones each time and counts them toward `Target.memory_max` and `Target.work_max`.
- `Document.parse` reads gzip-compressed files (`.svgz`) if you build with `.gzip = true`. Without it, they fail with `error.UnsupportedGzip`.
- `Document` draws text, also in vertical lines and along paths, if you build with `.text = true` and pass `Options.fonts`, which chooses a font for each request. Color fonts work, with the tables COLR, SVG, sbix and CBDT.
- `Limits.pixels` and `Limits.unpacked` bound what images and compressed files expand to.
