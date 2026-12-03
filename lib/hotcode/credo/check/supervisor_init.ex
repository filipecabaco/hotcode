if Code.ensure_loaded?(Credo.Check) do
  defmodule Hotcode.Credo.Check.SupervisorInitSideEffects do
    use Credo.Check,
      id: "HC0009",
      base_priority: :high,
      category: :warning,
      explanations: [
        check: """
        After a deploy changes a supervisor, Hotcode calls its `init/1` AGAIN, in a scratch
        process, to compare the children it would start with the ones running. An `init/1` that
        creates a named ETS table, writes `:persistent_term`, attaches a telemetry handler or
        sets application env then does it twice: the table creation fails, and the comparison
        (so the removal of children) is silently skipped.

        Keep `init/1` to returning the children. Do such setup in a process of its own, started
        before the supervisor, or in `Application.start/2`.
        """
      ]

    @effects [
      {[:ets], [:new]},
      {[:persistent_term], [:put]},
      {[:telemetry], [:attach, :attach_many]},
      {[:Application], [:put_env]}
    ]

    @doc false
    def run(%Credo.SourceFile{} = source_file, params) do
      issue_meta = IssueMeta.for(source_file, params)
      Credo.Code.prewalk(source_file, &traverse(&1, &2, issue_meta))
    end

    # only a Supervisor module: a GenServer's init/1 runs once, a Supervisor's runs again
    defp traverse({:defmodule, _, [_name, [do: body]]} = ast, issues, issue_meta) do
      exprs = exprs(body)

      if Enum.any?(exprs, &supervisor?/1) do
        found =
          for {:def, _, [{:init, _, [_]}, [do: init_body]]} <- exprs,
              issue <- effects(init_body, issue_meta),
              do: issue

        {ast, found ++ issues}
      else
        {ast, issues}
      end
    end

    defp traverse(ast, issues, _), do: {ast, issues}

    defp exprs({:__block__, _, list}), do: list
    defp exprs(single), do: [single]

    defp supervisor?({:use, _, [{:__aliases__, _, [:Supervisor]} | _]}), do: true
    defp supervisor?({:@, _, [{:behaviour, _, [{:__aliases__, _, [:Supervisor]}]}]}), do: true
    defp supervisor?({:@, _, [{:behaviour, _, [:supervisor]}]}), do: true
    defp supervisor?(_), do: false

    defp effects(body, issue_meta) do
      {_, found} =
        Macro.prewalk(body, [], fn
          {{:., _, [mod, fun]}, meta, _} = node, acc ->
            if effect?(mod, fun),
              do: {node, [issue(issue_meta, meta[:line], fun) | acc]},
              else: {node, acc}

          node, acc ->
            {node, acc}
        end)

      found
    end

    defp effect?({:__aliases__, _, mod}, fun),
      do: Enum.any?(@effects, fn {m, funs} -> m == mod and fun in funs end)

    defp effect?(mod, fun) when is_atom(mod),
      do: Enum.any?(@effects, fn {m, funs} -> m == [mod] and fun in funs end)

    defp effect?(_, _), do: false

    defp issue(issue_meta, line, fun) do
      format_issue(issue_meta,
        message:
          "init/1 calls #{fun}: Hotcode runs a supervisor's init/1 again after a deploy, so this happens twice. Keep init/1 free of side effects.",
        trigger: Atom.to_string(fun),
        line_no: line
      )
    end
  end
end
