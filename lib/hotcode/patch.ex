defmodule Hotcode.Patch do
  @moduledoc """
  Builds the smallest patch that turns what a node runs (`Hotcode.Manifest`) into
  your local build.

  Because it diffs the *whole* build by beam MD5, anything the compiler rebuilt is
  included automatically: callers that inlined a changed macro or module
  attribute, modules affected by a changed dependency, and re-consolidated
  protocols. Nothing has to be listed by hand.

  A module is shipped when its MD5 differs from the node's, or when the node does
  not have it but a running app owns it. A node module is removed when its app is
  part of your build but the module is gone. Hotcode itself, and apps the node is
  not running (dev tooling), are never shipped.

  `dirs` is `[{app_name | :consolidated, ebin_dir}]`; consolidated beams win over
  the regular beam of the same protocol.
  """

  @spec build(map(), [{atom(), Path.t()}], keyword()) ::
          {:ok, binary(), map()} | :no_changes | {:no_changes, [String.t()]} | {:error, term()}
  def build(remote, dirs, opts \\ []) do
    local = read(dirs)
    remote_modules = remote["modules"]
    remote_apps = remote["apps"] |> Map.keys() |> MapSet.new()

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

    # Never ship what the node's module policy would refuse. Typical case: a
    # dependency built in another directory differs byte for byte (source paths
    # live inside beams) although nothing changed.
    prefixes = Keyword.get(opts, :allowed_prefixes, remote["allowed_prefixes"] || [])

    {changed, skipped_changed} = split_allowed(changed, local, prefixes)
    removed_mods = Map.new(removed, &{&1, %{module: String.to_atom(&1)}})
    {removed, skipped_removed} = split_allowed(removed, removed_mods, prefixes)
    skipped = Enum.sort(skipped_changed ++ skipped_removed)

    if changed == [] and removed == [] do
      if skipped == [], do: :no_changes, else: {:no_changes, skipped}
    else
      entries = for name <- changed, do: {local[name].module, local[name].binary}
      removed_atoms = Enum.map(removed, &String.to_atom/1)
      version = Keyword.get_lazy(opts, :version, &default_version/0)

      apps =
        for name <- changed,
            (app = local[name].app) != :consolidated,
            into: %{},
            do: {local[name].module, app}

      versions = app_versions(changed, local, dirs)

      with {:ok, binary} <-
             Hotcode.Bundle.build(entries, version,
               removed: removed_atoms,
               apps: apps,
               versions: versions
             ) do
        new = for name <- changed, not Map.has_key?(remote_modules, name), do: name

        # md5 of every module this patch replaces or removes, as the node reported it.
        # The node refuses the patch unless it still runs exactly that code.
        base =
          for name <- changed ++ removed, into: %{} do
            {name, get_in(remote_modules, [name, "md5"])}
          end

        {:ok, binary,
         %{
           version: version,
           changed: Enum.sort(changed -- new),
           new: Enum.sort(new),
           removed: Enum.sort(removed),
           skipped: skipped,
           bumps: bumps(versions, remote["apps"]),
           base: base,
           bytes: byte_size(binary)
         }}
      end
    end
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

  defp split_allowed(names, _by_name, []), do: {names, []}

  defp split_allowed(names, by_name, prefixes) do
    Enum.split_with(names, fn name ->
      Hotcode.Trust.module_allowed?(by_name[name].module, prefixes)
    end)
  end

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

  defp default_version do
    case System.cmd("git", ["rev-parse", "--short", "HEAD"], stderr_to_stdout: true) do
      {sha, 0} -> String.trim(sha)
      _ -> DateTime.utc_now() |> DateTime.to_unix() |> Integer.to_string()
    end
  end
end
