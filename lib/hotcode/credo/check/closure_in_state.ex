if Code.ensure_loaded?(Credo.Check) do
  defmodule Hotcode.Credo.Check.ClosureInState do
    use Credo.Check,
      id: "HC0003",
      base_priority: :high,
      category: :warning,
      explanations: [
        check: """
        An anonymous function, and a capture of a LOCAL function (`&helper/1`), points at the
        exact version of the module that created it. A process that keeps one in its state, or
        an ETS row, a `:persistent_term` or a message that carries one, calls code that stops
        existing: Hotcode keeps the displaced version of a module until the next deploy, so
        the function works for one more deploy and then fails with `:badfun`.

            # breaks after two deploys
            {:ok, %{on_done: fn r -> notify(r) end}}

            # always the current code
            {:ok, %{on_done: &MyApp.Notifier.notify/1}}
            {:ok, %{on_done: {MyApp.Notifier, :notify}}}
        """
      ]

    @callbacks [:init, :handle_call, :handle_cast, :handle_info, :handle_continue]
    @reply_tags [:ok, :noreply, :reply, :continue, :stop]
    @stores [
      {[:ets], [:insert, :insert_new]},
      {[:persistent_term], [:put]},
      {[:GenServer], [:cast, :call]},
      {[:Process], [:put, :send, :send_after]}
    ]

    @doc false
    def run(%Credo.SourceFile{} = source_file, params) do
      issue_meta = IssueMeta.for(source_file, params)
      Credo.Code.prewalk(source_file, &traverse(&1, &2, issue_meta))
    end

    # a GenServer callback: what it hands back as state is kept for good
    defp traverse({def, _, [{name, _, _} | _]} = ast, issues, issue_meta)
         when def in [:def, :defp] and name in @callbacks do
      {ast, find(ast, issue_meta) ++ issues}
    end

    # a callback with a guard: `def handle_call(msg, _from, s) when is_map(s)`
    defp traverse({def, _, [{:when, _, [{name, _, _} | _]} | _]} = ast, issues, issue_meta)
         when def in [:def, :defp] and name in @callbacks do
      {ast, find(ast, issue_meta) ++ issues}
    end

    # Kernel.send/2 is a local call
    defp traverse({:send, meta, [_pid, message]} = ast, issues, issue_meta) do
      case holds_closure(message) do
        nil -> {ast, issues}
        _ -> {ast, [issue(issue_meta, meta[:line], "send") | issues]}
      end
    end

    # stores outside callbacks (a helper that writes to ETS)
    defp traverse({{:., _, [mod, fun]}, _, args} = ast, issues, issue_meta)
         when is_list(args) do
      if store?(mod, fun) and Enum.any?(args, &holds_closure/1) do
        {ast, [issue(issue_meta, line_of(ast), "#{fun_name(mod, fun)}") | issues]}
      else
        {ast, issues}
      end
    end

    defp traverse(ast, issues, _), do: {ast, issues}

    # inside a callback only the tuples it returns are looked at
    defp find(callback_ast, issue_meta) do
      {_, found} =
        Macro.prewalk(callback_ast, [], fn
          {tag, value} = node, acc when tag in @reply_tags ->
            {node, flag(value, acc, issue_meta)}

          {:{}, _, [tag | rest]} = node, acc when tag in @reply_tags ->
            {node, Enum.reduce(rest, acc, &flag(&1, &2, issue_meta))}

          node, acc ->
            {node, acc}
        end)

      found
    end

    defp flag(value, acc, issue_meta) do
      case holds_closure(value) do
        nil -> acc
        line -> [issue(issue_meta, line, "returned state") | acc]
      end
    end

    # The closure, if the term is (or literally contains) one. Only literal containers are
    # searched: `Enum.map(xs, fn ... end)` inside a value is not stored, its result is.
    defp holds_closure({:fn, meta, _}), do: meta[:line]

    defp holds_closure({:&, meta, [{:/, _, [{name, _, ctx}, arity]}]})
         when is_atom(name) and is_atom(ctx) and is_integer(arity),
         do: meta[:line]

    # `&Mod.fun/1` is an external function: it always means the current code
    defp holds_closure({:&, _, [{:/, _, [_, _]}]}), do: nil

    # `&String.upcase(&1)` compiles to the external `&String.upcase/1`
    defp holds_closure({:&, meta, [expr]}) when not is_integer(expr) do
      if external_capture?(expr), do: nil, else: meta[:line]
    end

    defp holds_closure({:%{}, _, kvs}), do: first(kvs)
    # `%{state | key: value}`
    defp holds_closure({:|, _, [_, updates]}), do: holds_closure(updates)

    defp holds_closure({{:., _, [{:__aliases__, _, [:Map]}, put]}, _, [_, _, value]})
         when put in [:put, :put_new],
         do: holds_closure(value)

    defp holds_closure({:%, _, [_, map]}), do: holds_closure(map)
    defp holds_closure({:{}, _, elems}), do: first(elems)
    defp holds_closure({a, b}), do: first([a, b])
    defp holds_closure(list) when is_list(list), do: first(list)
    defp holds_closure(_), do: nil

    # `&(&1.field)` and `&(&1.fun(&2))` are anonymous functions, not external captures
    defp external_capture?({{:., _, [{:&, _, _}, _fun]}, _, _}), do: false

    defp external_capture?({{:., _, [_mod, _fun]}, _, args}) when is_list(args) and args != [] do
      args |> Enum.with_index(1) |> Enum.all?(fn {a, i} -> match?({:&, _, [^i]}, a) end)
    end

    defp external_capture?(_), do: false

    defp first(terms), do: Enum.find_value(terms, &holds_closure/1)

    defp store?({:__aliases__, _, mod}, fun) do
      Enum.any?(@stores, fn {m, funs} -> mod == m and fun in funs end)
    end

    defp store?(mod, fun) when is_atom(mod),
      do: Enum.any?(@stores, fn {m, funs} -> [mod] == m and fun in funs end)

    defp store?(_, _), do: false

    defp fun_name({:__aliases__, _, mod}, fun), do: "#{Enum.join(mod, ".")}.#{fun}"
    defp fun_name(mod, fun), do: "#{inspect(mod)}.#{fun}"

    defp line_of({_, meta, _}), do: meta[:line]

    defp issue(issue_meta, line, where) do
      format_issue(issue_meta,
        message:
          "An anonymous function or local capture kept in #{where} points at this version of the " <>
            "module and fails with :badfun after the second hot deploy that replaces the module. Use &Mod.fun/arity or {Mod, :fun}.",
        trigger: where,
        line_no: line
      )
    end
  end
end
