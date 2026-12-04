if Code.ensure_loaded?(Credo.Check) do
  defmodule Hotcode.Credo.Check.ProcessDictionaryState do
    use Credo.Check,
      id: "HC0016",
      base_priority: :normal,
      category: :design,
      explanations: [
        check: """
        A GenServer that keeps part of its state in the process dictionary (`Process.put/2` in
        `init/1` or a `handle_*` callback) hides it from a hot deploy: `code_change/3`,
        `Hotcode.Versioned` and struct migration only see the state the callbacks return. When
        a release changes what is stored under that key (a struct gains a field, a map becomes
        a list), the process keeps the old value under the new code.

            def init(opts) do
              Process.put(:config, %Config{}) # never migrated
              {:ok, %{}}
            end

            def init(opts) do
              {:ok, %{config: %Config{}}}     # migrated with the rest of the state
            end

        Keys starting with `$` (`:"$callers"`, `:"$ancestors"`) belong to OTP and are ignored.
        Logger metadata is set with `Logger.metadata/1` and is not flagged.
        """
      ]

    alias Hotcode.Credo.Funs

    @servers [GenServer, Hotcode.Versioned, :gen_server]
    @callbacks [:init, :handle_call, :handle_cast, :handle_info, :handle_continue]

    @doc false
    def run(%Credo.SourceFile{} = source_file, params) do
      issue_meta = IssueMeta.for(source_file, params)
      Credo.Code.prewalk(source_file, &traverse(&1, &2, issue_meta))
    end

    defp traverse({:defmodule, _, [_name, [do: body]]} = ast, issues, issue_meta) do
      exprs = Funs.exprs(body)

      if Funs.uses?(exprs, @servers) do
        found =
          for {:def, _, [head, [do: cb_body]]} <- exprs,
              callback?(head),
              issue <- puts(cb_body, issue_meta),
              do: issue

        {ast, found ++ issues}
      else
        {ast, issues}
      end
    end

    defp traverse(ast, issues, _), do: {ast, issues}

    defp callback?({:when, _, [head | _]}), do: callback?(head)
    defp callback?({name, _, args}) when is_list(args), do: name in @callbacks
    defp callback?(_), do: false

    defp puts(body, issue_meta) do
      {_, found} =
        Macro.prewalk(body, [], fn
          {{:., _, [{:__aliases__, _, [:Process]}, :put]}, meta, [key, _value]} = node, acc ->
            if otp_key?(key),
              do: {node, acc},
              else: {node, [issue(issue_meta, meta[:line]) | acc]}

          node, acc ->
            {node, acc}
        end)

      found
    end

    defp otp_key?(key) when is_atom(key), do: String.starts_with?(Atom.to_string(key), "$")
    defp otp_key?(_), do: false

    defp issue(issue_meta, line) do
      format_issue(issue_meta,
        message:
          "Process.put in a GenServer callback keeps state that a hot deploy does not migrate " <>
            "(code_change/3 and struct migration only see the returned state). Keep it in the state.",
        trigger: "Process.put",
        line_no: line
      )
    end
  end
end
