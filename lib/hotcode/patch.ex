defmodule Hotcode.Patch do
  @moduledoc """
  Builds the smallest patch that turns what a node runs (`Hotcode.Manifest`) into
  your local build.

  It diffs the *whole* build by code digest (`Hotcode.Hash.code/1`, or the beam MD5 when the
  manifest has no digest), so anything the compiler rebuilt differently is included: callers that
  inlined a changed macro or module
  attribute, modules affected by a changed dependency, and re-consolidated
  protocols. Nothing has to be listed by hand.

  A module is shipped when it differs from the node's, or when the node does
  not have it but a running app owns it. A node module is removed when its app is
  part of your build but the module is gone. Hotcode itself, and apps the node is
  not running (dev tooling), are never shipped.

  `dirs` is `[{app_name | :consolidated, ebin_dir}]`; consolidated beams win over
  the regular beam of the same protocol.

  ## Dependencies ship whole

  A build that needs an application the node does not have, or that would ship only part of a
  changed dependency, is refused with `{:error, {:dependencies, entries}}`
  (`Hotcode.Dependencies`). `opts[:keep]` names applications to leave out entirely;
  `opts[:own]` names the project's own applications, `opts[:project]` every
  application it has now, dependencies included, and `opts[:elsewhere]` the dependencies
  `mix.exs` has for another environment only. The summary lists every new, changed or removed
  application under `:dependencies`. `opts[:add]` names new applications to ship with their
  `.app` files (`Hotcode.NewApps`); they are listed under `:new_apps`. `opts[:remove]` (default
  `false`) asks the node to remove the ones the project no longer has (`Hotcode.RemovedApps`), if
  the manifest says the node allows it; they are listed, with their versions, under
  `:remove_apps`.

  ## Which module policy applies

  Two prefix lists can limit what ships: `opts[:allowed_prefixes]` (the builder's own
  `config :hotcode, allowed_prefixes:`, passed by `mix hotcode.build`) and the
  `allowed_prefixes` the manifest reports for the node. A module ships only when every list that
  is present allows it, so a manifest (which may be a file anyone handed you) can narrow what a
  build contains but never widen it. Module names from the manifest are compared as strings and
  never turned into atoms on the build machine.

  One exception: when the manifest says the node takes the signers' word for dependencies
  (`sync_deps`), an application named in `opts[:add]` ships whatever its prefix, with only modules
  the node does not have.

  ## Protocol implementations that cannot ship

  `defimpl String.Chars, for: MyApp.Money` compiles to `String.Chars.MyApp.Money`, outside
  `allowed_prefixes`, and only takes effect once the consolidated `String.Chars` (a
  standard-library module) is replaced too. Neither can ship, so such an implementation
  is left out, and the summary carries a `:warn` finding (`:protocol_impl_not_shipped`)
  per implementation, also written to standard error, because the deployed code will
  raise `Protocol.UndefinedError` until a release brings it. See the security guide for
  why the policy does not make an exception.
  """

  @spec build(map(), [{atom(), Path.t()}], keyword()) ::
          {:ok, binary(), map()} | :no_changes | {:no_changes, [String.t()]} | {:error, term()}
  def build(remote, dirs, opts \\ []) do
    local = read(dirs)
    remote_modules = remote["modules"]
    add = Keyword.get(opts, :add, [])
    remote_apps = remote["apps"] |> Map.keys() |> MapSet.new() |> MapSet.union(MapSet.new(add))

    local_apps =
      for {app, _} <- dirs, app != :consolidated, into: MapSet.new(), do: Atom.to_string(app)

    changed =
      for {name, %{md5: md5, hash: hash, app: app}} <- local,
          app != :hotcode,
          ship?(remote_modules[name], md5, hash, app, remote_apps),
          do: name

    removed =
      for {name, %{"app" => app}} <- remote_modules,
          app in local_apps,
          app != "hotcode",
          not Map.has_key?(local, name),
          do: name

    # Never ship what the module policy would refuse. Typical case: a dependency built in
    # another directory differs byte for byte (source paths live inside beams) although nothing
    # changed. Both the local policy (`:allowed_prefixes`) and the manifest's apply: the manifest
    # can only narrow what ships, never widen it. Names are tested as strings, BEFORE any atom is
    # made of them: the manifest may come from anywhere (`--manifest FILE`).
    allowed? = allowed_fun([Keyword.get(opts, :allowed_prefixes, []), remote_prefixes(remote)])
    added? = added_fun(remote, local, add)
    allowed? = &(allowed?.(&1) or added?.(&1))

    # a kept application ships nothing at all, so it is never half old and half new
    keep = Keyword.get(opts, :keep, [])
    app_of = fn name -> app_name(local[name], remote_modules[name]) end
    changed = Enum.reject(changed, &(app_of.(&1) in keep))
    removed = Enum.reject(removed, &(app_of.(&1) in keep))

    {changed, skipped_changed} = Enum.split_with(changed, allowed?)
    {removed, skipped_removed} = Enum.split_with(removed, allowed?)
    skipped = Enum.sort(skipped_changed ++ skipped_removed)
    findings = not_shipped_impls(skipped_changed, local)
    warn(findings)

    dependencies =
      Hotcode.Dependencies.report(dirs, remote["apps"],
        shipped: Enum.group_by(changed ++ removed, app_of),
        skipped: Enum.group_by(skipped, app_of),
        keep: keep,
        add: add,
        remove: remote["sync_deps"] == true and Keyword.get(opts, :remove, false),
        from_build: remote["source"] == "build",
        project: opts[:project],
        elsewhere: Keyword.get(opts, :elsewhere, []),
        requires: remote_requires(remote),
        proven:
          Enum.filter(changed ++ removed ++ skipped, &proven?(local[&1], remote_modules[&1])),
        own: Keyword.get(opts, :own, [])
      )

    case Hotcode.Dependencies.blocked(dependencies) do
      [] ->
        package(changed, removed, skipped, %{
          local: local,
          remote: remote,
          dirs: dirs,
          opts: opts,
          findings: findings,
          dependencies: dependencies
        })

      blocked ->
        {:error, {:dependencies, blocked}}
    end
  end

  # Does the code of a module in the diff certainly differ? It is new, or gone, or the node knew
  # the code digest it was compared by. An MD5 alone also differs when only the build path does.
  defp proven?(nil, _remote), do: true
  defp proven?(_local, nil), do: true
  defp proven?(_local, remote), do: is_binary(remote["hash"])

  # the application of a module: from the build, else (a removed module) from the node
  defp app_name(%{app: app}, _remote), do: Atom.to_string(app)
  defp app_name(nil, remote), do: remote["app"]

  defp package(changed, removed, skipped, ctx) do
    remove =
      for %{status: :removes, app: app, from: vsn} <- ctx.dependencies, into: %{}, do: {app, vsn}

    # what the node was asked before and kept is not worth a patch of its own
    kept = ctx.remote["kept_apps"] || %{}
    idle? = changed == [] and removed == [] and Enum.all?(remove, &is_map_key(kept, elem(&1, 0)))

    cond do
      not idle? -> pack(changed, removed, skipped, Map.put(ctx, :remove_apps, remove))
      skipped == [] -> :no_changes
      true -> {:no_changes, skipped}
    end
  end

  defp pack(changed, removed, skipped, %{local: local, dirs: dirs, opts: opts} = ctx) do
    entries = for name <- changed, do: {local[name].module, local[name].binary}
    version = Keyword.get_lazy(opts, :version, &default_version/0)

    apps =
      for name <- changed,
          (app = local[name].app) != :consolidated,
          into: %{},
          do: {local[name].module, app}

    versions = app_versions(changed, local, dirs)

    new_apps =
      for %{status: :adds, app: app} <- ctx.dependencies,
          {dir_app, dir} <- dirs,
          Atom.to_string(dir_app) == app,
          into: %{},
          do: {app, File.read!(Path.join(dir, "#{app}.app"))}

    with {:ok, binary} <-
           Hotcode.Bundle.build(entries, version,
             removed: removed,
             apps: apps,
             versions: versions,
             new_apps: new_apps
           ) do
      ctx = Map.merge(ctx, %{version: version, versions: versions, new_apps: Map.keys(new_apps)})
      {:ok, binary, summary(binary, changed, removed, skipped, ctx)}
    end
  end

  defp summary(binary, changed, removed, skipped, %{remote: remote} = ctx) do
    remote_modules = remote["modules"]
    new = for name <- changed, not Map.has_key?(remote_modules, name), do: name

    # md5 of every module this patch replaces or removes, as the node reported it.
    # The node refuses the patch unless it still runs exactly that code.
    base =
      for name <- changed ++ removed, into: %{} do
        {name, get_in(remote_modules, [name, "md5"])}
      end

    %{
      version: ctx.version,
      changed: Enum.sort(changed -- new),
      new: Enum.sort(new),
      removed: Enum.sort(removed),
      skipped: skipped,
      findings: ctx.findings,
      dependencies: ctx.dependencies,
      new_apps: ctx.new_apps,
      remove_apps: ctx.remove_apps,
      bumps: bumps(ctx.versions, remote["apps"]),
      base: base,
      bytes: byte_size(binary)
    }
  end

  defp remote_prefixes(%{"allowed_prefixes" => list}) when is_list(list),
    do: Enum.filter(list, &is_binary/1)

  defp remote_prefixes(_remote), do: []

  # absent from the manifest of a node older than 0.3.0
  defp remote_requires(%{"requires" => %{} = requires}) do
    for {app, list} <- requires, is_list(list), into: %{} do
      {app, Enum.filter(list, &is_binary/1)}
    end
  end

  defp remote_requires(_remote), do: %{}

  # Where a node takes the signers' word for dependencies, an added one ships whatever its prefix,
  # as long as the node has no module of the name.
  defp added_fun(%{"sync_deps" => true, "modules" => remote_modules}, local, add) do
    fn name ->
      not is_map_key(remote_modules, name) and Atom.to_string(local[name].app) in add and
        Hotcode.Trust.module_allowed?(local[name].module, ["*"])
    end
  end

  defp added_fun(_remote, _local, _add), do: fn _name -> false end

  # A name passes when every non-empty prefix list allows it (no list at all: everything
  # passes, as before). A name that is not an atom here (a module the node reports and the local
  # build no longer has) cannot be a core module, so only the prefix rule applies to it.
  defp allowed_fun(lists) do
    checks = for list <- lists, list != [], do: {list, Hotcode.Trust.module_allowed_fun(list)}
    fn name -> Enum.all?(checks, &name_allowed?(&1, name)) end
  end

  defp name_allowed?({prefixes, check}, name) do
    case existing_atom(name) do
      {:ok, mod} -> check.(mod)
      :error -> prefix_allowed?(String.replace_prefix(name, "Elixir.", ""), prefixes)
    end
  end

  defp existing_atom(name) do
    {:ok, String.to_existing_atom(name)}
  rescue
    ArgumentError -> :error
  end

  # the `allowed_prefixes` rule of `Hotcode.Trust` on a name: `MyApp` matches `MyApp` and
  # `MyApp.*`, `MyApp*` matches any name starting with `MyApp`; Hotcode itself never matches
  defp prefix_allowed?("Hotcode" <> _, _prefixes), do: false
  defp prefix_allowed?(name, prefixes), do: Enum.any?(prefixes, &prefix_match?(name, &1))

  defp prefix_match?(name, prefix) do
    if String.ends_with?(prefix, "*"),
      do: String.starts_with?(name, String.trim_trailing(prefix, "*")),
      else: name == prefix or String.starts_with?(name, prefix <> ".")
  end

  # version (from the `.app` file next to the beams) of every application a changed module belongs to
  defp app_versions(changed, local, dirs) do
    for app <- changed |> Enum.map(&local[&1].app) |> Enum.uniq(),
        app != :consolidated,
        dir = dirs[app],
        vsn = app_vsn(app, dir),
        into: %{},
        do: {app, vsn}
  end

  # The `.app` file of the project's own build output, never one received from elsewhere.
  # sobelow_skip ["DOS.Consult"]
  defp app_vsn(app, dir) do
    with {:ok, [{:application, ^app, props}]} <-
           :file.consult(String.to_charlist(Path.join(dir, "#{app}.app"))),
         vsn when is_list(vsn) <- props[:vsn] do
      to_string(vsn)
    else
      _ -> nil
    end
  end

  defp bumps(versions, running) do
    for {app, to} <- Enum.sort(versions),
        from = running[Atom.to_string(app)],
        kind = Hotcode.Semver.classify(from, to),
        kind != :same,
        do: %{app: app, from: from, to: to, kind: kind}
  end

  defp ship?(nil, _md5, _hash, app, remote_apps),
    do: app != :consolidated and Atom.to_string(app) in remote_apps

  # SHA-256 of the code when the node could prove what it runs, else the VM's MD5
  defp ship?(%{"hash" => remote}, _md5, local, _app, _apps) when is_binary(remote),
    do: remote != local

  defp ship?(%{"md5" => md5}, md5, _hash, _app, _apps), do: false
  defp ship?(_, _, _, _, _), do: true

  # A left-out module that is a protocol implementation (the beam says so: Elixir persists
  # `__impl__: [protocol: P, for: T]`) gets a finding: unlike a dependency that merely differs
  # byte for byte, the code being deployed may well depend on it.
  defp not_shipped_impls(skipped, local) do
    for name <- Enum.sort(skipped),
        {:ok, {_, [attributes: attrs]}} <- [:beam_lib.chunks(local[name].binary, [:attributes])],
        [protocol: protocol, for: type] <- [attrs[:__impl__]] do
      %{
        severity: :warn,
        code: :protocol_impl_not_shipped,
        module: name,
        protocol: inspect(protocol),
        for: inspect(type),
        message:
          "#{inspect(local[name].module)} (defimpl #{inspect(protocol)}, for: #{inspect(type)}) is NOT shipped: " <>
            "its module name is outside the node's allowed_prefixes, and it would only take effect once the " <>
            "consolidated #{inspect(protocol)} is replaced, which no patch may do. After this deploy " <>
            "#{inspect(protocol)} still has no implementation for #{inspect(type)} (Protocol.UndefinedError). " <>
            "Deploy it with a release."
      }
    end
  end

  defp warn(findings) do
    for %{message: message} <- findings, do: IO.puts(:stderr, "warning: " <> message)
    :ok
  end

  # The beams of the project's own build directories.
  # sobelow_skip ["Traversal.FileModule"]
  defp read(dirs) do
    # regular dirs first so consolidated beams overwrite them
    {consolidated, regular} = Enum.split_with(dirs, fn {app, _} -> app == :consolidated end)

    for {app, dir} <- regular ++ consolidated,
        path <- Path.wildcard(Path.join(dir, "*.beam")),
        into: %{} do
      bin = File.read!(path)
      {:ok, {mod, md5}} = :beam_lib.md5(bin)

      {Atom.to_string(mod),
       %{
         module: mod,
         binary: bin,
         md5: Base.encode16(md5),
         hash: Hotcode.Hash.code(bin),
         app: app
       }}
    end
  end

  # The git short SHA, or the time when there is no repository, or no git at all (a CI or deploy
  # container built from a source tree without .git: System.cmd raises on a missing executable).
  # `git` is the executable found on PATH, run with fixed arguments.
  # sobelow_skip ["CI.System"]
  defp default_version do
    with git when is_binary(git) <- System.find_executable("git"),
         {sha, 0} <- System.cmd(git, ["rev-parse", "--short", "HEAD"], stderr_to_stdout: true) do
      String.trim(sha)
    else
      _ -> DateTime.utc_now() |> DateTime.to_unix() |> Integer.to_string()
    end
  end
end
