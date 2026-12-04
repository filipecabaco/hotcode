if Code.ensure_loaded?(Credo.Check) do
  defmodule Hotcode.Credo.Check.DeriveOutsidePrefix do
    use Credo.Check,
      id: "HC0015",
      base_priority: :normal,
      category: :warning,
      param_defaults: [
        protocols: [
          Enumerable,
          Collectable,
          Inspect,
          String.Chars,
          List.Chars,
          JSON.Encoder
        ]
      ],
      explanations: [
        check: """
        `@derive Protocol` writes `defimpl Protocol, for: YourStruct` for you, so it has the same
        limit as `Hotcode.Credo.Check.ProtocolImplOutsidePrefix` (HC0007): the implementation
        module is named `Protocol.YourStruct` (`Inspect.MyApp.Event`), outside your
        `allowed_prefixes`, and the consolidated protocol it needs cannot be replaced by a
        patch. A patch that adds the struct, or changes the derived options (`only:`,
        `except:`), carries on WITHOUT the new implementation (`mix hotcode.build` warns,
        `:protocol_impl_not_shipped`): the old one keeps running, or the first call raises
        `Protocol.UndefinedError`.

            @derive {Inspect, except: [:secret]}   # a new or changed one needs a release
            defstruct [:id, :name, :secret]

        Ship a new or changed derived implementation with a release. The default list is the
        standard library's, as for HC0007; add a dependency's protocol (`Jason.Encoder`) to
        `protocols:` when its prefix is not in your `allowed_prefixes`. An `@derive` on a struct
        whose fields and options do not change is harmless: the check flags the line because
        it cannot know what a patch will change.
        """,
        params: [protocols: "Protocols from outside your allowed_prefixes (module names)."]
      ]

    alias Hotcode.Credo.Funs

    @doc false
    def run(%Credo.SourceFile{} = source_file, params) do
      issue_meta = IssueMeta.for(source_file, params)
      protocols = Params.get(params, :protocols, __MODULE__)
      Credo.Code.prewalk(source_file, &traverse(&1, &2, issue_meta, protocols))
    end

    defp traverse({:@, meta, [{:derive, _, [derived]}]} = ast, issues, issue_meta, protocols) do
      found =
        for entry <- List.wrap(derived),
            name = protocol(entry),
            name in protocols do
          format_issue(issue_meta,
            message:
              "@derive #{inspect(name)}: a new or changed derived implementation is not shipped by a hot patch " <>
                "(its module is outside allowed_prefixes and the consolidated protocol cannot be replaced): add it in a release.",
            trigger: "@derive",
            line_no: meta[:line]
          )
        end

      {ast, found ++ issues}
    end

    defp traverse(ast, issues, _, _), do: {ast, issues}

    # `Jason.Encoder` or `{Jason.Encoder, only: [...]}`
    defp protocol({mod, _opts}), do: Funs.module_name(mod)
    defp protocol(mod), do: Funs.module_name(mod)
  end
end
