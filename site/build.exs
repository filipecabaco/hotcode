#!/usr/bin/env elixir
# Builds the Hotcode site into site/_out/ from the repository's own files.
#
#     elixir site/build.exs                                  # base path "/"
#     HOTCODE_SITE_BASE=/hotcode/ elixir site/build.exs      # GitHub Pages project site
#
# Markdown guides, moduledocs, the Credo rules and the audit script are read at build time and
# never copied into site/. The build stops on a missing source, a broken internal link or anchor,
# or a link to a repository file that does not exist.

Mix.install(
  [
    {:mdex, "~> 0.15"},
    {:lumis_wasm_elixir, "~> 0.26"},
    {:lumis_wasm_bash, "~> 0.26"},
    {:lumis_wasm_json, "~> 0.26"},
    {:lumis_wasm_yaml, "~> 0.26"},
    {:lumis_wasm_dockerfile, "~> 0.26"}
  ],
  config: [mdex_native: [syntax_highlighter: :lumis]]
)

Code.require_file("lib/source.exs", __DIR__)
Code.require_file("lib/markdown.exs", __DIR__)
Code.require_file("lib/generated.exs", __DIR__)
Code.require_file("lib/site.exs", __DIR__)

Site.Build.run()
