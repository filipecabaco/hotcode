if Code.ensure_loaded?(Credo.Check) do
  defmodule Hotcode.Credo.Check.TelemetryLocalHandler do
    use Credo.Check,
      id: "HC0005",
      base_priority: :high,
      category: :warning,
      explanations: [
        check: """
        `:telemetry.attach/4` keeps the function it is given. An anonymous function, or a capture
        of a LOCAL function (`&handle/4`), points at the version of the module that attached it:
        once a second hot deploy has replaced that module, the next event fails with `:badfun` and
        telemetry silently DETACHES the handler (it logs that it did, and no metric or alert is produced
        from then on).

            # detached once a second deploy has replaced this module
            :telemetry.attach("alerts", [:my_app, :job, :stop], fn _, _, meta, _ -> notify(meta) end, nil)
            :telemetry.attach("alerts", [:my_app, :job, :stop], &handle/4, nil)

            # keeps working: an external capture always means the current code
            :telemetry.attach("alerts", [:my_app, :job, :stop], &MyApp.Alerts.handle/4, nil)
        """
      ]

    @doc false
    def run(%Credo.SourceFile{} = source_file, params) do
      issue_meta = IssueMeta.for(source_file, params)
      Credo.Code.prewalk(source_file, &traverse(&1, &2, issue_meta))
    end

    defp traverse(
           {{:., _, [:telemetry, fun]}, meta, [_id, _events, handler | _]} = ast,
           issues,
           issue_meta
         )
         when fun in [:attach, :attach_many] do
      if local_fun?(handler) do
        issue =
          format_issue(issue_meta,
            message:
              "A handler that is an anonymous or local function is detached by telemetry after a hot " <>
                "deploy replaces this module (:badfun). Use &Mod.fun/4.",
            trigger: Atom.to_string(fun),
            line_no: meta[:line]
          )

        {ast, [issue | issues]}
      else
        {ast, issues}
      end
    end

    defp traverse(ast, issues, _), do: {ast, issues}

    defp local_fun?({:fn, _, _}), do: true

    # &handle/4: a local function (a remote one is `&Mod.handle/4`)
    defp local_fun?({:&, _, [{:/, _, [{name, _, ctx}, arity]}]})
         when is_atom(name) and is_atom(ctx) and is_integer(arity),
         do: true

    defp local_fun?({:&, _, [{:/, _, [_, _]}]}), do: false

    # &(&1 + 1) and friends, except `&Mod.fun(&1, &2, ...)` which is external
    defp local_fun?({:&, _, [expr]}) when not is_integer(expr), do: not external?(expr)
    defp local_fun?(_), do: false

    # `&(&1.field)` is an anonymous function, not an external capture
    defp external?({{:., _, [{:&, _, _}, _fun]}, _, _}), do: false

    defp external?({{:., _, [_mod, _fun]}, _, args}) when is_list(args) and args != [],
      do: args |> Enum.with_index(1) |> Enum.all?(fn {a, i} -> match?({:&, _, [^i]}, a) end)

    defp external?(_), do: false
  end
end
