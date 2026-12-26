# Score on resvg's test suite

`just score` draws all 1,820 SVG files of resvg 0.51.0's test suite, compares
each with the image that resvg keeps next to it, and counts the results per
directory:

- `matched`: the images look the same.
- `refused`: the renderer returned an error.
- `wrong`: the renderer drew something else and did not say so.
- `excused`: [`excused.txt`](excused.txt) says why resvg's image is no goal, and
  ours looks like the one we keep in [`ours`](ours).
- `crashed`: a panic, or more than 20 seconds. Each file runs in its own process.

[`matched.txt`](matched.txt) lists the files that match. The command fails when
one of them stops matching, or an excused one stops looking like our image. If an
excuse starts with an error, as in `InvalidSize: `, there is no image, and the
renderer must refuse the file with that error.

The command names new matches, and `just score --add` adds them to the list. It
also saves our image of an excused file that has none. It never removes or
replaces anything. Delete a line by hand to give a file up, and an image to get a
new one, and look at that before you commit it.

`just score filters/feTile` runs the files whose path starts that way and prints
the result of each, with the renderer's error or the number of pixels that differ.

The renderer reads the files that a test links to, such as images, from the suite. It
gets none from the network.

Text uses the fonts that the suite has for it.
[`FontDirectory.zig`](FontDirectory.zig) chooses them as resvg does.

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

resvg counts a quarter of a pixel at a time along edges. On the straight stems of
small letters that alone can be 32 of 255 off, and enough of them make a file
wrong. Such files are excused.

resvg's 0.51.0 binary passes for all files but the excused ones and
`text/font/simple-case.svg`. A color that is off by 24 or less passes, as does a
mistake in fewer pixels than the limits.

## Speed and memory

`speed.py` compares the CPU time and the memory of svg with those of resvg, for
Adwaita icons at 20 pixels and for 14 large files from Wikimedia Commons, which it
downloads, at a width of 1,000. It needs cargo:

```sh
nix shell nixpkgs#cargo nixpkgs#rustc nixpkgs#gcc --command python3 bench/resvg/speed.py
```

Name the sets `icons`, `large` and `suite`, or files, to choose. `--files` prints
each file.

[`speed.zig`](speed.zig) and [its twin in Rust](speed/src/main.rs) do the same work:
one thread, the C library's malloc, fonts read before, and code for any x86-64
processor unless `--cpu` names one. Parsing and drawing take turns of 20 ms or more
per file, and the table shows geometric means of our time over that of resvg, so
less than 1 is faster. Memory is the most that a file has allocated at a time in
either step, without the file, the fonts and the image.
