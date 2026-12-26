# Changelog

All notable changes to svg are recorded here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/).

## [Unreleased]

### Added

- `render` and `mask`, moved from Framezero.
- `Document`, which parses an SVG file as resvg does and draws it at any size, in five pixel formats, with your allocator. `Document.unsupported` lists what it left out.
- `Document` draws `<mask>`, `mix-blend-mode` and `isolation`, so they no longer set `Document.unsupported`.
