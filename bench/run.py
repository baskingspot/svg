"""Compare this renderer and resvg alpha on installed Adwaita symbolic icons."""

import argparse
from pathlib import Path
import subprocess


ADWAITA = Path("/usr/share/icons/Adwaita/symbolic")
ADAPTER = Path("zig-out/bin/adapter")
FILES = {
    "go-previous", "go-next", "go-up", "pan-end", "user-home", "drive-harddisk",
    "folder-download", "folder", "text-x-generic", "user-desktop", "folder-pictures",
    "dialog-warning", "document-open-recent",
}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--files", action="store_true", help="only 13 symbols of a file manager")
    parser.add_argument("--size", type=int, default=20, help="square side in pixels (default 20)")
    parser.add_argument("--root", type=Path, default=ADWAITA, help="Adwaita symbolic directory")
    args = parser.parse_args()
    if not 1 <= args.size <= 256:
        parser.error("size must be between 1 and 256")
    paths = sorted(args.root.rglob("*.svg"))
    if args.files:
        names = {f"{name}-symbolic.svg" for name in FILES}
        paths = [path for path in paths if path.name in names]
        for missing in sorted(names.difference(path.name for path in paths)):
            print(f"Missing: {missing}")
    if not paths:
        parser.error(f"no matching SVGs under {args.root}")

    version = subprocess.check_output(["resvg", "--version"], text=True).strip()
    if version != "0.51.0":
        parser.error(f"expected resvg 0.51.0, found {version}")
    subprocess.run(["zig", "build", "bench"], check=True)

    size = str(args.size)
    count = args.size ** 2
    errors = []
    unsupported = []
    for path in paths:
        name = path.relative_to(args.root)
        result = subprocess.run([ADAPTER, size, path], capture_output=True)
        if result.returncode == 2:
            unsupported.append((name, result.stderr.decode().strip()))
            continue
        result.check_returncode()
        png = subprocess.check_output([
            "resvg", "--skip-system-fonts", "-w", size, "-h", size, path, "-c",
        ])
        rgba = subprocess.check_output(["magick", "png:-", "-depth", "8", "rgba:-"], input=png)
        if len(result.stdout) != count * 4 or len(rgba) != count * 4:
            raise ValueError(f"{path}: expected two {size}×{size} images")
        errors.append((sum(abs(a - b) for a, b in zip(result.stdout[3::4], rgba[3::4])), name))

    print(f"{args.root}, {size}×{size}, resvg {version}")
    print(f"Coverage: {len(errors)}/{len(paths)} ({len(errors) / len(paths):.1%})")
    if errors:
        mean = sum(total for total, _ in errors) / (len(errors) * count)
        print(f"Alpha MAE (0–255): {mean:.4f}")
        print("Worst by alpha MAE:")
        for total, name in sorted(errors, reverse=True)[:10]:
            print(f"{total / count:9.4f}  {name}")
    else:
        print("Alpha MAE: n/a")
    print(f"Unsupported: {len(unsupported)}")
    for name, reason in unsupported:
        print(f"{reason}  {name}")


if __name__ == "__main__":
    main()
