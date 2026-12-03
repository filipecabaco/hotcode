if Code.ensure_loaded?(Credo.Check) do
  defmodule Hotcode.Credo.Check.OnLoad do
    use Credo.Check,
      id: "HC0001",
      base_priority: :high,
      category: :warning,
      explanations: [
        check: """
        `@on_load` runs every time the module is loaded, and hot loading loads it on a live node.
        Hotcode blocks a deploy that REPLACES a module with an `@on_load` function unless the
        signers force it (`--force`); a new module with one only gets a warning.

        Do the work in `Application.start/2`, a supervised process, or a `Hotcode.Hook`.
        """
      ]

    @doc false
    def run(%Credo.SourceFile{} = source_file, params) do
      issue_meta = IssueMeta.for(source_file, params)
      Credo.Code.prewalk(source_file, &traverse(&1, &2, issue_meta))
    end

    defp traverse({:@, meta, [{:on_load, _, [_ | _]}]} = ast, issues, issue_meta) do
      {ast, [issue(issue_meta, meta[:line]) | issues]}
    end

    defp traverse(ast, issues, _), do: {ast, issues}

    defp issue(issue_meta, line) do
      format_issue(issue_meta,
        message:
          "@on_load runs on every hot load; a deploy that replaces this module is blocked unless forced.",
        trigger: "@on_load",
        line_no: line
      )
    end
  end
end
