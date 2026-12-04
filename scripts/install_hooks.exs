#!/usr/bin/env elixir
# Points this clone's git at the versioned hooks in .githooks/.
#
#   elixir scripts/install_hooks.exs

root = Path.expand("..", __DIR__)

for hook <- ~w(pre-commit pre-push) do
  path = Path.join([root, ".githooks", hook])
  File.chmod!(path, 0o755)
end

{_, 0} = System.cmd("git", ["-C", root, "config", "core.hooksPath", ".githooks"])

IO.puts("""
Hooks installed (core.hooksPath = .githooks):
  pre-commit  format, warning-free compile, Credo (with the Hotcode rules), Sobelow, no keys staged; no tests
  pre-push    format check on Elixir 1.17 in docker (skipped when docker is not running)
Skip once with --no-verify, or HOTCODE_SKIP_HOOKS=1.
""")
