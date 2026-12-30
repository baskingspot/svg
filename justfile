# svg: An SVG renderer in Zig that draws what resvg draws to caller-owned pixels, with no C. `just --list` shows the recipes.
# AGENTS.md holds the working conventions.

[private]
default:
    @just --list

[doc("Unit tests")]
[group("test")]
test:
    zig build test --summary all

[doc("Compare many seeded SVGs with their geometry. Pass -Dseed=N to replay one")]
[group("test")]
campaign *ARGS:
    zig build campaign -Doptimize=safe {{ ARGS }}

[doc("Run microbenchmarks and build the comparison programs; args pass to testingx")]
[group("bench")]
bench *ARGS:
    zig build bench -- {{ ARGS }}

[doc("Run every microbenchmark once and build the comparison programs")]
[group("bench")]
bench-smoke:
    zig build bench -- --benchtime=8x --count=1 --no-env

# Packages go to the root, because ziglint checks everything below bench.
[doc("Compare with resvg on its own test suite. Pass --add to list new matches, or the start of a path")]
[group("test")]
[working-directory("bench/resvg")]
score *ARGS:
    ZIG_LOCAL_PKG_DIR="{{ justfile_directory() }}/zig-pkg" zig build -- {{ ARGS }}

[doc("Lint Zig, Nix, Markdown, the workflows, and this justfile: ziglint (rules and fmt), nix fmt, oxfmt, actionlint, zizmor, and just --fmt")]
[group("lint")]
lint:
    ziglint
    baskingspot-lint src
    ziglint fmt --check src bench build.zig
    nix fmt -- --ci
    oxfmt --check README.md AGENTS.md .github
    actionlint
    zizmor .
    just --fmt --check

[doc("Format everything lint checks")]
[group("lint")]
fmt:
    ziglint fmt src bench build.zig
    nix fmt
    oxfmt README.md AGENTS.md .github
    just --fmt

[doc("Everything CI runs")]
[group("ci")]
ci: test bench-smoke lint score
