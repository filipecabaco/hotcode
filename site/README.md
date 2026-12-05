# Hotcode site

A small static site: a landing page for people new to hot code upgrades, and the documentation.
No framework, no node, no external requests. One stylesheet, no JavaScript.

## Build and look at it

```
elixir site/build.exs                                   # writes site/_out/, base path "/"
HOTCODE_SITE_BASE=/hotcode/ elixir site/build.exs       # the GitHub Pages project site
HOTCODE_SITE_BASE=/hotcode/ elixir site/serve.exs       # http://localhost:4040/hotcode/
```

`Mix.install` compiles the dependencies (MDEx for Markdown, its Lumis parsers for build-time
code highlighting) on the first run and reuses them after that.

## Where content comes from

Nothing is copied into `site/`. The build reads the repository:

| page | source |
|---|---|
| guides under `docs/` | `docs/guides/*.md`, `CHANGELOG.md` |
| Credo rules | `lib/hotcode/credo/check/*.ex` (explanations and options), the table in `lib/hotcode/credo/checks.ex`, and the first flagged and unflagged source of each rule in `test/credo/*_test.exs` when the explanation has no example |
| Test helpers | the docs of `Hotcode.Test` and `Hotcode.Test.Cluster` |
| Checks we run | docs of `Hotcode.Analyzer`, `Trust`, `Guard`, `Loader`, `Rollout`, `Health`, `Cluster.Members`, the notes in `Hotcode.Shadow`, and the header and hazard table of `skills/hotcode/scripts/audit.exs` |
| Command reference | the usage text in `lib/hotcode/cli/main.ex` and every `lib/mix/tasks/hotcode.*.ex` |
| landing page code samples | the "What it looks like" section of `README.md` |
| landing page "Helpers for development" samples | the first test in `docs/guides/testing.md` and the `mix hotcode.check` block under "Set up" in `docs/guides/static-analysis.md` |
| one-line descriptions on the docs index | the documentation table in `README.md` |

The page list, sidebar groups and order are in `site/lib/site.exs`. The landing page copy is in
`site/templates/landing.html.eex`.

## Social preview image

Every page carries Open Graph and Twitter card tags pointing at `assets/og.png` (1200x630). The
image is drawn in `site/og/og.html` and rendered with `node site/og/render.js` (Playwright with
Chromium, and the Inter and Bitstream Charter fonts). The PNG is committed, so the build needs no
browser; it stops if the PNG is missing. Re-render it after changing `og.html`.

The tags need absolute URLs: they are `HOTCODE_SITE_ORIGIN` (default
`https://filipecabaco.github.io`) followed by the base path.

## What the build checks

It stops with a message when a source file is missing, when a guide links to a repository file
that does not exist, or when a built page has an internal link, image or `#anchor` that does not
resolve, or a duplicate id. External links are not checked.

Relative links between guides become site links. Links to other repository files go to
`https://github.com/filipecabaco/hotcode/blob/main/...` (`tree/main` for directories).

## Deploy

`.github/workflows/pages.yml` builds on every pull request and publishes on a push to `main`.
The repository needs Pages enabled with the source set to "GitHub Actions".
