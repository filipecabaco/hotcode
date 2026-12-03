if Code.ensure_loaded?(Credo.Check) do
  defmodule Hotcode.Credo.Check.VersionedChain do
    use Credo.Check,
      id: "HC0004",
      base_priority: :high,
      category: :warning,
      explanations: [
        check: """
        `use Hotcode.Versioned, vsn: N` upgrades state one step at a time: deploying from v1 to
        vN runs `migrate(1, _)` ... `migrate(N-1, _)`, and a rollback runs `downgrade(N, _)`
        ... `downgrade(2, _)`. A missing step makes the deploy, or the rollback, abort at the
        moment a process has to migrate, which is the worst time to find out.

        The check reads literal integer clauses (`def migrate(2, state)`); a clause with a
        variable first argument is taken to cover everything and the check stays quiet.
        """
      ]

    @doc false
    def run(%Credo.SourceFile{} = source_file, params) do
      issue_meta = IssueMeta.for(source_file, params)

      source_file
      |> Credo.SourceFile.ast()
      |> modules()
      |> Enum.flat_map(fn body ->
        case versioned_vsn(body) do
          {vsn, line} -> check(body, vsn, line, issue_meta)
          nil -> []
        end
      end)
    end

    # the body of every module of the file, as the list of its own top-level expressions
    # (a nested module is its own module: its clauses are not this module's)
    defp modules(ast) do
      {_, found} =
        Macro.prewalk(ast, [], fn
          {:defmodule, _, [_name, [do: body]]} = node, acc -> {node, [exprs(body) | acc]}
          node, acc -> {node, acc}
        end)

      found
    end

    defp exprs({:__block__, _, list}), do: list
    defp exprs(single), do: [single]

    defp versioned_vsn(exprs) do
      Enum.find_value(exprs, fn
        {:use, meta, [{:__aliases__, _, [:Hotcode, :Versioned]}, opts]} when is_list(opts) ->
          case Keyword.get(opts, :vsn) do
            vsn when is_integer(vsn) -> {vsn, meta[:line]}
            _ -> nil
          end

        _ ->
          nil
      end)
    end

    defp check(exprs, vsn, line, issue_meta) do
      migrate = steps(exprs, :migrate)
      downgrade = steps(exprs, :downgrade)

      missing_up = if migrate == :all, do: [], else: Enum.to_list(1..(vsn - 1)//1) -- migrate
      missing_down = if downgrade == :all, do: [], else: Enum.to_list(vsn..2//-1) -- downgrade

      up =
        for n <- missing_up,
            do:
              issue(
                issue_meta,
                line,
                "migrate(#{n}, state)",
                "vsn #{vsn} has no migrate/2 step for v#{n}: deploying from v#{n} aborts"
              )

      down =
        for n <- missing_down,
            do:
              issue(
                issue_meta,
                line,
                "downgrade(#{n}, state)",
                "vsn #{vsn} has no downgrade/2 step from v#{n}: rolling back through v#{n} aborts"
              )

      up ++ down
    end

    # the literal integers `name/2` clauses of THIS module match on, or :all if one clause
    # takes any version
    defp steps(exprs, name) do
      acc =
        for expr <- exprs, first = first_arg(expr, name), do: literal(first)

      if :any in acc, do: :all, else: acc
    end

    defp first_arg({kind, _, [{:when, _, [{name, _, [first, _]}, _]} | _]}, name)
         when kind in [:def, :defp],
         do: first

    defp first_arg({kind, _, [{name, _, [first, _]} | _]}, name) when kind in [:def, :defp],
      do: first

    defp first_arg(_, _), do: nil

    defp literal(n) when is_integer(n), do: n
    defp literal(_), do: :any

    defp issue(issue_meta, line, trigger, message) do
      format_issue(issue_meta, message: message, trigger: trigger, line_no: line)
    end
  end
end
