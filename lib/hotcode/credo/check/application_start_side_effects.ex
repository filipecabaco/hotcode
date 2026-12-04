if Code.ensure_loaded?(Credo.Check) do
  defmodule Hotcode.Credo.Check.ApplicationStartSideEffects do
    use Credo.Check,
      id: "HC0017",
      base_priority: :normal,
      category: :design,
      explanations: [
        check: """
        `Application.start/2` runs once, when the node boots. A hot deploy never runs it again,
        so what it sets up keeps the shape of the release the node booted from: an ETS table
        created there keeps its old options, a `:persistent_term` keeps its old value, a
        telemetry handler or logger filter attached there is not attached again. A patch that
        changes this setup changes nothing on a running node. A patch that changes the
        application module itself is refused at deploy time (`:application_callback`).

            def start(_type, _args) do
              :ets.new(:rates, [:named_table, :public])          # never re-created by a patch
              :persistent_term.put(:limits, load_limits())      # never re-read by a patch
              Supervisor.start_link(children(), strategy: :one_for_one)
            end

        Move the setup into a supervised process whose `init/1` does it (`use Hotcode.Table` for
        an ETS table whose layout changes), or redo it in an `after_deploy/1` hook.
        """
      ]

    alias Hotcode.Credo.Funs

    @effects [
      {[:ets], [:new]},
      {[:persistent_term], [:put]},
      {[:telemetry], [:attach, :attach_many]},
      {[:logger], [:add_handler, :add_primary_filter, :add_handler_filter]}
    ]

    @doc false
    def run(%Credo.SourceFile{} = source_file, params) do
      issue_meta = IssueMeta.for(source_file, params)
      Credo.Code.prewalk(source_file, &traverse(&1, &2, issue_meta))
    end

    defp traverse({:defmodule, _, [_name, [do: body]]} = ast, issues, issue_meta) do
      exprs = Funs.exprs(body)

      if Funs.uses?(exprs, [Application]) do
        found =
          for {:def, _, [head, [do: start_body]]} <- exprs,
              start?(head),
              issue <- effects(start_body, issue_meta),
              do: issue

        {ast, found ++ issues}
      else
        {ast, issues}
      end
    end

    defp traverse(ast, issues, _), do: {ast, issues}

    defp start?({:when, _, [head | _]}), do: start?(head)
    defp start?({:start, _, [_, _]}), do: true
    defp start?(_), do: false

    defp effects(body, issue_meta) do
      {_, found} =
        Macro.prewalk(body, [], fn
          {{:., _, [mod, fun]}, meta, _} = node, acc when is_atom(mod) ->
            if effect?(mod, fun),
              do: {node, [issue(issue_meta, meta[:line], mod, fun) | acc]},
              else: {node, acc}

          node, acc ->
            {node, acc}
        end)

      Enum.reverse(found)
    end

    defp effect?(mod, fun), do: {[mod], fun} in for({m, funs} <- @effects, f <- funs, do: {m, f})

    defp issue(issue_meta, line, mod, fun) do
      format_issue(issue_meta,
        message:
          "Application.start/2 calls :#{mod}.#{fun}: a hot deploy never runs start/2 again, so a patch " <>
            "cannot change this setup. Do it in a supervised process, or in an after_deploy/1 hook.",
        trigger: Atom.to_string(fun),
        line_no: line
      )
    end
  end
end
