if Code.ensure_loaded?(Credo.Check) do
  defmodule Hotcode.Credo.Check.HostedBehaviour do
    use Credo.Check,
      id: "HC0008",
      base_priority: :low,
      category: :design,
      explanations: [
        check: """
        A process whose behaviour is hosted by a library (`GenStage`, `Broadway`, `gen_event`)
        runs the LIBRARY's loop: the VM reports it as `{GenStage, :init, 1}`, not as your module.
        Hotcode finds the processes to suspend and migrate by that callback module, so by
        default these are not found: your `code_change/3` is not run and a struct in their
        state is not migrated.

        List the host in `config :hotcode, hosts: [GenStage, :gen_event]` (built in), or
        `{Host, mod_key, state_key}` / `{Host, {M, F}}` for another library: the deploy then
        reads your module out of the host's state and runs your `code_change/3` through the
        host's. Broadway is not built in and runs no `code_change/3` of yours; keep its state
        free of structs that change. Test the deploy.
        """
      ]

    @hosts [[:GenStage], [:Broadway]]

    @doc false
    def run(%Credo.SourceFile{} = source_file, params) do
      issue_meta = IssueMeta.for(source_file, params)
      Credo.Code.prewalk(source_file, &traverse(&1, &2, issue_meta))
    end

    defp traverse({:use, meta, [{:__aliases__, _, mod} | _]} = ast, issues, issue_meta)
         when mod in @hosts do
      {ast, [issue(issue_meta, meta[:line], Enum.join(mod, ".")) | issues]}
    end

    defp traverse({:@, meta, [{:behaviour, _, [:gen_event]}]} = ast, issues, issue_meta),
      do: {ast, [issue(issue_meta, meta[:line], "gen_event") | issues]}

    defp traverse(ast, issues, _), do: {ast, issues}

    defp issue(issue_meta, line, host) do
      format_issue(issue_meta,
        message:
          "A #{host} process is not found by Hotcode's migration (its callback module is #{host}, not yours) unless #{host} is listed in config :hotcode, :hosts: otherwise code_change/3 is not run and changed structs in its state are not migrated.",
        trigger: host,
        line_no: line
      )
    end
  end
end
