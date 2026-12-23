defmodule Mix.Tasks.Hotcode.Manifest do
  @shortdoc "Saves what a release will run, so patches can be built without reaching a node"
  @moduledoc """
      mix hotcode.manifest --out manifest.json [--release _build/prod/rel/my_app]
        [--audience NAME] [--allowed-prefix MyApp ...] [--json]

  Writes the manifest of a build: every module's MD5 and code digest and its application, the
  application versions, the OTP and Elixir versions, `MIX_ENV`, and the `audience` and
  `allowed_prefixes` the nodes run with. Run it where the release is built (the same step, the
  same image), keep the file next to the release, and later build patches against it with
  `mix hotcode.build --manifest manifest.json`, from a CI job that cannot reach production.

  `--release DIR` reads an assembled release (`mix release`): `DIR/lib/*/ebin` and the
  consolidated protocols in `DIR/releases/VSN/consolidated`, exactly what the node will boot.
  Without it the task compiles the project and reads `_build/MIX_ENV`, which also contains
  dependencies a release leaves out (`runtime: false`); prefer `--release`.

  `audience` and `allowed_prefixes` come from `--audience` and `--allowed-prefix` (repeatable),
  else from `config :hotcode` as Mix loads it (`config/config.exs` and the environment's file),
  else from `config/runtime.exs` if it can be read here. Without an audience the task stops
  (exit 2): a patch is bound to the audience it is built for. Whether the nodes let a signed patch
  add and remove dependencies (`sync_deps: :signed`) is read from the same configuration.

  The node does not trust the manifest: it checks the patch's base code, OTP release, audience,
  policy and signatures against what it runs. A stale manifest makes it refuse the patch; it
  cannot make it load anything else. `hotcode describe manifest.json` prints a summary.

  Exit codes: 0 ok, 2 usage (a missing audience, an unreadable release). See the CI guide.
  """
  use Mix.Task

  @switches [out: :string, release: :string, audience: :string, allowed_prefix: [:string, :keep]]

  @impl true
  def run(argv) do
    {opts, []} = Hotcode.CLI.parse(argv, @switches, 0)
    out = opts[:out] || Hotcode.CLI.fail(:usage, "--out is required")

    {dirs, extra} = build_dirs(opts[:release], opts)
    config = config()
    audience = audience!(opts[:audience] || config[:audience])
    prefixes = prefixes(Keyword.get_values(opts, :allowed_prefix), config)

    manifest =
      Hotcode.Manifest.from_build(
        dirs,
        [
          audience: audience,
          allowed_prefixes: prefixes,
          sync_deps: config[:sync_deps] == :signed,
          mix_env: Atom.to_string(Mix.env())
        ] ++
          extra
      )

    write!(out, Hotcode.JSON.encode!(manifest))
    summary = Hotcode.Manifest.summary(manifest)

    Hotcode.CLI.say(
      "wrote #{out}: #{summary.modules} modules, #{summary.apps} applications, " <>
        "OTP #{summary.otp} / Elixir #{summary.elixir}, audience #{inspect(audience)}"
    )

    Hotcode.CLI.ok(%{status: :written, out: out, manifest: summary})
  end

  defp build_dirs(nil, opts) do
    Mix.Tasks.Hotcode.Build.compile(opts)
    {Hotcode.CLI.compile_dirs(), []}
  end

  defp build_dirs(dir, _opts), do: release_dirs(dir)

  defp audience!(none) when none in [nil, false] do
    Hotcode.CLI.fail(
      :usage,
      "no audience: pass --audience NAME (the `config :hotcode, audience:` of the nodes)"
    )
  end

  defp audience!(audience), do: audience

  defp prefixes([], config), do: config[:allowed_prefixes] || []
  defp prefixes(given, _config), do: given

  defp write!(out, text) do
    case File.write(out, text) do
      :ok -> :ok
      {:error, r} -> Hotcode.CLI.fail(:usage, "cannot write #{out}: #{:file.format_error(r)}")
    end
  end

  # `config :hotcode` as loaded by Mix, completed from config/runtime.exs when that can be read
  # here (it may need secrets this machine does not have: then it is skipped)
  defp config do
    loaded = Application.get_all_env(:hotcode)

    runtime =
      with path when is_binary(path) <- Mix.Project.config()[:config_path],
           runtime = Path.join(Path.dirname(path), "runtime.exs"),
           true <- File.exists?(runtime) do
        read_runtime(runtime)
      else
        _ -> []
      end

    Keyword.merge(runtime, Enum.reject(loaded, fn {_, v} -> v in [nil, []] end))
  end

  defp read_runtime(runtime) do
    runtime
    |> Config.Reader.read!(env: Mix.env(), target: Mix.target())
    |> Keyword.get(:hotcode, [])
  rescue
    _ -> []
  catch
    _, _ -> []
  end

  @doc false
  # `[{app, ebin}] ++ [{:consolidated, dir}]` of an assembled release, and what it says about itself
  def release_dirs(dir) do
    unless File.dir?(Path.join(dir, "lib")),
      do: Hotcode.CLI.fail(:usage, "#{dir} is not an assembled release (no lib/ directory)")

    apps = release_apps(dir)
    rel_vsn = release_vsn(dir)
    dirs = consolidated(apps, dir, rel_vsn)
    elixir = apps |> Enum.find(&match?({:elixir, _}, &1)) |> release_elixir()

    {dirs,
     [release: %{"name" => Path.basename(Path.expand(dir)), "version" => rel_vsn}] ++
       if(elixir, do: [elixir: elixir], else: [])}
  end

  # The application names are the directories of a release the operator builds and names with
  # `--release DIR` on their own machine, not input from the network.
  # sobelow_skip ["DOS.StringToAtom"]
  defp release_apps(dir) do
    for ebin <- Path.wildcard(Path.join(dir, "lib/*/ebin")) do
      name = ebin |> Path.dirname() |> Path.basename() |> String.replace(~r/-[^-]+$/, "")
      {String.to_atom(name), ebin}
    end
  end

  defp release_vsn(dir) do
    case File.read(Path.join(dir, "releases/start_erl.data")) do
      {:ok, text} ->
        text |> String.split() |> List.last()

      _ ->
        dir
        |> Path.join("releases/*/consolidated")
        |> Path.wildcard()
        |> List.last()
        |> vsn_of()
    end
  end

  defp consolidated(apps, _dir, nil), do: apps

  defp consolidated(apps, dir, rel_vsn) do
    consolidated = Path.join(dir, "releases/#{rel_vsn}/consolidated")
    if File.dir?(consolidated), do: apps ++ [{:consolidated, consolidated}], else: apps
  end

  defp release_elixir({:elixir, ebin}), do: elixir_vsn(ebin)
  defp release_elixir(nil), do: nil

  defp vsn_of(nil), do: nil
  defp vsn_of(path), do: path |> Path.dirname() |> Path.basename()

  defp elixir_vsn(ebin) do
    case :file.consult(String.to_charlist(Path.join(ebin, "elixir.app"))) do
      {:ok, [{:application, :elixir, props}]} -> to_string(props[:vsn])
      _ -> nil
    end
  end
end
