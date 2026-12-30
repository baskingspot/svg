# AGENTS.md

Working notes for AI coding agents in baskingspot/svg.

## What this is

An SVG renderer in Zig that draws what resvg draws to caller-owned pixels, with no C.

The code came from Framezero at commit `1f82b9f`. `docs/slop/design.md` says why it works the way it does. Read it before changing behavior, and update it when a decision changes. Conformance is resvg 0.51.0; `bench/resvg/README.md` says how `just score` compares images and what an excuse means. `src/fonts/` holds the tiny generated fonts that the text tests use.

## Environment

Zig 0.17, the current stable. The flake is the tool contract, from `baskingspot/nix`: direnv loads the dev shell from `.envrc`, which provides Zig, `ziglint`, the docs tools, and the base tools. Nothing comes from the system PATH. The shell is already in it, so run commands directly. For another directory's dev shell, use `direnv exec <dir> <command>`. The justfile is the command interface: `just test`, `just campaign`, `just score`, `just lint`, `just doc-examples`, `just doc`, `just guide`, `just doc-deploy`, and `just ci`. Run `just fmt` before you commit.

`just score` compares the renderer with resvg on resvg 0.51.0's test suite, which it downloads on the first run. `just campaign` compares seeded files with pixels painted from their geometry. The guide is `docs/content/_index.md`, and `docs/content/api.md` renders the API data generated from `src/root.zig` by docgen. `docs/examples/` is a separate consumer with its own `build.zig.zon`: it enables `.text` and embeds `fixtures/blocks.ttf`; `just doc-examples` compiles and runs it, `just doc` builds the site into `zig-out/site/svg/`, `just guide` serves it with live reload, and `just doc-deploy` deploys the Worker.

`build.zig.zon`'s `minimum_zig_version` names the release line, and the flake follows it with `zig.fromBuildZon`. This repo supports Zig 0.17.1 or later in the 0.17 series. A repo that must also build on the previous release imports that version too, gives it its own shell, and runs the suite there. Say which versions this repo supports here, in this paragraph, so there is one place to look.

## Rules

- Commit messages are one line, `area: summary`, and every commit is signed. Do not rewrite pushed history.
- Gate commands on their exit codes, and claim only what you ran.
- Format with `ziglint fmt` and lint with `ziglint`. `just fmt` and `just lint` run both.
- A dependency a user does not need is lazy. Call `b.dependencyLazy`, and put every use that needs a value inside `if (dep) |d| { ... }`. The first configure pass returns null, and the build runner fetches the package after it. An unwrap outside that block panics, and it reads as a broken build script. A warm `zig-pkg` hides this, so check with `rm -rf zig-pkg .zig-cache && zig build test`.
- Human docs live in `README.md` and `docs/content/`. `docs/slop/` holds agent notes, and the README and guide must not link to it.
- `docs/examples/` compiles the guide's code examples as a separate consumer. Update it in the same change as a guide example.
- This repo's GitHub settings come from `baskingspot/.github`, with `just settings --repo svg`. Do not change them by hand.

## Changelog

`CHANGELOG.md` is one file, Keep a Changelog format, newest first. Add a bullet
under `## [Unreleased]` in the same change that alters something a user can
notice: the public API, expected behavior, performance a benchmark row would
show, a supported backend, or the build requirements. Docs, CI, and internal
refactors do not need one unless they change how someone uses the package.

Write from the user's side: what changed, and what they must do about it. Name
the symbol, flag, or error. One line, under Added, Changed, Fixed, or Removed.

To release, run `baskingspot/.github`'s `scripts/release-prep.py VERSION` in this
repo, review the diff, commit it signed, and push. Then wait for CI and
dispatch `release.yml` with the same version:
`gh workflow run release.yml -f version=X.Y.Z`. The prep moves the Unreleased
section into a dated heading, sets `.version` in `build.zig.zon`, and points the
install command at the tag. The workflow changes no files and makes no commit:
it refuses an existing tag, a missing `## [X.Y.Z]` section, a manifest that
names another version, or a commit without a green CI run, then tags the pushed
commit and opens the release with the section as the body. Do not tag by hand.
