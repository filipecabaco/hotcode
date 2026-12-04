if Code.ensure_loaded?(Credo.Check) do
  defmodule Hotcode.Credo.Check.LoggerLocalFilter do
    use Credo.Check,
      id: "HC0013",
      base_priority: :high,
      category: :warning,
      explanations: [
        check: """
        `:logger` keeps its filters (`{fun, extra}`) and handler configuration for the life of
        the node. An anonymous function, or a capture of a LOCAL function (`&drop_health/2`),
        points at the version of the module that installed it: once a second hot deploy has
        replaced that module, the next log event fails with `:badfun` and `:logger` REMOVES the
        filter (it logs that it did). From then on the events it dropped or rewrote, health
        checks or secrets, go through unfiltered.

            # removed by :logger once a second deploy has replaced this module
            :logger.add_primary_filter(:health, {&drop_health/2, []})
            :logger.add_handler_filter(:default, :health, {fn e, _ -> e end, []})

            # keeps working: an external capture always means the current code
            :logger.add_primary_filter(:health, {&MyApp.LogFilters.drop_health/2, []})
        """
      ]

    alias Hotcode.Credo.Funs

    @funs [
      :add_primary_filter,
      :add_handler_filter,
      :add_handler,
      :set_handler_config,
      :update_handler_config,
      :set_primary_config,
      :update_primary_config
    ]

    @doc false
    def run(%Credo.SourceFile{} = source_file, params) do
      issue_meta = IssueMeta.for(source_file, params)
      Credo.Code.prewalk(source_file, &traverse(&1, &2, issue_meta))
    end

    defp traverse({{:., _, [:logger, fun]}, meta, args} = ast, issues, issue_meta)
         when fun in @funs and is_list(args) do
      case Enum.find_value(args, &Funs.closure_line/1) do
        nil ->
          {ast, issues}

        line ->
          issue =
            format_issue(issue_meta,
              message:
                ":logger.#{fun} is given an anonymous or local function: :logger removes it after a hot " <>
                  "deploy replaces this module twice (:badfun). Use &Mod.fun/2.",
              trigger: Atom.to_string(fun),
              line_no: issue_line(line, meta)
            )

          {ast, [issue | issues]}
      end
    end

    defp traverse(ast, issues, _), do: {ast, issues}

    defp issue_line(line, meta), do: if(line > 0, do: line, else: meta[:line])
  end
end
