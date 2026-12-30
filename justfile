# svg: An SVG renderer in Zig that draws what resvg draws to caller-owned pixels, with no C. `just --list` shows the recipes.
# AGENTS.md holds the working conventions.

markdown := "README.md AGENTS.md CHANGELOG.md docs/content docs/config.toml docs/slop .github"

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
    ziglint fmt --check src docs/examples bench build.zig
    nix fmt -- --ci
    oxfmt --check {{ markdown }}
    actionlint
    zizmor .
    just --fmt --check

[doc("Format everything lint checks")]
[group("lint")]
fmt:
    ziglint fmt src docs/examples bench build.zig
    nix fmt
    oxfmt {{ markdown }}
    just --fmt

[doc("Compile and run the guide examples as a separate consumer of the package")]
[group("docs")]
doc-examples:
    cd docs/examples && zig build test --summary all

[doc("Build the site into zig-out/site/svg/: the guide (Zola, from docs/) and the API reference (docgen JSON, rendered by the theme's api.html) under api/. The router in baskingspot/site serves /svg/... from it")]
[group("docs")]
doc: api
    baskingspot-docs build svg

[doc("Edit the guide with live reload (http://127.0.0.1:1111), API reference included")]
[group("docs")]
guide: api
    baskingspot-docs serve svg

# The API reference data. docgen comes from the baskingspot flake's docs shell,
# so this is not a Zig build dependency.
[private]
api:
    docgen --root src/root.zig --title svg --repo-url https://github.com/baskingspot/svg --rev main --format json --out docs/data

[doc("Deploy the rendered docs to Cloudflare as an assets-only Worker (config in wrangler.jsonc). Needs CLOUDFLARE_API_TOKEN in the environment, plus CLOUDFLARE_ACCOUNT_ID if the token can see more than one account")]
[group("docs")]
doc-deploy: doc
    wrangler deploy

[doc("Everything CI runs: the tests, resvg comparison, lint, guide examples, and site build")]
[group("ci")]
ci: test bench-smoke lint score doc-examples doc
