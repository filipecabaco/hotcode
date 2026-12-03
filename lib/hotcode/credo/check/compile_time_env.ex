if Code.ensure_loaded?(Credo.Check) do
  defmodule Hotcode.Credo.Check.CompileTimeEnv do
    use Credo.Check,
      id: "HC0010",
      base_priority: :normal,
      category: :warning,
      explanations: [
        check: """
        `@setting Application.get_env(...)`, `Application.compile_env(...)` and `System.get_env(...)`
        in a module attribute (or at the top of a module body) are read when the module is COMPILED.
        A hot patch carries the value of the machine and environment that built it, and keeps it
        until the next release: not the runtime configuration the node has now. A build with the
        wrong `MIX_ENV`, or from a machine with other environment variables, ships the wrong value.

        Read configuration at runtime (`Application.get_env/3` inside a function), or build with
        the release's environment (`MIX_ENV=prod`) and check what the module captures.
        """
      ]

    @compile_calls [
      {[:Application], [:get_env, :fetch_env, :fetch_env!, :compile_env, :compile_env!]},
      {[:System], [:get_env, :fetch_env, :fetch_env!]}
    ]

    @doc false
    def run(%Credo.SourceFile{} = source_file, params) do
      issue_meta = IssueMeta.for(source_file, params)
      Credo.Code.prewalk(source_file, &traverse(&1, &2, issue_meta))
    end

    # @attr Application.get_env(...)
    defp traverse({:@, _, [{attr, _, [value]}]} = ast, issues, issue_meta)
         when attr not in [:moduledoc, :doc, :typedoc, :spec, :type, :callback, :behaviour] do
      {_, found} =
        Macro.prewalk(value, [], fn
          {{:., _, [mod, fun]}, meta, _} = node, acc ->
            if compile_call?(mod, fun),
              do: {node, [issue(issue_meta, meta[:line], attr, fun) | acc]},
              else: {node, acc}

          node, acc ->
            {node, acc}
        end)

      {ast, found ++ issues}
    end

    defp traverse(ast, issues, _), do: {ast, issues}

    defp compile_call?({:__aliases__, _, mod}, fun),
      do: Enum.any?(@compile_calls, fn {m, funs} -> m == mod and fun in funs end)

    defp compile_call?(_, _), do: false

    defp issue(issue_meta, line, attr, fun) do
      format_issue(issue_meta,
        message:
          "@#{attr} is set from #{fun} at compile time: a hot patch freezes the value of the build, not the node's runtime configuration.",
        trigger: "@#{attr}",
        line_no: line
      )
    end
  end
end
