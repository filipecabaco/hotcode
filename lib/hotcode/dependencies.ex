defmodule Hotcode.Dependencies do
  @moduledoc """
  What a patch does to each dependency, decided by application rather than by module.

  A dependency change ships whole or the build is refused. Two changes cannot ship whole:

    * `:new`: the build needs an application the node does not have, so the deployed code would
      raise `UndefinedFunctionError`. Adding it (`Hotcode.NewApps`) gives it the status
      `:adds`: `mix hotcode.build` asks, or takes `--sync-deps` or `--add-app APP`.
      Refused if it has a `priv/` directory or is not part of the build (an OTP application).
    * `:partial`: a dependency changes but some of its changed modules are outside
      `allowed_prefixes`, so old and new code of it would run together. When its version stays
      the same (a git or path dependency) this needs proof that the code differs, by code
      digest: a dependency that was only built elsewhere is not refused.

  Either can be kept out on purpose (`mix hotcode.build --keep-dep APP`, status `:kept`): none of
  that application's modules ship. Otherwise a changed dependency has status `:ships`.

  "Needed" follows the `applications` and `included_applications` lists of the `.app` files,
  from the applications the node already runs. Optional applications, `runtime: false`
  dependencies and build tooling lying in `_build` are in none of those lists.

  A dependency the node runs and the project no longer has is `:removes` when the build asks the
  node to remove it (`Hotcode.RemovedApps`), else `:gone`: it stays loaded and running until a
  release. Neither refuses a build. `--keep-dep` keeps it, with what it needs.
  `by` lists the applications that needed it when none of them stays. One that `mix.exs` still
  has, but for another environment, is `:other_env`: the build has the wrong `MIX_ENV`.

  Mix tasks do not run on a node, so leaving them out does not make an update partial.

  The project's own applications (`own`) are never `:partial`: what they leave out is reported
  with the modules that are not shipped.

  A node's manifest lists every application it has loaded. A manifest saved from a build
  (`mix hotcode.manifest`) lists only the applications of that build, so against one a new OTP
  or Elixir application cannot be told apart from one the release has, and is not reported.
  """

  @type entry :: %{
          app: String.t(),
          from: String.t() | nil,
          to: String.t() | nil,
          status: :ships | :adds | :new | :partial | :kept | :gone | :removes | :other_env,
          by: [String.t()],
          shipped: non_neg_integer(),
          skipped: [String.t()],
          priv: boolean()
        }

  @doc """
  The entries for the applications that are new, change or are gone, sorted by name.

  `dirs` is `[{app, ebin_dir}]`, `running` the node's `%{app_name => version}`. Options:
  `:shipped` and `:skipped` (`%{app => [module_name]}`), `:keep`, `:add` and `:own` (application names),
  `:proven` (the module names whose code certainly differs), `:project` (every application the
  project has now; default: those in `dirs`), `:elsewhere` (dependencies `mix.exs` has for another
  environment only), `:remove` (ask the node to remove what is gone), `:requires` (the node's `%{app => [required]}`) and `:from_build` (`running` came
  from a build, not a node).
  """
  @spec report([{atom(), Path.t()}], %{String.t() => String.t()}, keyword()) :: [entry()]
  def report(dirs, running, opts \\ []) do
    specs =
      for {app, dir} <- dirs,
          app not in [:consolidated, :hotcode],
          spec = read_spec(app, dir),
          into: %{},
          do: {Atom.to_string(app), {spec, dir}}

    Enum.sort_by(
      added(specs, running, opts) ++
        changed(specs, running, opts) ++ gone(dirs, running, opts),
      & &1.app
    )
  end

  @doc "The entries that refuse a build."
  @spec blocked([entry()]) :: [entry()]
  def blocked(entries), do: Enum.filter(entries, &(&1.status in [:new, :partial]))

  @doc "The names of the blocked entries that adding them as new applications could unblock."
  @spec addable([entry()]) :: [String.t()]
  def addable(blocked),
    do: for(%{status: :new, priv: false, to: to, app: app} when to != nil <- blocked, do: app)

  @doc "One line about an entry, for the build's output."
  @spec describe(entry()) :: String.t()
  def describe(%{status: :new, priv: true} = e),
    do: "#{e.app} (new) #{e.to}: BLOCKED, it has a priv/ directory, which no patch ships"

  def describe(%{status: :new, to: nil} = e),
    do:
      "#{e.app} (new): BLOCKED, the node does not have this application and it is not in your " <>
        "build, so no patch can add it (a release can)"

  def describe(%{status: :new} = e),
    do:
      "#{e.app} (new) #{e.to}: BLOCKED, the node does not have this application " <>
        "(--sync-deps or --add-app #{e.app} adds it)"

  def describe(%{status: :adds} = e),
    do: "#{e.app} (new) #{e.to}: ADDED and started, #{e.shipped} module(s)"

  def describe(%{status: :gone} = e),
    do:
      "#{e.app} #{e.from}: no longer a dependency#{only_for(e.by)}, but NOT removed: it stays " <>
        "loaded and running on the node until a release"

  def describe(%{status: :removes} = e),
    do:
      "#{e.app} #{e.from}: no longer a dependency#{only_for(e.by)}: REMOVED, unless something " <>
        "on the node still uses it"

  def describe(%{status: :other_env} = e),
    do:
      "#{e.app} #{e.from}: the node runs it, but mix.exs has it only for another environment. " <>
        "Check MIX_ENV matches the node's"

  def describe(%{status: :partial} = e),
    do:
      "#{e.app} #{change(e)}: BLOCKED, #{length(e.skipped)} changed module(s) outside " <>
        "allowed_prefixes: #{sample(e.skipped)}"

  def describe(%{status: :kept} = e),
    do: "#{e.app} #{e.from || "(new)"}: kept as the node has it (--keep-dep), not shipped"

  def describe(e) do
    priv = if e.priv, do: ". Its priv/ is not shipped", else: ""
    "#{e.app} #{e.from} -> #{e.to}: ships #{e.shipped} module(s)#{priv}"
  end

  defp only_for([]), do: ""
  defp only_for(apps), do: " (only #{Enum.join(apps, ", ")} needed it)"

  defp change(%{from: same, to: same}), do: "#{same} (same version)"
  defp change(e), do: "#{e.from || "(new)"} -> #{e.to}"

  defp sample(names) do
    shown = names |> Enum.take(4) |> Enum.join(", ")
    if length(names) > 4, do: shown <> ", ...", else: shown
  end

  # applications the running ones need that the node does not have, and those asked for
  defp added(specs, running, opts) do
    add = Keyword.get(opts, :add, [])
    roots = add ++ for {app, _} <- specs, Map.has_key?(running, app), do: app

    for app <- reachable(roots, specs, MapSet.new()),
        app != "hotcode",
        not Map.has_key?(running, app),
        is_map_key(specs, app) or app in add or not Keyword.get(opts, :from_build, false) do
      entry(app, nil, version(specs[app]), new_status(app, specs[app], opts), opts, specs[app])
    end
  end

  defp new_status(app, spec, opts) do
    cond do
      app in Keyword.get(opts, :keep, []) -> :kept
      spec == nil or app not in Keyword.get(opts, :add, []) or priv?(spec) -> :new
      runtime(modules(opts, :skipped, app)) != [] -> :partial
      true -> :adds
    end
  end

  defp reachable([], _specs, seen), do: Enum.to_list(seen)

  defp reachable([app | rest], specs, seen) do
    if MapSet.member?(seen, app),
      do: reachable(rest, specs, seen),
      else: reachable(required(specs[app]) ++ rest, specs, MapSet.put(seen, app))
  end

  # an application outside the build (OTP, Elixir) has no spec here: a leaf
  defp required(nil), do: []

  defp required({props, _dir}) do
    listed =
      Keyword.get(props, :applications, []) ++ Keyword.get(props, :included_applications, [])

    Enum.map(listed -- Keyword.get(props, :optional_applications, []), &Atom.to_string/1)
  end

  defp changed(specs, running, opts) do
    for {app, spec} <- specs,
        from = running[app],
        to = version(spec),
        to != nil and (from != to or half_changed?(app, opts)) do
      entry(app, from, to, status(app, opts), opts, spec)
    end
  end

  defp status(app, opts) do
    cond do
      app in Keyword.get(opts, :keep, []) -> :kept
      app in Keyword.get(opts, :own, []) -> :ships
      runtime(modules(opts, :skipped, app)) != [] -> :partial
      true -> :ships
    end
  end

  # The same version, but some of its code ships and some may not. Modules that differ only by
  # MD5 do not count: a build in another directory is enough for that.
  defp half_changed?(app, opts) do
    proven = Keyword.get(opts, :proven, [])
    changed? = fn key -> Enum.any?(runtime(modules(opts, key, app)), &(&1 in proven)) end

    app not in Keyword.get(opts, :own, []) and changed?.(:shipped) and changed?.(:skipped)
  end

  # what the node runs that the project no longer has
  defp gone(dirs, running, opts) do
    project = opts[:project] || for {app, _} <- dirs, do: Atom.to_string(app)
    expected = MapSet.new(["hotcode" | project] ++ platform())

    requires = Keyword.get(opts, :requires, %{})
    elsewhere = Enum.reject(Keyword.get(opts, :elsewhere, []), &(&1 in expected))
    elsewhere = closure(elsewhere, requires, MapSet.new())

    {other_env, gone} =
      running
      |> Enum.reject(fn {app, _} -> app in expected end)
      |> Enum.split_with(fn {app, _} -> app in elsewhere end)

    names = for {app, _} <- gone, do: app
    # one that is kept keeps what it needs
    keep =
      closure(Enum.filter(Keyword.get(opts, :keep, []), &(&1 in names)), requires, MapSet.new())

    for({app, from} <- other_env, do: entry(app, from, nil, :other_env, opts, nil)) ++
      for {app, from} <- gone do
        %{
          entry(app, from, nil, gone_status(app, keep, opts), opts, nil)
          | by: needed_by(app, requires, names)
        }
      end
  end

  defp gone_status(app, keep, opts) do
    cond do
      app in keep -> :kept
      Keyword.get(opts, :remove, false) -> :removes
      true -> :gone
    end
  end

  defp closure([], _requires, seen), do: seen

  defp closure([app | rest], requires, seen) do
    if app in seen,
      do: closure(rest, requires, seen),
      else: closure(Map.get(requires, app, []) ++ rest, requires, MapSet.put(seen, app))
  end

  # who needed it on the node, if they are all gone too
  defp needed_by(app, requires, gone) do
    by = for {other, list} <- requires, app in list, do: other
    if by -- gone == [], do: Enum.sort(by), else: []
  end

  # The applications of OTP and Elixir, by their directories: names from a manifest are never made
  # atoms, and Mix takes the unused ones off the code path.
  # The paths are this VM's own installation.
  # sobelow_skip ["Traversal.FileModule"]
  defp platform do
    for dir <- [:code.lib_dir(), Path.dirname(to_string(:code.lib_dir(:elixir)))],
        {:ok, names} <- [File.ls(dir)],
        name <- names,
        do: name |> String.split("-") |> hd()
  end

  defp modules(opts, key, app), do: opts |> Keyword.get(key, %{}) |> Map.get(app, [])

  # Mix tasks ship with many libraries, outside their prefix, and are build tooling
  defp runtime(modules), do: Enum.reject(modules, &String.starts_with?(&1, "Elixir.Mix.Tasks."))

  defp entry(app, from, to, status, opts, spec) do
    %{
      app: app,
      from: from,
      to: to,
      status: status,
      by: [],
      shipped: length(modules(opts, :shipped, app)),
      skipped: Enum.sort(modules(opts, :skipped, app)),
      priv: priv?(spec)
    }
  end

  defp version(nil), do: nil
  defp version({props, _dir}), do: props[:vsn] && to_string(props[:vsn])

  # The directory is the project's own build output.
  # sobelow_skip ["Traversal.FileModule"]
  defp priv?({_props, dir}),
    do: match?({:ok, [_ | _]}, dir |> Path.join("../priv") |> Path.expand() |> File.ls())

  defp priv?(nil), do: false

  # The `.app` file of the project's own build output, never one received from elsewhere.
  # sobelow_skip ["DOS.Consult"]
  defp read_spec(app, dir) do
    case :file.consult(String.to_charlist(Path.join(dir, "#{app}.app"))) do
      {:ok, [{:application, ^app, props}]} -> props
      _ -> nil
    end
  end
end
