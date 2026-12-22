defmodule Hotcode.Dependencies do
  @moduledoc """
  What a patch does to each dependency, decided by application rather than by module.

  A dependency change ships whole or the build is refused. Two changes cannot ship whole:

    * `:new`: the build needs an application the node does not have, so the deployed code would
      raise `UndefinedFunctionError`. `--add-app APP` ships it (`Hotcode.NewApps`), with status
      `:adds`, unless it has a `priv/` directory or is not part of the build (an OTP
      application).
    * `:partial`: a dependency changes but some of its changed modules are outside
      `allowed_prefixes`, so old and new code of it would run together. When its version stays
      the same (a git or path dependency) this needs proof that the code differs, by code
      digest: a dependency that was only built elsewhere is not refused.

  Either can be kept out on purpose (`mix hotcode.build --keep-dep APP`, status `:kept`): none of
  that application's modules ship. Otherwise a changed dependency has status `:ships`.

  "Needed" follows the `applications` and `included_applications` lists of the `.app` files,
  from the applications the node already runs. Optional applications, `runtime: false`
  dependencies and build tooling lying in `_build` are in none of those lists.

  A dependency the node runs and the project no longer has is `:gone`. No patch removes an
  application, so it stays loaded and running until a release. It is reported, not refused.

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
          status: :ships | :adds | :new | :partial | :kept | :gone,
          shipped: non_neg_integer(),
          skipped: [String.t()],
          priv: boolean()
        }

  @doc """
  The entries for the applications that are new, change or are gone, sorted by name.

  `dirs` is `[{app, ebin_dir}]`, `running` the node's `%{app_name => version}`. Options:
  `:shipped` and `:skipped` (`%{app => [module_name]}`), `:keep`, `:add` and `:own` (application names),
  `:proven` (the module names whose code certainly differs), `:project` (every application the
  project has now; default: those in `dirs`) and `:from_build` (`running` came from a build, not a
  node).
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
        "(--add-app #{e.app} adds it)"

  def describe(%{status: :adds} = e),
    do: "#{e.app} (new) #{e.to}: ADDED and started, #{e.shipped} module(s)"

  def describe(%{status: :gone} = e),
    do:
      "#{e.app} #{e.from}: no longer a dependency, but NOT removed: it stays loaded and running " <>
        "on the node until a release"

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

    for {app, from} <- running, app not in expected do
      entry(app, from, nil, :gone, opts, nil)
    end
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
