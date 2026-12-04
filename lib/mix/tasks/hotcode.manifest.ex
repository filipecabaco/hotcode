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
  (exit 2): a patch is bound to the audience it is built for.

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

    {dirs, extra} =
      case opts[:release] do
        nil ->
          Mix.Tasks.Hotcode.Build.compile(opts)
          {Hotcode.CLI.compile_dirs(), []}

        dir ->
          release_dirs(dir)
      end

    config = config()

    audience =
      opts[:audience] || config[:audience] ||
        Hotcode.CLI.fail(
          :usage,
          "no audience: pass --audience NAME (the `config :hotcode, audience:` of the nodes)"
        )

    prefixes =
      case Keyword.get_values(opts, :allowed_prefix) do
        [] -> config[:allowed_prefixes] || []
        given -> given
      end

    manifest =
      Hotcode.Manifest.from_build(
        dirs,
        [audience: audience, allowed_prefixes: prefixes, mix_env: Atom.to_string(Mix.env())] ++
          extra
      )

    case File.write(out, Hotcode.JSON.encode!(manifest)) do
      :ok -> :ok
      {:error, r} -> Hotcode.CLI.fail(:usage, "cannot write #{out}: #{:file.format_error(r)}")
    end

    summary = Hotcode.Manifest.summary(manifest)

    Hotcode.CLI.say(
      "wrote #{out}: #{summary.modules} modules, #{summary.apps} applications, " <>
        "OTP #{summary.otp} / Elixir #{summary.elixir}, audience #{inspect(audience)}"
    )

    Hotcode.CLI.ok(%{status: :written, out: out, manifest: summary})
  end

  # `config :hotcode` as loaded by Mix, completed from config/runtime.exs when that can be read
  # here (it may need secrets this machine does not have: then it is skipped)
  defp config do
    loaded = Application.get_all_env(:hotcode)

    runtime =
      with path when is_binary(path) <- Mix.Project.config()[:config_path],
           runtime = Path.join(Path.dirname(path), "runtime.exs"),
           true <- File.exists?(runtime) do
        try do
          runtime
          |> Config.Reader.read!(env: Mix.env(), target: Mix.target())
          |> Keyword.get(:hotcode, [])
        rescue
          _ -> []
        catch
          _, _ -> []
        end
      else
        _ -> []
      end

    Keyword.merge(runtime, Enum.reject(loaded, fn {_, v} -> v in [nil, []] end))
  end

  @doc false
  # `[{app, ebin}] ++ [{:consolidated, dir}]` of an assembled release, and what it says about itself
  def release_dirs(dir) do
    unless File.dir?(Path.join(dir, "lib")),
      do: Hotcode.CLI.fail(:usage, "#{dir} is not an assembled release (no lib/ directory)")

    apps =
      for ebin <- Path.wildcard(Path.join(dir, "lib/*/ebin")) do
        name = ebin |> Path.dirname() |> Path.basename() |> String.replace(~r/-[^-]+$/, "")
        {String.to_atom(name), ebin}
      end

    rel_vsn =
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

    consolidated = rel_vsn && Path.join(dir, "releases/#{rel_vsn}/consolidated")

    dirs =
      if consolidated && File.dir?(consolidated),
        do: apps ++ [{:consolidated, consolidated}],
        else: apps

    elixir =
      case Enum.find(apps, &match?({:elixir, _}, &1)) do
        {:elixir, ebin} -> elixir_vsn(ebin)
        nil -> nil
      end

    {dirs,
     [release: %{"name" => Path.basename(Path.expand(dir)), "version" => rel_vsn}] ++
       if(elixir, do: [elixir: elixir], else: [])}
  end

  defp vsn_of(nil), do: nil
  defp vsn_of(path), do: path |> Path.dirname() |> Path.basename()

  defp elixir_vsn(ebin) do
    case :file.consult(String.to_charlist(Path.join(ebin, "elixir.app"))) do
      {:ok, [{:application, :elixir, props}]} -> to_string(props[:vsn])
      _ -> nil
    end
  end
end
