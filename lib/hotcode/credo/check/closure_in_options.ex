if Code.ensure_loaded?(Credo.Check) do
  defmodule Hotcode.Credo.Check.ClosureInOptions do
    use Credo.Check,
      id: "HC0012",
      base_priority: :high,
      category: :warning,
      param_defaults: [
        keys: [
          :configure,
          :after_connect,
          :measurement,
          :tag_values,
          :keep,
          :drop,
          :sni_fun,
          :verify_fun
        ]
      ],
      explanations: [
        check: """
        Some options are kept for the life of a process: a child spec is kept by its supervisor
        (and used again at every restart), a connection pool keeps its `configure:` and
        `after_connect:` callbacks, a metrics reporter keeps the `measurement:`, `tag_values:`,
        `keep:` and `drop:` functions of every metric, `:ssl` keeps `sni_fun:` and `verify_fun:`.
        An anonymous function or a capture of a LOCAL function given there points at the
        version of the module that built it, and fails with `:badfun` once a second hot deploy
        has replaced that module: at the next restart of the child, the next connection, the
        next metric event.

            # breaks after two deploys
            children = [{Task, fn -> warm_cache() end}]
            {Postgrex, configure: fn opts -> Keyword.put(opts, :password, secret()) end}
            summary("phoenix.endpoint.stop.duration", tag_values: &tags/1)

            # always the current code
            children = [{Task, &MyApp.Cache.warm/0}]
            {Postgrex, configure: {MyApp.Repo, :configure, []}}
            summary("phoenix.endpoint.stop.duration", tag_values: &MyApp.Telemetry.tags/1)

        `keys:` lists the option names looked at.
        """,
        params: [keys: "Option names whose value is kept for long (atoms)."]
      ]

    alias Hotcode.Credo.Funs

    @starters [Task, Agent]

    @doc false
    def run(%Credo.SourceFile{} = source_file, params) do
      issue_meta = IssueMeta.for(source_file, params)
      keys = Params.get(params, :keys, __MODULE__)
      Credo.Code.prewalk(source_file, &traverse(&1, &2, issue_meta, keys))
    end

    # {Task, fn -> ... end} / {Agent, &init/0}: a child spec, kept by the supervisor
    defp traverse({starter, value} = ast, issues, issue_meta, keys) do
      issues =
        if Funs.module_name(starter) in @starters and Funs.closure?(value) do
          [
            issue(
              issue_meta,
              Funs.closure_line(value),
              "{#{inspect(Funs.module_name(starter))}, fn}"
            )
            | issues
          ]
        else
          option(ast, issues, issue_meta, keys)
        end

      {ast, issues}
    end

    defp traverse(ast, issues, _, _), do: {ast, issues}

    # key: fn ... end in a keyword list; start: {M, :f, [fn ...]} in a child spec map
    defp option({key, value}, issues, issue_meta, keys) when is_atom(key) do
      cond do
        key in keys and Funs.closure?(value) ->
          [issue(issue_meta, Funs.closure_line(value), "#{key}:") | issues]

        key == :start and start_closure?(value) ->
          [issue(issue_meta, Funs.closure_line(value), "start:") | issues]

        true ->
          issues
      end
    end

    defp option(_, issues, _, _), do: issues

    defp start_closure?({:{}, _, [_mod, fun, args]}) when is_atom(fun) and is_list(args),
      do: Funs.closure?(args)

    defp start_closure?(_), do: false

    defp issue(issue_meta, line, where) do
      format_issue(issue_meta,
        message:
          "An anonymous function or local capture in #{where} is kept for the life of the process " <>
            "and fails with :badfun after the second hot deploy that replaces this module. Use &Mod.fun/arity or {Mod, :fun, args}.",
        trigger: where,
        line_no: line
      )
    end
  end
end
