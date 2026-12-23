defmodule Hotcode.Manifest do
  @moduledoc """
  What a node is running right now: every loaded module's MD5 and owning app, the
  running apps, and the OTP/Elixir versions. `mix hotcode.deploy` diffs your local
  build against this, so there is no baseline to store or keep in sync: the live
  node is the baseline.

  The shape is JSON-friendly (string keys) so the same value works over HTTP and
  over distribution.

  ## A manifest saved at build time

  `from_build/2` (`mix hotcode.manifest --out manifest.json`) computes the same value from the
  beams of a build or of an assembled release, without any node, so that CI can later build a
  patch against it (`mix hotcode.build --manifest manifest.json`) without reaching production.

  It is a convenience, not a trust anchor. The node never takes the manifest's word for
  anything: it checks the patch's `base` (the MD5 of every module it replaces, which the build
  copied from the manifest) against the code it runs, its own OTP release, its audience, its
  `allowed_prefixes` and the signatures. A stale or wrong manifest can make the node refuse the
  patch (`:base_mismatch`, `:otp_mismatch`, `:policy_denied`, `:wrong_audience`); it cannot make
  it load anything it would not have loaded from a patch built against the live node.
  """

  def local do
    app_of =
      for {app, _, _} <- Application.loaded_applications(),
          mod <- Application.spec(app, :modules) || [],
          into: %{},
          do: {mod, Atom.to_string(app)}

    tracked = Hotcode.Loader.tracked()
    owners = Hotcode.Loader.owners()

    loaded =
      for {mod, file} <- :code.all_loaded(), file != :preloaded, into: %{} do
        md5 = mod.module_info(:md5)
        {mod, entry(md5, app_of[mod] || owners[mod], hash_of(mod, md5, tracked))}
      end

    # A node that loads lazily (dev, `mix run`) has not touched every module of
    # its apps yet. Report what the code server WOULD load, otherwise those
    # modules would look absent and get shipped for nothing. Releases load
    # everything at boot, so this is empty for them.
    not_yet_loaded =
      for {mod, app} <- app_of,
          not is_map_key(loaded, mod),
          {^mod, bin, _} <- [:code.get_object_code(mod)],
          into: %{} do
        {:ok, {_, md5}} = :beam_lib.md5(bin)
        {mod, entry(md5, app, Hotcode.Hash.code(bin))}
      end

    modules =
      loaded |> Map.merge(not_yet_loaded) |> Map.new(fn {mod, v} -> {Atom.to_string(mod), v} end)

    %{
      "node" => Atom.to_string(node()),
      # the hot patch on top and the commit the image was built from (`config :hotcode, commit:`):
      # what `--forward-only` compares with HEAD
      "running" => Hotcode.Loader.status().version,
      "commit" => Application.get_env(:hotcode, :commit),
      "audience" => Application.get_env(:hotcode, :audience),
      "allowed_prefixes" => Application.get_env(:hotcode, :allowed_prefixes, []),
      "otp" => System.otp_release(),
      "elixir" => System.version(),
      "apps" => app_versions(Hotcode.Loader.versions()),
      "requires" => requires(),
      "sync_deps" => Hotcode.RemovedApps.allowed?(),
      "kept_apps" => Hotcode.Loader.kept(),
      "modules" => modules
    }
  end

  @doc """
  `%{app_name => version}` of every loaded application. The `.app` file of a running
  application cannot change, so a version a deploy shipped (`shipped`) takes precedence:
  the next patch is classified against what the node runs now, not what it booted with.
  """
  def app_versions(shipped \\ %{}) do
    loaded()
    |> Map.new(fn {app, _, vsn} -> {Atom.to_string(app), to_string(vsn)} end)
    |> Map.merge(shipped)
  end

  # without those a patch removed
  defp loaded do
    for {app, _, _} = loaded <- Application.loaded_applications(),
        not Hotcode.RemovedApps.removed?(app),
        do: loaded
  end

  # what each loaded application lists in its `.app` file: for the project's own ones, the runtime
  # dependencies `mix.exs` had when the release was built
  defp requires do
    Map.new(loaded(), fn {app, _, _} ->
      {Atom.to_string(app), required(Application.spec(app))}
    end)
  end

  defp required(props) do
    for key <- [:applications, :included_applications],
        app <- props[key] || [],
        do: Atom.to_string(app)
  end

  defp entry(md5, app, hash),
    do: %{"md5" => Base.encode16(md5), "app" => app, "hash" => hash}

  # The code digest of what is loaded, but only when we can PROVE which beam it
  # is: the binary we loaded ourselves, or the one on disk if its MD5 equals the
  # loaded module's. Otherwise nil and callers fall back to the MD5.
  defp hash_of(mod, md5, tracked) do
    bin = loaded_binary(mod, tracked)

    with true <- is_binary(bin),
         {:ok, {_, ^md5}} <- :beam_lib.md5(bin) do
      Hotcode.Hash.code(bin)
    else
      _ -> nil
    end
  end

  defp loaded_binary(mod, tracked) do
    case tracked do
      %{^mod => bin} -> bin
      _ -> object_code(mod)
    end
  end

  defp object_code(mod) do
    case :code.get_object_code(mod) do
      {^mod, bin, _} -> bin
      :error -> nil
    end
  end

  @format 1

  @doc """
  A manifest of a build, computed from beams on disk: `dirs` is `[{app | :consolidated,
  ebin_dir}]` as for `Hotcode.Patch.build/3` (consolidated protocols win over the beam of the
  same name). Options: `:audience`, `:allowed_prefixes`, `:otp`, `:elixir` (default: this VM's),
  `:sync_deps` (whether the nodes let a signed patch add and remove dependencies), `:mix_env`, `:release` (`%{"name" => _, "version" => _}`), `:built_at`.

  Besides what `local/0` reports it carries `"source" => "build"`, `"format"`, `"mix_env"`,
  `"built_at"` and `"release"`; `"node"` is `nil`. Each module entry has the MD5 the VM will
  report once it is loaded and the code digest (`Hotcode.Hash.code/1`).
  """
  @spec from_build([{atom(), Path.t()}], keyword()) :: map()
  def from_build(dirs, opts \\ []) do
    {consolidated, regular} = Enum.split_with(dirs, fn {app, _} -> app == :consolidated end)

    apps =
      for {app, dir} <- regular,
          vsn = app_vsn(app, dir),
          into: %{},
          do: {Atom.to_string(app), vsn}

    requires =
      for {app, dir} <- regular,
          {:ok, props} <- [consult_app(app, dir)],
          into: %{},
          do: {Atom.to_string(app), required(props)}

    # a module's application from the .app files of the build, else from this VM (the protocols
    # of Elixir itself, consolidated in the build)
    owner =
      for {app, dir} <- regular,
          mod <- app_modules(app, dir),
          into: %{},
          do: {Atom.to_string(mod), Atom.to_string(app)}

    modules =
      for {app, dir} <- regular ++ consolidated,
          path <- Path.wildcard(Path.join(dir, "*.beam")),
          into: %{},
          do: build_entry(app, path, owner)

    %{
      "format" => @format,
      "source" => "build",
      "node" => nil,
      "audience" => opts[:audience],
      "allowed_prefixes" => opts[:allowed_prefixes] || [],
      "otp" => opts[:otp] || System.otp_release(),
      "elixir" => opts[:elixir] || System.version(),
      "mix_env" => opts[:mix_env],
      "release" => opts[:release],
      "built_at" => opts[:built_at] || DateTime.utc_now() |> DateTime.to_iso8601(),
      "apps" => apps,
      "requires" => requires,
      "sync_deps" => opts[:sync_deps] == true,
      "modules" => modules
    }
  end

  # The path is a beam of the build directories the caller (`mix hotcode.manifest`) lists:
  # the project's own build output.
  # sobelow_skip ["Traversal.FileModule"]
  defp build_entry(app, path, owner) do
    bin = File.read!(path)
    {:ok, {mod, md5}} = :beam_lib.md5(bin)
    name = Atom.to_string(mod)
    app_name = owner[name] || vm_owner(mod) || build_app_name(app)
    {name, entry(md5, app_name, Hotcode.Hash.code(bin))}
  end

  defp build_app_name(:consolidated), do: nil
  defp build_app_name(app), do: Atom.to_string(app)

  @doc """
  Reads and checks a saved manifest (`from_build/2` or a node's `/manifest`): `{:ok, manifest}`
  or `{:error, why}`. Only the shape is checked; the node checks everything that matters.
  """
  @spec read(Path.t()) :: {:ok, map()} | {:error, String.t()}
  # The path is the one the operator passes to the task; the content is only decoded as JSON.
  # sobelow_skip ["Traversal.FileModule"]
  def read(path) do
    with {:ok, text} <- File.read(path),
         {:ok, %{"modules" => %{} = mods, "apps" => %{}} = m} <- Hotcode.JSON.decode(text),
         true <- Enum.all?(mods, &valid_entry?/1) do
      {:ok, m}
    else
      {:error, r} when is_atom(r) -> {:error, "cannot read #{path}: #{:file.format_error(r)}"}
      _ -> {:error, "#{path} is not a Hotcode manifest (modules and apps expected)"}
    end
  end

  defp valid_entry?({name, %{"md5" => md5}}) when is_binary(name) and is_binary(md5), do: true
  defp valid_entry?(_), do: false

  @doc false
  # what `hotcode describe` prints about a manifest
  def summary(m) do
    %{
      source: m["source"] || "node",
      node: m["node"],
      audience: m["audience"],
      allowed_prefixes: m["allowed_prefixes"] || [],
      otp: m["otp"],
      elixir: m["elixir"],
      mix_env: m["mix_env"],
      release: m["release"],
      built_at: m["built_at"],
      apps: map_size(m["apps"]),
      modules: map_size(m["modules"])
    }
  end

  defp app_vsn(app, dir) do
    case consult_app(app, dir) do
      {:ok, props} -> props[:vsn] && to_string(props[:vsn])
      _ -> nil
    end
  end

  defp app_modules(app, dir) do
    case consult_app(app, dir) do
      {:ok, props} -> props[:modules] || []
      _ -> []
    end
  end

  # The `.app` file of the project's own build output (the directories `mix hotcode.manifest`
  # lists), never one received from elsewhere.
  # sobelow_skip ["DOS.Consult"]
  defp consult_app(app, dir) do
    case :file.consult(String.to_charlist(Path.join(dir, "#{app}.app"))) do
      {:ok, [{:application, ^app, props}]} -> {:ok, props}
      _ -> :error
    end
  end

  defp vm_owner(mod) do
    case :application.get_application(mod) do
      {:ok, app} -> Atom.to_string(app)
      :undefined -> nil
    end
  end
end
