if Code.ensure_loaded?(Igniter) do
  defmodule Mix.Tasks.Hotcode.Install do
    @shortdoc "Installs Hotcode in your project (with Igniter)"
    @moduledoc """
    Installs Hotcode in a project:

        mix igniter.install hotcode

    (or, when `:hotcode` is already a dependency, `mix hotcode.install`). It

    * adds `config :hotcode` to `config/runtime.exs` for `:prod`: the `audience` (`--audience`,
      default `"prod"`), `allowed_prefixes` (your application's module prefix, plus `MyAppWeb`
      for a Phoenix application and the first segment of every other top-level `defmodule` under
      `lib/` that no other application owns, each named in a notice), `store_dir`
      (`--store-dir`, default `/var/lib/<app>/hotcode`) and `threshold: 1`;
    * adds Credo to your dev and test dependencies and the Hotcode rules to `.credo.exs`
      (`--no-credo` to skip), see `mix hotcode.check`;
    * on Elixir 1.17, adds `jason` (Hotcode reads JSON with it where `JSON` does not exist).

    It does **not** invent a signing key: a node with no `trusted_keys` refuses every deploy.
    Generate one with `mix hotcode.gen_key NAME` and add its public half to `trusted_keys`.

    ## Options

    * `--audience NAME`, the environment's name that every signed patch must carry
    * `--threshold N`, how many different signers a deploy needs (default 1: use 2 when it matters)
    * `--store-dir PATH`, where applied patches, the replay counter and the audit log live
    * `--no-credo`
    """
    use Igniter.Mix.Task

    alias Igniter.Project.{Config, Deps}
    alias Mix.Tasks.Hotcode.Credo.Install, as: CredoInstall

    @impl Igniter.Mix.Task
    def info(_argv, _parent) do
      %Igniter.Mix.Task.Info{
        group: :hotcode,
        example: "mix igniter.install hotcode --audience production",
        schema: [audience: :string, store_dir: :string, threshold: :integer, credo: :boolean],
        defaults: [audience: "prod", threshold: 1, credo: true]
      }
    end

    @impl Igniter.Mix.Task
    def igniter(igniter) do
      opts = igniter.args.options
      app = Igniter.Project.Application.app_name(igniter)
      prefix = igniter |> Igniter.Project.Module.module_name_prefix() |> inspect()
      store_dir = opts[:store_dir] || "/var/lib/#{app}/hotcode"

      {igniter, prefixes} = prefixes(igniter, app, prefix)

      prefixes
      |> Enum.reject(&(&1 in [prefix, prefix <> "Web"]))
      |> Enum.reduce(igniter, &extra_prefix_notice/2)
      |> configure_node(opts[:audience], prefixes, store_dir, opts[:threshold])
      |> jason_on_old_elixir()
      |> credo(opts[:credo])
      |> Igniter.add_notice("""
      Hotcode is installed and refuses every deploy until you trust a key. With `threshold: 1`
      one stolen key can deploy: for anything that matters use `--threshold 2` and two signers.

          mix hotcode.gen_key alice

      then add `trusted_keys: [%{name: "alice", public: "..."}]` to the `config :hotcode` in
      config/runtime.exs (the command prints the line). See the getting-started guide.

      allowed_prefixes: #{inspect(prefixes)}. A patch ships only modules under these names
      ("#{prefix}" does not match "#{prefix}Web"): add any namespace you ship that is not listed.

      Set `public_urls: ["https://this-node.example:4747"]` in the same `config :hotcode`, to the
      URLs clients use to reach this node. Without it a hostile entry in a fleet push list can
      relay a request the operator signed to this node (security guide, "The HTTP endpoint").
      """)
    end

    defp extra_prefix_notice(name, igniter) do
      Igniter.add_notice(
        igniter,
        "allowed_prefixes includes #{inspect(name)}: a top-level module defined under lib/. " <>
          "Every module named #{name} or #{name}.* can then be replaced by a signed patch; " <>
          "remove it from config/runtime.exs if that is not your code."
      )
    end

    # A value that is already configured stays: running the installer again must not lower a
    # threshold or change an audience somebody chose.
    defp configure_node(igniter, audience, prefixes, store_dir, threshold) do
      for {key, value} <- [
            audience: audience,
            allowed_prefixes: prefixes,
            store_dir: store_dir,
            threshold: threshold
          ],
          reduce: igniter do
        igniter ->
          Config.configure_runtime_env(igniter, :prod, :hotcode, [key], value,
            updater: fn zipper -> {:ok, zipper} end
          )
      end
    end

    # `MyApp` does not match `MyAppWeb`: a Phoenix application keeps its web modules there, and
    # an application may define other top-level namespaces under lib/ (`MyAppDatabase`)
    defp prefixes(igniter, app, prefix) do
      web =
        if Igniter.exists?(igniter, "lib/#{app}_web.ex") or Deps.has_dep?(igniter, :phoenix),
          do: [prefix <> "Web"],
          else: []

      {igniter, found} = lib_namespaces(igniter, app)
      {igniter, Enum.uniq([prefix | web] ++ Enum.sort(found))}
    end

    # The first segment of every TOP-LEVEL `defmodule` under lib/ (a nested `defmodule Plug`
    # inside `MyApp` is `MyApp.Plug`, and code inside a `@moduledoc` is text, so neither counts),
    # except a namespace that belongs to another application (Elixir's own, so that a
    # `Mix.Tasks.*` task does not open `Mix` to patches, or a dependency's: `defimpl` or a
    # `defmodule Plug.Something` must not open `Plug`).
    defp lib_namespaces(igniter, app) do
      igniter = Igniter.include_glob(igniter, "lib/**/*.ex")

      found =
        for source <- Rewrite.sources(igniter.rewrite),
            String.starts_with?(source.path, "lib/"),
            name <- top_level_namespaces(Rewrite.Source.get(source, :content)),
            name not in ["", "Elixir"],
            not other_app?(name, app),
            uniq: true,
            do: name

      {igniter, found}
    end

    defp top_level_namespaces(content) do
      case Code.string_to_quoted(content) do
        {:ok, {:__block__, _, forms}} -> Enum.flat_map(forms, &defmodule_namespace/1)
        {:ok, form} -> defmodule_namespace(form)
        {:error, _} -> []
      end
    end

    defp defmodule_namespace({:defmodule, _, [{:__aliases__, _, [first | _]}, _]})
         when is_atom(first),
         do: [Atom.to_string(first)]

    defp defmodule_namespace(_form), do: []

    # a module of that name exists here and is owned by an application other than this one
    defp other_app?(name, app) do
      mod = Module.concat([name])
      Code.ensure_loaded?(mod) and owner(mod) not in [nil, Atom.to_string(app)]
    end

    defp owner(mod) do
      case :application.get_application(mod) do
        {:ok, owner} -> Atom.to_string(owner)
        :undefined -> owner_from_path(:code.which(mod))
      end
    end

    # .../lib/<app>/ebin/<Module>.beam
    defp owner_from_path(path) when is_list(path) do
      case path |> to_string() |> Path.split() |> Enum.reverse() do
        [_beam, "ebin", owner | _] -> owner
        _ -> nil
      end
    end

    defp owner_from_path(_), do: nil

    # `JSON` is in Elixir from 1.18; before that Hotcode uses Jason (an optional dependency)
    defp jason_on_old_elixir(igniter) do
      if Version.match?(System.version(), "< 1.18.0"),
        do: Deps.add_dep(igniter, {:jason, "~> 1.4"}, on_exists: :skip),
        else: igniter
    end

    defp credo(igniter, false), do: igniter

    defp credo(igniter, _) do
      igniter
      |> Deps.add_dep({:credo, "~> 1.7", only: [:dev, :test], runtime: false}, on_exists: :skip)
      |> credo_config()
    end

    defp credo_config(igniter) do
      if Igniter.exists?(igniter, ".credo.exs"),
        do: Igniter.update_file(igniter, ".credo.exs", &add_plugin/1),
        else: Igniter.create_new_file(igniter, ".credo.exs", CredoInstall.fresh())
    end

    defp add_plugin(source) do
      source
      |> Rewrite.Source.get(:content)
      |> CredoInstall.install_into()
      |> patched_source(source)
    end

    defp patched_source({:patched, text}, source),
      do: Rewrite.Source.update(source, :content, text)

    defp patched_source({:already, _}, source), do: source

    defp patched_source(:manual, _source) do
      {:warning,
       ".credo.exs has no plugins list to extend: add {Hotcode.Credo.Plugin, []} to its " <>
         "plugins (mix hotcode.credo.install explains)"}
    end
  end
else
  defmodule Mix.Tasks.Hotcode.Install do
    @shortdoc "Installs Hotcode in your project (needs Igniter)"
    @moduledoc """
    Installs Hotcode in a project. This needs Igniter: run

        mix igniter.install hotcode

    (Igniter is a dependency of yours, not of Hotcode: `mix archive.install hex igniter_new`
    gives you `mix igniter.install` anywhere.) Without Igniter, follow the getting-started guide.
    """
    use Mix.Task

    @impl true
    def run(_argv) do
      Hotcode.CLI.fail(
        :usage,
        "mix hotcode.install needs Igniter: run `mix igniter.install hotcode` " <>
          "(mix archive.install hex igniter_new), or follow the getting-started guide"
      )
    end
  end
end
