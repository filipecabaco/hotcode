defmodule Hotcode.Dependencies do
  @moduledoc """
  What a patch does to each dependency, decided by application rather than by module.

  A dependency change ships whole or the build is refused. Two changes cannot ship whole:

    * `:new`: the build needs an application the node does not have, so the deployed code would
      raise `UndefinedFunctionError`. `--add-app APP` ships it (`Hotcode.NewApps`), with status
      `:adds`, unless it has a `priv/` directory.
    * `:partial`: a dependency changes version but some of its changed modules are outside
      `allowed_prefixes`, so old and new code of it would run together.

  Either can be kept out on purpose (`mix hotcode.build --keep-dep APP`, status `:kept`): none of
  that application's modules ship. Otherwise a changed dependency has status `:ships`.

  "Needed" follows the `applications` and `included_applications` lists of the `.app` files,
  from the applications the node already runs. Optional applications, `runtime: false`
  dependencies and build tooling lying in `_build` are in none of those lists.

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
          status: :ships | :adds | :new | :partial | :kept,
          shipped: non_neg_integer(),
          skipped: [String.t()],
          priv: boolean()
        }

  @doc """
  The entries for the applications that are new or change version, sorted by name.

  `dirs` is `[{app, ebin_dir}]`, `running` the node's `%{app_name => version}`. Options:
  `:shipped` and `:skipped` (`%{app => [module_name]}`), `:keep`, `:add` and `:own` (application names),
  and `:from_build` (`running` came from a build, not a node).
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
      added(specs, running, opts) ++ changed(specs, running, opts),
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

  def describe(%{status: :new} = e),
    do:
      "#{e.app} (new) #{e.to}: BLOCKED, the node does not have this application " <>
        "(--add-app #{e.app} adds it)"

  def describe(%{status: :adds} = e),
    do: "#{e.app} (new) #{e.to}: ADDED and started, #{e.shipped} module(s)"

  def describe(%{status: :partial} = e),
    do:
      "#{e.app} #{e.from} -> #{e.to}: BLOCKED, #{length(e.skipped)} changed module(s) outside " <>
        "allowed_prefixes: #{sample(e.skipped)}"

  def describe(%{status: :kept} = e),
    do: "#{e.app} #{e.from || "(new)"}: kept as the node has it (--keep-dep), not shipped"

  def describe(e) do
    priv = if e.priv, do: ". Its priv/ is not shipped", else: ""
    "#{e.app} #{e.from} -> #{e.to}: ships #{e.shipped} module(s)#{priv}"
  end

  defp sample(names) do
    shown = names |> Enum.take(4) |> Enum.join(", ")
    if length(names) > 4, do: shown <> ", ...", else: shown
  end

  # applications the running ones need that the node does not have
  defp added(specs, running, opts) do
    roots = for {app, _} <- specs, Map.has_key?(running, app), do: app

    for app <- reachable(roots, specs, MapSet.new()),
        app != "hotcode",
        not Map.has_key?(running, app),
        is_map_key(specs, app) or not Keyword.get(opts, :from_build, false) do
      entry(app, nil, version(specs[app]), new_status(app, specs[app], opts), opts, specs[app])
    end
  end

  defp new_status(app, spec, opts) do
    cond do
      app in Keyword.get(opts, :keep, []) -> :kept
      app not in Keyword.get(opts, :add, []) or priv?(spec) -> :new
      runtime(Map.get(Keyword.get(opts, :skipped, %{}), app, [])) != [] -> :partial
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
        to != nil and from != to do
      entry(app, from, to, status(app, opts), opts, spec)
    end
  end

  defp status(app, opts) do
    cond do
      app in Keyword.get(opts, :keep, []) -> :kept
      app in Keyword.get(opts, :own, []) -> :ships
      runtime(Map.get(Keyword.get(opts, :skipped, %{}), app, [])) != [] -> :partial
      true -> :ships
    end
  end

  # Mix tasks ship with many libraries, outside their prefix, and are build tooling
  defp runtime(modules), do: Enum.reject(modules, &String.starts_with?(&1, "Elixir.Mix.Tasks."))

  defp entry(app, from, to, status, opts, spec) do
    %{
      app: app,
      from: from,
      to: to,
      status: status,
      shipped: length(Map.get(Keyword.get(opts, :shipped, %{}), app, [])),
      skipped: Enum.sort(Map.get(Keyword.get(opts, :skipped, %{}), app, [])),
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
