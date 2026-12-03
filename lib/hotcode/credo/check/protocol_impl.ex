if Code.ensure_loaded?(Credo.Check) do
  defmodule Hotcode.Credo.Check.ProtocolImplOutsidePrefix do
    use Credo.Check,
      id: "HC0007",
      base_priority: :normal,
      category: :warning,
      param_defaults: [
        protocols: [Enumerable, Collectable, Inspect, String.Chars, List.Chars, JSON.Encoder]
      ],
      explanations: [
        check: """
        The module that `defimpl Protocol, for: Type` creates is named `Protocol.Type`. For a
        protocol from the standard library that name does not start with your application's
        prefix (`String.Chars.MyApp.Money`), so Hotcode's `allowed_prefixes` policy does not let
        a hot patch ship it. Shipping it would not be enough anyway: protocols are consolidated,
        and a new implementation only takes effect once the consolidated protocol itself (here
        `String.Chars`, a standard-library module) is replaced, which no patch may do. A patch
        that adds or changes such an implementation carries on WITHOUT it (`mix hotcode.build`
        warns, `:protocol_impl_not_shipped`), and the first call fails with
        `Protocol.UndefinedError`.

        Deploy a new implementation of a standard-library protocol with a release. (Protocols
        of your own, under your prefix, are shipped like any other module, consolidated
        protocol included. Add a dependency's protocol to `protocols:` when its prefix is not
        in your `allowed_prefixes`.)
        """,
        params: [protocols: "Protocols from outside your allowed_prefixes (module names)."]
      ]

    @doc false
    def run(%Credo.SourceFile{} = source_file, params) do
      issue_meta = IssueMeta.for(source_file, params)
      protocols = Params.get(params, :protocols, __MODULE__)
      Credo.Code.prewalk(source_file, &traverse(&1, &2, issue_meta, protocols))
    end

    defp traverse({:defimpl, meta, [protocol | _]} = ast, issues, issue_meta, protocols) do
      name = protocol |> Macro.expand(__ENV__) |> safe_module()

      if name in protocols do
        issue =
          format_issue(issue_meta,
            message:
              "An implementation of #{inspect(name)} is not shipped by a hot patch (its module name is outside allowed_prefixes, " <>
                "and the consolidated #{inspect(name)} it needs cannot be replaced): add it in a release.",
            trigger: "defimpl",
            line_no: meta[:line]
          )

        {ast, [issue | issues]}
      else
        {ast, issues}
      end
    end

    defp traverse(ast, issues, _, _), do: {ast, issues}

    defp safe_module(mod) when is_atom(mod), do: mod
    defp safe_module(_), do: nil
  end
end
