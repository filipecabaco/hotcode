# Credo for this repository: Credo's default checks plus the Hotcode rules (lib/hotcode/credo)
# installed the way a user does it, run over this repository's own code (the pulse example
# contains deliberate cases, see the static-analysis guide).
#
# Nesting (depth 2) and cyclomatic complexity (9) are on: chained and nested `case` blocks are
# split into named steps, multi-clause functions and `with` chains. Only the alias-usage style
# check is off.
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
          {Credo.Check.Design.AliasUsage, []}
        ]
      }
    }
  ]
}
