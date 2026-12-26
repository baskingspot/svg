# Changelog

All notable changes to svg are recorded here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/).

## [Unreleased]

### Added

- `render` and `mask`, moved from Framezero.
- `Document`, which parses an SVG file as resvg does and draws it at any size, in five pixel formats, with your allocator. `Document.unsupported` lists what it left out.
- `Document` draws `<mask>`, `mix-blend-mode` and `isolation`, so they no longer set `Document.unsupported`.
- `Document` draws `<filter>` elements with all effects of the Filter Effects standard, and the CSS filter functions such as `blur()`. `feImage` shows elements, but no image files yet.
- `Document.Target.memory_max` bounds the bytes that a render has allocated at a time. Beyond it, `render` returns `error.LimitExceeded`.
- `Document` draws markers and patterns, also through `context-fill` and `context-stroke`, so `marker` and `pattern` are gone from `Document.Feature`.
