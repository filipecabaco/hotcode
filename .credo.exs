# Credo for this repository: Credo's default checks plus the Hotcode rules (lib/hotcode/credo)
# installed the way a user does it, run over this repository's own code (the pulse example
# contains deliberate cases, see the static-analysis guide).
#
# The complexity, nesting and alias-usage checks are switched off: they report on the shape of
# functions that are long on purpose (the loader and the CLI mirror a sequence of steps) and
# would block every commit that touches such a file.
%{
  configs: [
    %{
      name: "default",
      files: %{
        included: ["lib/"],
        excluded: [~r"/_build/", ~r"/deps/"]
      },
      plugins: [{Hotcode.Credo.Plugin, []}],
      checks: %{
        disabled: [
          {Credo.Check.Refactor.Nesting, []},
          {Credo.Check.Refactor.CyclomaticComplexity, []},
          {Credo.Check.Design.AliasUsage, []}
        ]
      }
    }
  ]
}
