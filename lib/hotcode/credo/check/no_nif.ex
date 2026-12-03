if Code.ensure_loaded?(Credo.Check) do
  defmodule Hotcode.Credo.Check.NoNif do
    use Credo.Check,
      id: "HC0002",
      base_priority: :high,
      category: :warning,
      explanations: [
        check: """
        Replacing the shared library behind a NIF is unsafe: the old library cannot be unloaded
        while processes still run its code, and those processes are killed when the old code is
        purged. Hotcode blocks a deploy that replaces a module calling `:erlang.load_nif/2`
        unless the signers force it.

        Keep NIF modules stable across hot deploys, and ship changes to them with a release
        restart, or put the changing logic in a module that calls the NIF.
        """
      ]

    @doc false
    def run(%Credo.SourceFile{} = source_file, params) do
      issue_meta = IssueMeta.for(source_file, params)
      Credo.Code.prewalk(source_file, &traverse(&1, &2, issue_meta))
    end

    defp traverse(
           {{:., _, [:erlang, :load_nif]}, meta, [_, _]} = ast,
           issues,
           issue_meta
         ) do
      issue =
        format_issue(issue_meta,
          message:
            ":erlang.load_nif/2 makes this module a NIF module: replacing it hot is blocked by Hotcode.",
          trigger: "load_nif",
          line_no: meta[:line]
        )

      {ast, [issue | issues]}
    end

    # `"priv/x" |> :erlang.load_nif(0)`: one argument is written, the pipe gives the other
    defp traverse({{:., _, [:erlang, :load_nif]}, meta, [_]} = ast, issues, issue_meta) do
      issue =
        format_issue(issue_meta,
          message:
            ":erlang.load_nif/2 makes this module a NIF module: replacing it hot is blocked by Hotcode.",
          trigger: "load_nif",
          line_no: meta[:line]
        )

      {ast, [issue | issues]}
    end

    defp traverse(ast, issues, _), do: {ast, issues}
  end
end
