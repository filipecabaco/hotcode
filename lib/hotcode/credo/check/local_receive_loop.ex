if Code.ensure_loaded?(Credo.Check) do
  defmodule Hotcode.Credo.Check.LocalReceiveLoop do
    use Credo.Check,
      id: "HC0006",
      base_priority: :high,
      category: :warning,
      explanations: [
        check: """
        A process that loops by calling its own function WITHOUT the module name (`loop(state)`)
        stays on the version of the module it started on, forever: a local call never switches to
        newly loaded code. After a hot deploy it keeps running the old code (and Hotcode reports
        it as lingering code that blocks the next deploy).

            def loop(state) do
              receive do
                msg -> loop(handle(msg, state))          # stays on the old code
              end
            end

            def loop(state) do
              receive do
                msg -> __MODULE__.loop(handle(msg, state))   # picks up the new code
              end
            end

        A GenServer does not have this problem: the `gen_server` loop makes the call for you.
        """
      ]

    @doc false
    def run(%Credo.SourceFile{} = source_file, params) do
      issue_meta = IssueMeta.for(source_file, params)
      Credo.Code.prewalk(source_file, &traverse(&1, &2, issue_meta))
    end

    defp traverse({kind, _, [head, [do: body]]} = ast, issues, issue_meta)
         when kind in [:def, :defp] do
      case name_arity(head) do
        {name, arity} -> {ast, loop_calls(body, name, arity, issue_meta) ++ issues}
        nil -> {ast, issues}
      end
    end

    defp traverse(ast, issues, _), do: {ast, issues}

    defp name_arity({:when, _, [head | _]}), do: name_arity(head)

    defp name_arity({name, _, args}) when is_atom(name) and is_list(args),
      do: {name, length(args)}

    defp name_arity(_), do: nil

    # local calls to the function itself, inside a `receive`
    defp loop_calls(body, name, arity, issue_meta) do
      {_, found} =
        Macro.prewalk(body, [], fn
          {:receive, _, [clauses]} = node, acc ->
            {node, find_calls(clauses, name, arity, issue_meta) ++ acc}

          node, acc ->
            {node, acc}
        end)

      found
    end

    defp find_calls(clauses, name, arity, issue_meta) do
      {_, found} =
        Macro.prewalk(clauses, [], fn
          {^name, meta, args} = node, acc when is_list(args) and length(args) == arity ->
            issue =
              format_issue(issue_meta,
                message:
                  "#{name}/#{arity} calls itself locally inside receive: the process never moves to code loaded by a hot deploy. Call __MODULE__.#{name}(...).",
                trigger: Atom.to_string(name),
                line_no: meta[:line]
              )

            {node, [issue | acc]}

          node, acc ->
            {node, acc}
        end)

      found
    end
  end
end
