"""Measure warmed SVG process CPU time on Linux, outside the fast suite."""

import argparse
import math
from pathlib import Path
from statistics import median
import subprocess

from run import ADWAITA, ADAPTER, FILES

OUT = ADAPTER.parent


def build(reference):
    subprocess.run(["zig", "build", "bench"], check=True)
    if reference:
        flags = subprocess.check_output(["pkg-config", "--cflags", "--libs", "librsvg-2.0"], text=True)
        subprocess.run(["cc", "-O3", "bench/reference.c", *flags.split(), "-o", OUT / "ref"], check=True)


def fixture(name, body):
    path = OUT / f"{name}.svg"
    path.write_text(f'<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 256 256">{body}</svg>')
    return path


def cases(root):
    for name in sorted(FILES):
        path = min(root.rglob(f"{name}-symbolic.svg"), default=None)
        if path is None:
            print("Missing:", name)
        else:
            yield path, 20, 2000
    points = []
    for i in range(480):
        angle = math.tau * i / 480
        r = 120 if i % 2 else 70
        points.append(f"{128+r*math.cos(angle):.3f},{128+r*math.sin(angle):.3f}")
    star = fixture("star", f'<path d="M{" ".join(points)}Z"/>')
    yield star, 64, 50
    yield star, 256, 15
    tiles = ''.join(
        f'<circle fill="#{i*123457:06x}" cx="{16+i%8*32}" cy="{16+i//8*32}" r="14"/>'
        for i in range(64)
    )
    yield fixture("tiles", tiles), 256, 10
    detail = ' '.join(points[::3])
    mosaic = ''.join(
        f'<path transform="translate({i%8*32} {i//8*32}) scale(.125)" '
        f'fill="#{i*123457:06x}" d="M{detail}Z"/>' for i in range(64)
    )
    yield fixture("mosaic", mosaic), 256, 3
    yield fixture("layers", '<rect width="256" height="256" opacity=".2"/>' * 32), 256, 3
    curves = ''.join(
        f'<path d="M16 {y}C80 {y-48} 176 {y+48} 240 {y}" stroke-linecap="round"/>' for y in range(32, 240, 16)
    )
    yield fixture("strokes", f'<g fill="none" stroke="black" stroke-width="6">{curves}</g>'), 256, 5
    stops = '<stop stop-color="#fff"/><stop offset="1" stop-color="#000"/>'
    yield fixture("gradients", f'<linearGradient id="a">{stops}</linearGradient><radialGradient id="b" fx=".3">{stops}'
                  '</radialGradient><path d="M0 0H256V256H0Z" fill="url(#a)"/><circle cx="128" cy="128" r="120" '
                  'fill="url(#b)"/>'), 256, 10
    yield fixture("groups", '<g opacity=".5"><circle cx="128" cy="128" r="14"/></g>' * 32), 256, 5
    yield fixture("too-many", tiles * 6 + '<circle r="1"/>'), 256, 1


def measure(binary, path, size, count, runs):
    samples = []
    pixels = None
    for _ in range(runs):
        proc = subprocess.run([
            "/usr/bin/time", "-q", "-f", "%M", binary, str(size), path, str(count),
        ], capture_output=True)
        if proc.returncode == 2 and pixels is None:
            return proc.stderr.decode().splitlines()[0]
        proc.check_returncode()
        if len(proc.stdout) != size * size * 4 or (pixels is not None and pixels != proc.stdout):
            raise ValueError(f"{binary}: inconsistent output for {path}")
        pixels = proc.stdout
        elapsed, extra, rss = map(int, proc.stderr.split())
        samples.append((elapsed / count / 1000, extra, rss))
    return pixels, *map(median, zip(*samples))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--root", type=Path, default=ADWAITA)
    parser.add_argument("--reference", action="store_true")
    parser.add_argument("--baseline", type=Path, help="previous full binary for exact comparison")
    parser.add_argument("--runs", type=int, default=5)
    args = parser.parse_args()
    if args.runs < 1:
        parser.error("need at least one run")
    build(args.reference)
    print("name side input_B output_B scratch_B rss_KiB full_us blank_us", end="")
    print(" baseline_us" if args.baseline else "", end="")
    print(" ref_us cached_ref_us ref_rss_KiB alpha_MAE" if args.reference else "")
    for path, size, count in cases(args.root):
        result = measure(OUT / "full", path, size, count, args.runs)
        if args.baseline:
            previous = measure(args.baseline, path, size, count, args.runs)
            if isinstance(result, str) or isinstance(previous, str):
                if result != previous:
                    raise ValueError(f"changed rejection: {path}")
            elif result[0] != previous[0]:
                raise ValueError(f"changed pixels: {path}")
        if isinstance(result, str):
            print("Rejected:", path.name, result)
            continue
        pixels, full, scratch, rss = result
        blank, front, _, _ = measure(OUT / "blank", path, size, count, args.runs)
        if any(blank) or not any(pixels[3::4]):
            raise ValueError(f"unexpected coverage: {path}")
        print(path.stem, size, path.stat().st_size, len(pixels), scratch, rss, f"{full:.2f} {front:.2f}", end="")
        if args.baseline:
            print(f" {previous[1]:.2f}", end="")
        if args.reference:
            ref, elapsed, cached, rss = measure(OUT / "ref", path, size, count, args.runs)
            mae = sum(abs(a-b) for a, b in zip(pixels[3::4], ref[3::4])) / size**2
            print(f" {elapsed:.2f} {cached/count/1000:.2f} {rss} {mae:.4f}", end="")
        print(flush=True)


if __name__ == "__main__":
    main()
