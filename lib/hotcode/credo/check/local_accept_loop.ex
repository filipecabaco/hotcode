if Code.ensure_loaded?(Credo.Check) do
  defmodule Hotcode.Credo.Check.LocalAcceptLoop do
    use Credo.Check,
      id: "HC0014",
      base_priority: :high,
      category: :warning,
      param_defaults: [
        calls: [
          {:gen_tcp, :accept},
          {:ssl, :transport_accept},
          {:socket, :accept},
          {:gen_tcp, :recv},
          {:ssl, :recv},
          {:socket, :recv},
          {:gen_udp, :recv},
          {:socket, :recvfrom},
          {:socket, :recvmsg}
        ]
      ],
      explanations: [
        check: """
        A loop that waits in `:gen_tcp.accept`, `:ssl.transport_accept`, `:socket.accept` or a
        `recv` (`:gen_tcp`, `:gen_udp`, `:ssl`, `:socket`), and goes round by calling its own function WITHOUT the module name
        (`accept_loop(listen)`), stays on the version of the module it started on: a local call
        never switches to newly loaded code. After a hot deploy it keeps running the old code,
        Hotcode reports it as lingering code and refuses the next deploy that would purge it.
        It is not a `gen_server`, so it cannot be suspended either.

            defp accept_loop(listen) do
              {:ok, socket} = :gen_tcp.accept(listen)
              serve(socket)
              accept_loop(listen)                 # stays on the old code
            end

            def accept_loop(listen) do
              {:ok, socket} = :gen_tcp.accept(listen)
              serve(socket)
              __MODULE__.accept_loop(listen)      # picks up the new code
            end

        Better still, let a library own the accept loop (ThousandIsland, Ranch) and keep your
        code in its handler callbacks. A loop that only reads one body and returns is fine:
        disable the check on that line.
        """,
        params: [calls: "Blocking calls that make a recursive function a long-lived loop."]
      ]

    @doc false
    def run(%Credo.SourceFile{} = source_file, params) do
      issue_meta = IssueMeta.for(source_file, params)
      calls = Params.get(params, :calls, __MODULE__)
      Credo.Code.prewalk(source_file, &traverse(&1, &2, issue_meta, calls))
    end

    defp traverse({kind, _, [head, [do: body]]} = ast, issues, issue_meta, calls)
         when kind in [:def, :defp] do
      with {name, arity} <- name_arity(head),
           {mod, fun} <- blocking_call(body, calls),
           [line | _] <- self_calls(body, name, arity) do
        issue =
          format_issue(issue_meta,
            message:
              "#{name}/#{arity} waits in :#{mod}.#{fun} and calls itself locally: the loop never moves to " <>
                "code loaded by a hot deploy. Call __MODULE__.#{name}(...), or let a library own the loop.",
            trigger: Atom.to_string(name),
            line_no: line
          )

        {ast, [issue | issues]}
      else
        _ -> {ast, issues}
      end
    end

    defp traverse(ast, issues, _, _), do: {ast, issues}

    defp name_arity({:when, _, [head | _]}), do: name_arity(head)

    defp name_arity({name, _, args}) when is_atom(name) and is_list(args),
      do: {name, length(args)}

    defp name_arity(_), do: nil

    defp blocking_call(body, calls) do
      {_, found} =
        Macro.prewalk(body, nil, fn
          {{:., _, [mod, fun]}, _, args} = node, nil when is_atom(mod) and is_list(args) ->
            {node, if({mod, fun} in calls, do: {mod, fun})}

          node, acc ->
            {node, acc}
        end)

      found
    end

    # lines of local calls to the function itself (inside a `receive` is LocalReceiveLoop's)
    defp self_calls(body, name, arity) do
      {_, found} =
        Macro.prewalk(body, [], fn
          {:receive, _, _}, acc ->
            {:skip, acc}

          {:fn, _, _}, acc ->
            {:skip, acc}

          {^name, meta, args} = node, acc when is_list(args) and length(args) == arity ->
            {node, [meta[:line] | acc]}

          node, acc ->
            {node, acc}
        end)

      Enum.reverse(found)
    end
  end
end
