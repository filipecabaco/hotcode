defmodule Hotcode.NewApps do
  @moduledoc """
  Adds an application the node's release does not have: a new dependency, with its
  supervision tree.

  A patch carries the application's `.app` file beside its modules. The loader installs it
  BEFORE it switches any existing code: nothing calls the new modules yet and no process is
  suspended, so a start that fails is undone (stop, unload, purge) with the node untouched.
  A rollback does the reverse: the old code back first, then the application stopped.

  Three parties have to agree: the builder (`mix hotcode.build --add-app NAME`), the signers
  (`add_apps` in the statement) and the node's operator, who lists it in
  `config :hotcode, allow_new_apps: [:name]` and its modules in `allowed_prefixes`. Or, once for
  every dependency, `config :hotcode, sync_deps: :signed`: the signers' word is then enough, but
  the application's modules must have names that are free on the node. `Hotcode.RemovedApps` is
  the other direction.

  Refused:

    * an application that requires one the node does not have (and the patch does not add)
    * one that depends on Hotcode, directly or not: stored patches are replayed while Hotcode
      starts, and starting it there would never return
    * NIF or `@on_load` modules, and `included_applications`

  It is started `:temporary`, so that its exit cannot take the node down. Nothing restarts it
  if it does exit. `priv/` is not shipped. It is configured by the `env` of its `.app` file;
  persistent environment the node already holds for it wins over that.
  """

  require Logger

  alias Hotcode.{Audit, Bundle, RemovedApps}

  @type installed :: %{app: atom(), modules: [module()]}

  @doc """
  Splits `bundle` into the applications still to be added and the rest of the patch. An
  application this node already has (an image built with it, at boot replay) stays in the
  rest, where its modules are compared like any others.
  """
  @spec split(Bundle.t()) :: {[{String.t(), binary()}], Bundle.t()}
  def split(%Bundle{new_apps: new_apps} = bundle) do
    pending = for {name, spec} <- Enum.sort(new_apps), not loaded?(name), do: {name, spec}
    names = for {name, _} <- pending, do: name
    theirs = for {mod, app} <- bundle.apps, app in names, do: mod

    {pending, %{bundle | modules: Map.drop(bundle.modules, theirs), new_apps: %{}}}
  end

  @doc "Whether this node would add them: `:ok` or why not. Changes nothing."
  @spec check(Bundle.t()) :: :ok | {:error, {:new_app, String.t(), term()}}
  def check(%Bundle{} = bundle) do
    with {:ok, _specs} <- prepare(bundle), do: :ok
  end

  @doc """
  Loads and starts the pending applications of `bundle`, in the order they require each other.
  All or nothing: a failure removes the ones already added.
  """
  @spec install(Bundle.t()) :: {:ok, [installed()]} | {:error, term()}
  def install(%Bundle{} = bundle) do
    with {:ok, specs} <- prepare(bundle), do: install(specs, bundle, [])
  end

  @doc "Stops, unloads and purges applications `install/1` added, last first."
  @spec uninstall([installed()]) :: :ok
  def uninstall(installed) do
    for %{app: app, modules: modules} <- Enum.reverse(installed) do
      _ = Application.stop(app)
      _ = Application.unload(app)

      for mod <- modules do
        :code.purge(mod)
        :code.delete(mod)
        :code.purge(mod)
      end

      # an earlier patch may have removed one of this name that others still list
      RemovedApps.placeholder(app, :temporary)
    end

    :ok
  end

  defp install([], _bundle, done), do: {:ok, Enum.reverse(done)}

  defp install([%{app: app, modules: modules, spec: spec} | rest], bundle, done) do
    added = %{app: app, modules: modules}
    RemovedApps.clear(app)

    with :ok <- load_modules(modules, bundle),
         :ok <- :application.load(spec),
         {:ok, _} <- Application.ensure_all_started(app, :temporary) do
      Audit.record(:app_added, %{app: app, version: bundle.version})
      Logger.info("hotcode: added application #{app}")
      install(rest, bundle, [added | done])
    else
      {:error, reason} ->
        uninstall(Enum.reverse([added | done]))
        {:error, {:new_app, Atom.to_string(app), {:start_failed, reason}}}
    end
  end

  # the path is a label: nothing is read from or written to disk
  defp load_modules(modules, bundle) do
    Enum.reduce_while(modules, :ok, fn mod, :ok ->
      case :code.load_binary(mod, ~c"hotcode/#{mod}.beam", bundle.modules[mod].binary) do
        {:module, ^mod} -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, {:load_failed, mod, reason}}}
      end
    end)
  end

  # -> {:ok, [%{app:, modules:, spec:}]} in start order
  defp prepare(bundle) do
    {pending, _rest} = split(bundle)
    names = for {name, _} <- pending, do: name

    with {:ok, specs} <- specs(pending, bundle),
         :ok <- requirements(specs, names) do
      {:ok, order(specs)}
    end
  end

  defp specs(pending, bundle) do
    Enum.reduce_while(pending, {:ok, []}, fn {name, text}, {:ok, acc} ->
      case spec(name, text, bundle) do
        {:ok, spec} -> {:cont, {:ok, [spec | acc]}}
        {:error, reason} -> {:halt, {:error, {:new_app, name, reason}}}
      end
    end)
  end

  defp spec(name, text, bundle) do
    modules = for {mod, ^name} <- bundle.apps, is_map_key(bundle.modules, mod), do: mod

    with :ok <- permitted(name, bundle),
         {:ok, {:application, app, props} = spec} <- parse(text),
         true <- Atom.to_string(app) == name or {:error, :name_mismatch},
         true <- Enum.sort(props[:modules] || []) == Enum.sort(modules) or {:error, :modules},
         true <- (props[:included_applications] || []) == [] or {:error, :included_applications},
         :ok <- plain(modules, bundle) do
      {:ok, %{app: app, modules: modules, spec: spec, requires: required(props)}}
    end
  end

  # before the file is parsed: parsing creates its atoms
  defp permitted(name, bundle) do
    listed = Application.get_env(:hotcode, :allow_new_apps, [])
    signed? = bundle.trust == :verified and RemovedApps.allowed?()

    if signed? or Enum.any?(listed, &(to_string(&1) == name)),
      do: :ok,
      else: {:error, :not_permitted}
  end

  # the .app file of a patch whose signatures were verified
  defp parse(text) do
    with {:ok, tokens, _} <- :erl_scan.string(String.to_charlist(text)),
         {:ok, {:application, app, props} = spec} when is_atom(app) and is_list(props) <-
           :erl_parse.parse_term(tokens) do
      {:ok, spec}
    else
      _ -> {:error, :bad_app_file}
    end
  end

  defp plain(modules, bundle) do
    Enum.reduce_while(modules, :ok, fn mod, :ok ->
      {:ok, {_, chunks}} = :beam_lib.chunks(bundle.modules[mod].binary, [:attributes, :imports])
      native = [{:erlang, :load_nif, 2}, {:erlang, :nif_error, 1}]

      if Keyword.has_key?(chunks[:attributes], :on_load) or
           Enum.any?(native, &(&1 in chunks[:imports])),
         do: {:halt, {:error, {:native_or_on_load, mod}}},
         else: {:cont, :ok}
    end)
  end

  defp required(props),
    do: (props[:applications] || []) -- (props[:optional_applications] || [])

  defp requirements(specs, names) do
    Enum.reduce_while(specs, :ok, fn %{app: app, requires: requires}, :ok ->
      case Enum.find_value(requires, &unmet(&1, names)) do
        nil -> {:cont, :ok}
        why -> {:halt, {:error, {:new_app, Atom.to_string(app), why}}}
      end
    end)
  end

  defp unmet(required, names) do
    cond do
      Atom.to_string(required) in names -> nil
      depends_on_hotcode?([required], MapSet.new()) -> {:depends_on_hotcode, required}
      loaded?(Atom.to_string(required)) or :code.lib_dir(required) != {:error, :bad_name} -> nil
      true -> {:missing_application, required}
    end
  end

  defp depends_on_hotcode?([], _seen), do: false
  defp depends_on_hotcode?([:hotcode | _], _seen), do: true

  defp depends_on_hotcode?([app | rest], seen) do
    if MapSet.member?(seen, app) do
      depends_on_hotcode?(rest, seen)
    else
      next = Application.spec(app, :applications) || []
      depends_on_hotcode?(next ++ rest, MapSet.put(seen, app))
    end
  end

  # an application after the ones it requires
  defp order(specs) do
    by_app = Map.new(specs, &{&1.app, &1})

    specs
    |> Enum.reduce({[], MapSet.new()}, &visit(&1, by_app, &2))
    |> elem(0)
    |> Enum.reverse()
  end

  defp visit(%{app: app, requires: requires} = spec, by_app, {done, seen}) do
    if MapSet.member?(seen, app) do
      {done, seen}
    else
      {done, seen} =
        requires
        |> Enum.flat_map(&List.wrap(by_app[&1]))
        |> Enum.reduce({done, MapSet.put(seen, app)}, &visit(&1, by_app, &2))

      {[spec | done], seen}
    end
  end

  defp loaded?(name) do
    Enum.any?(Application.loaded_applications(), fn {app, _, _} ->
      Atom.to_string(app) == name and not RemovedApps.removed?(app)
    end)
  end
end
