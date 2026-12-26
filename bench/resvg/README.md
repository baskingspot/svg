# Score on resvg's test suite

`just score` draws all 1,820 SVG files of resvg 0.51.0's test suite, compares
each with the image that resvg keeps next to it, and counts the results per
directory:

- `matched`: the images look the same.
- `refused`: the renderer returned an error.
- `wrong`: the renderer drew something else and did not say so.
- `excused`: [`excused.txt`](excused.txt) says why resvg's image is no goal, and
  ours differs or was refused.
- `crashed`: a panic, or more than 20 seconds. Each file runs in its own process.

[`matched.txt`](matched.txt) lists the files that match. The command fails when
one of them stops matching. It names new matches, and `just score --add` adds
them to the list. It never removes any, so delete a line by hand to give a file
up.

`just score filters/feTile` runs the files whose path starts that way and prints
the result of each, with the renderer's error or the number of pixels that differ.

The first run downloads the suite. It is pinned in [`build.zig.zon`](build.zig.zon),
in a package of its own, so neither users of svg nor its unit tests fetch it. No
resvg binary is needed.

## Both images must have the same colors in the same places

Renderers smooth edges differently, so a plain difference per pixel is large
along every edge and small for a wrong gradient. The score instead asks how far
each pixel lies outside the range of the same pixel and its eight neighbors in
the other image, both ways. More than 20 pixels that lie more than 24 of 255
outside are wrong.

An edge may be anywhere within a pixel then, even if it is not smoothed at all.
So more than 100 pixels that differ from their counterpart by more than 96 are
wrong too.

resvg's 0.51.0 binary passes for all files but the excused ones and
`text/font/simple-case.svg`. A color that is off by 24 or less passes, as does a
mistake in fewer pixels than the limits.

## Switching to `Document`

The score measures the old icon renderer until `Document` can draw. That one
stops at 256 pixels, so [`old_raster.zig`](old_raster.zig) raises its limit to the
size of the images. To switch:

1. Let `draw` in [`renderer.zig`](renderer.zig) call `Document.parse` and
   `render` with `.bgra8_premul`, and return an error if `unsupported` is not empty.
2. In [`build.zig`](build.zig), replace the module `svg` with the one line that the
   comment there gives, and delete `old_raster.zig`.
3. Run `just score`. Files that only the old renderer matches make it fail.
