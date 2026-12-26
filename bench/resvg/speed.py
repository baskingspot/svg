"""Compare the time and memory of svg with those of resvg. See README.md."""

import argparse
import math
import os
from pathlib import Path
from statistics import median
import subprocess
import urllib.parse
import urllib.request

HERE = Path(__file__).parent
ROOT = HERE.parent.parent
CACHE = HERE / ".zig-cache" / "speed"
ICONS = Path("/usr/share/icons/Adwaita/symbolic")
# From Wikimedia Commons, which may change them.
LARGE = """
Animal_cell_structure_en.svg
BlankMap-World.svg
Blank_US_Map_(states_only).svg
Firefox_logo,_2019.svg
Flag_of_Mexico.svg
Ghostscript_Tiger.svg
Gnome-weather-few-clouds.svg
Inkscape_Logo.svg
London_Underground_Zone_2.svg
Map_of_USA_with_state_names.svg
Periodic_table_large.svg
Tux.svg
Usa_counties_large.svg
World_map_-_low_resolution.svg
""".split()


def build(cpu, optimize, forks):
    env = dict(os.environ, ZIG_LOCAL_PKG_DIR=str(ROOT / "zig-pkg"))
    subprocess.run(
        ["zig", "build", "speed", f"-Doptimize={optimize}", "-Dtarget=native-native-gnu", f"-Dcpu={cpu}",
         *(f"--fork={Path(fork).absolute()}" for fork in forks)],
        cwd=HERE, env=env, check=True,
    )
    flags = "" if cpu == "baseline" else f"-C target-cpu={cpu}"
    subprocess.run(
        ["cargo", "build", "--release", "--locked", "--target-dir", CACHE / "cargo"],
        cwd=HERE / "speed", env=dict(os.environ, RUSTFLAGS=flags), check=True,
    )


def large():
    CACHE.mkdir(parents=True, exist_ok=True)
    for name in LARGE:
        path = CACHE / name
        if not path.exists():
            url = "https://commons.wikimedia.org/wiki/Special:FilePath/" + urllib.parse.quote(name)
            agent = {"User-Agent": "svg-bench (https://github.com/baskingspot/svg)"}
            with urllib.request.urlopen(urllib.request.Request(url, headers=agent)) as response:
                path.write_bytes(response.read())
        yield path


def measure(program, mode, sets, fonts):
    listing = CACHE / "list.txt"
    listing.write_text("".join(f"{width} {path}\n" for width, path in sets))
    result = subprocess.run([*program, mode, listing, fonts], capture_output=True, text=True)
    if result.returncode:
        raise SystemExit(f"{program[0]}: {result.stderr}")
    # None for a file that the program refuses.
    return [None if line == "-" else tuple(map(int, line.split())) for line in result.stdout.splitlines()]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("sets", nargs="*", default=["icons", "large"], help="icons, suite, large, or SVG files")
    parser.add_argument("--rounds", type=int, default=3)
    parser.add_argument("--cpu", default="baseline")
    parser.add_argument("--optimize", default="fast")
    parser.add_argument("--fork", action="append", default=[], help="checkout of a package to use for svg")
    parser.add_argument("--files", action="store_true", help="also print each file")
    args = parser.parse_args()
    build(args.cpu, args.optimize, args.fork)
    suite = next((ROOT / "zig-pkg").glob("*/crates/resvg/tests"))
    ours = [HERE / "zig-out/bin/speed"]
    theirs = [CACHE / "cargo/release/speed"]
    loose = [(1000, Path(name).absolute()) for name in args.sets if name.endswith(".svg")]
    sets = {
        "icons": lambda: [(20, path) for path in sorted(ICONS.rglob("*.svg"))],
        "suite": lambda: [(300, path) for path in sorted((suite / "tests").rglob("*.svg"))],
        "large": lambda: [(1000, path) for path in large()],
        "files": lambda: loose,
    }
    names = [name for name in args.sets if not name.endswith(".svg")] + (["files"] if loose else [])
    CACHE.mkdir(parents=True, exist_ok=True)
    print("svg / resvg     files  parse   draw   both  faster  peak KiB (medians, resvg and svg)")
    for name in names:
        paths = sets[name]()
        # Take turns, so that a slow minute hits both.
        rounds = [[measure(p, "time", paths, suite / "fonts") for p in (theirs, ours)] for _ in range(args.rounds)]
        peaks = [measure(p, "memory", paths, suite / "fonts") for p in (theirs, ours)]
        ratios = []
        kept = []
        for i, (_, path) in enumerate(paths):
            if any(side[i] is None for side in peaks):
                continue
            # The clock of a virtual machine can stand still, so take no less than its cost.
            a, b = ([max(200, median(r[side][i][k] for r in rounds)) for k in (0, 1)] for side in (0, 1))
            ratios.append((b[0] / a[0], b[1] / a[1], sum(b) / sum(a)))
            kept.append((peaks[0][i][1] / 1024, peaks[1][i][1] / 1024))
            if args.files:
                print(f"{path.stem[:36]:36} us {a[0]/1e3:9.1f} {a[1]/1e3:9.1f}  svg {b[0]/1e3:9.1f} {b[1]/1e3:9.1f}"
                      f"  KiB {kept[-1][0]:8.0f} {kept[-1][1]:8.0f}", flush=True)
        means = [math.exp(sum(map(math.log, column)) / len(ratios)) for column in zip(*ratios)]
        print(f"{name:14} {len(ratios):6} " + " ".join(f"{m:6.2f}" for m in means)
              + f"  {sum(r[2] < 1 for r in ratios):6}  " + " ".join(f"{median(c):8.1f}" for c in zip(*kept)), flush=True)


if __name__ == "__main__":
    main()
