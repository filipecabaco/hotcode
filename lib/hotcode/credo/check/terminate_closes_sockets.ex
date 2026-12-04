if Code.ensure_loaded?(Credo.Check) do
  defmodule Hotcode.Credo.Check.TerminateClosesSockets do
    use Credo.Check,
      id: "HC0011",
      base_priority: :high,
      category: :warning,
      explanations: [
        check: """
        `Hotcode.Swap` replaces a process with a fresh one and hands its sockets to the new
        process before the old one is stopped. The old process's `terminate/2` (`terminate/3`
        for `:gen_statem`) still runs, and a socket can be closed by any process, not only its
        owner: a `terminate` that closes its socket or port, or stops its listener, closes the
        connection the new process was about to take over. The swap reports
        `{:error, {:closed_in_terminate, ports}}`, and the client is gone.

        Skip what was handed over when `Hotcode.Swap.swapping?/0` is true:

            # closes the socket the replacement was given
            def terminate(_reason, state), do: :gen_tcp.close(state.socket)

            # keeps it open during a swap, closes it on any other stop
            def terminate(_reason, state) do
              unless Hotcode.Swap.swapping?(), do: :gen_tcp.close(state.socket)
            end

        The rule reads the body of `terminate` only: a close done in a helper it calls is not
        seen.
        """
      ]

    # {module path, functions}: closing a socket or a port, stopping a listener
    @closers [
      {[:gen_tcp], [:close, :shutdown]},
      {[:gen_udp], [:close]},
      {[:gen_sctp], [:close]},
      {[:ssl], [:close, :shutdown]},
      {[:socket], [:close, :shutdown]},
      {[:inet], [:close]},
      {[:erlang], [:port_close]},
      {[:Port], [:close]},
      {[:ranch], [:stop_listener]},
      {[:cowboy], [:stop_listener]},
      {[:ThousandIsland], [:stop]}
    ]

    @otp [[:GenServer], [:gen_server], [:gen_statem], [:GenStateMachine], [:Hotcode, :Versioned]]

    @doc false
    def run(%Credo.SourceFile{} = source_file, params) do
      issue_meta = IssueMeta.for(source_file, params)
      Credo.Code.prewalk(source_file, &traverse(&1, &2, issue_meta))
    end

    defp traverse({:defmodule, _, [_name, [do: body]]} = ast, issues, issue_meta) do
      exprs = exprs(body)

      if Enum.any?(exprs, &otp?/1) do
        found =
          for {:def, _, [head, [do: fun_body]]} <- exprs,
              terminate?(head),
              not consults_swapping?(fun_body),
              issue <- closes(fun_body, issue_meta),
              do: issue

        {ast, found ++ issues}
      else
        {ast, issues}
      end
    end

    defp traverse(ast, issues, _), do: {ast, issues}

    defp exprs({:__block__, _, list}), do: list
    defp exprs(single), do: [single]

    defp otp?({:use, _, [{:__aliases__, _, mod} | _]}), do: mod in @otp
    defp otp?({:@, _, [{:behaviour, _, [{:__aliases__, _, mod}]}]}), do: mod in @otp
    defp otp?({:@, _, [{:behaviour, _, [mod]}]}) when is_atom(mod), do: [mod] in @otp
    defp otp?(_), do: false

    defp terminate?({:when, _, [head | _]}), do: terminate?(head)
    defp terminate?({:terminate, _, args}) when is_list(args), do: length(args) in [2, 3]
    defp terminate?(_), do: false

    # `Hotcode.Swap.swapping?()`, or `Swap.swapping?()` through an alias
    defp consults_swapping?(body) do
      {_, found?} =
        Macro.prewalk(body, false, fn
          {{:., _, [{:__aliases__, _, mod}, :swapping?]}, _, []} = node, acc ->
            {node, acc or List.last(mod) == :Swap}

          node, acc ->
            {node, acc}
        end)

      found?
    end

    defp closes(body, issue_meta) do
      {_, found} =
        Macro.prewalk(body, [], fn
          {{:., _, [mod, fun]}, meta, _} = node, acc ->
            case closer(mod, fun) do
              nil -> {node, acc}
              name -> {node, [issue(issue_meta, meta[:line], name) | acc]}
            end

          node, acc ->
            {node, acc}
        end)

      Enum.reverse(found)
    end

    # The alias parts are atoms already, from the AST of the project's own source that Credo
    # reads: one module name per alias written in that code.
    # sobelow_skip ["DOS.ModuleConcat"]
    defp closer({:__aliases__, _, mod}, fun),
      do: closer_name(mod, fun, inspect(Module.concat(mod)))

    defp closer(mod, fun) when is_atom(mod), do: closer_name([mod], fun, inspect(mod))
    defp closer(_, _), do: nil

    defp closer_name(mod, fun, shown) do
      if Enum.any?(@closers, fn {m, funs} -> m == mod and fun in funs end),
        do: "#{shown}.#{fun}"
    end

    defp issue(issue_meta, line, name) do
      format_issue(issue_meta,
        message:
          "terminate calls #{name} without checking Hotcode.Swap.swapping?/0: during a swap it " <>
            "closes what was handed to the replacement process.",
        trigger: name,
        line_no: line
      )
    end
  end
end
