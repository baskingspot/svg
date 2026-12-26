# Comparisons

[`resvg/`](resvg/README.md) scores the renderer on resvg's test suite, with
`just score`. The rest of this page compares icons.

## Adwaita alpha comparison

Run from the repository root with Zig, Python 3, ImageMagick 7 (`magick`),
and the [resvg 0.51.0 CLI](https://github.com/linebender/resvg/releases/tag/v0.51.0)
on `PATH`. Only this script calls resvg and uses ImageMagick to decode its PNGs.
Neither enters the build.

```sh
python3 bench/run.py --files
python3 bench/run.py
python3 bench/run.py --size 16 --root /usr/share/icons/Adwaita/symbolic
```

The default is 20×20. `--files` selects Adwaita
equivalents for 13 symbols of a file manager, listed in [run.py](run.py), and
reports missing names separately. The full run counts every SVG path under the symbolic
directory, including aliases and RTL variants. Use the same Adwaita package
version or pass the same snapshot with `--root` when comparing runs.

Coverage counts successful Zig renders over selected paths. The report lists
each rejected path with its Zig error. Alpha MAE averages absolute differences
in 8-bit alpha over all pixels of successful renders, including transparent
pixels. Lower is better; zero means identical masks. The ten highest per-icon
means come first. Adapter crashes and reference failures stop the run.

## Repeated rendering on Linux

`perf.py` needs upstream Zig, Python 3 and GNU time at `/usr/bin/time`.
`--reference` adds an independent in-process comparison using `cc`,
`pkg-config` and the librsvg development package on little-endian hosts.
Only the reference executable links librsvg and Cairo. The resvg CLI above
would include process startup and PNG encoding on every draw.

```sh
python3 -B bench/perf.py --reference
cp zig-out/bin/full zig-out/bin/base
# After changing the renderer, compare every premultiplied BGRA byte:
python3 -B bench/perf.py --reference --baseline zig-out/bin/base
```

Each row reports the median of five runs (`--runs N`). Each process reads
one SVG and warms up before timing repeated draws with process CPU clocks.
Times are microseconds per draw, excluding file I/O and output comparisons.
The adapter checks the last draw against warmup; the driver checks output
size, repeatability, nonempty alpha and optional reference alpha MAE.

- `full_us` includes parsing, rasterization, blending and copying the result
  in ReleaseFast. This package has no retained SVG. `blank_us` substitutes a
  blank mask for rasterization, keeping XML, style, geometry, transforms,
  clipping, buffer clears, empty-mask traversal and output copy. It estimates
  front-end cost, not pure parse time. The difference includes blending.
- `ref_us` includes constructing and releasing a fresh librsvg handle each
  time. `cached_ref_us` reuses a parsed handle. Both clear and reuse the
  same Cairo image surface and context.
- `scratch_B` is the fixed reusable `svg.Scratch` size, separate from input
  and output. Peak RSS in KiB covers the entire process including libraries
  and the adapter's extra comparison buffer. It measures resident pages,
  not allocation traffic or the cost of another icon in a running app.

The 13 file manager icons use Adwaita (`--root` as above). Generated cases include
a 480-vertex star at two sizes, 64 circles, a mosaic of 64 transformed
160-vertex stars and 32 overlapping translucent layers at the 256px limit.
Others stroke 13 curves with round caps, fill the canvas with a linear and a
radial gradient, and put 32 layers on it. The one with 385 leaves exercises
rejection. Missing and rejected inputs get no timings.
