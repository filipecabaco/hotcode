defmodule Mix.Tasks.Hotcode.Check do
  @shortdoc "Runs the Hotcode Credo rules on your code (hot-deploy mistakes)"
  @moduledoc """
      mix hotcode.check [credo options] [paths]

  Runs [Credo](https://hex.pm/packages/credo) with the Hotcode rules (`Hotcode.Credo`) and
  nothing else. Which files are read (`files: %{included: ..., excluded: ...}`) comes from the
  `default` configuration in your own `.credo.exs`; `--strict`, `--format json`, paths and every
  other Credo option pass through.

      mix hotcode.check
      mix hotcode.check --strict --format json lib/
      mix hotcode.check --all           # your own configuration and checks too, plus Hotcode's

  It needs no change to your configuration: the rules are added for this run, whatever your
  `checks:` section says. To have them in every `mix credo` run, install them once with
  `mix hotcode.credo.install`.

  `--all` is this task's flag, not Credo's: it runs your whole configuration with the rules
  added (a `checks: %{enabled: [...]}` list in it replaces the plugin's, see the Credo rules
  guide).

  The exit status is Credo's: 0 when nothing was found, the sum of the categories found
  otherwise (16 for most Hotcode rules, 2 for the design ones), other values as in
  `mix credo --help`; 2 when Credo is missing from your project:
  `{:credo, "~> 1.7", only: [:dev, :test], runtime: false}`.
  """
  use Mix.Task

  alias Mix.Tasks.Hotcode.Credo.Install

  @impl true
  def run(argv) do
    Mix.Task.run("loadpaths")

    unless Code.ensure_loaded?(Credo) and Code.ensure_loaded?(Hotcode.Credo.Plugin) do
      Hotcode.CLI.fail(
        :usage,
        "the Hotcode rules need Credo: add {:credo, \"~> 1.7\", only: [:dev, :test], runtime: false} " <>
          "to your deps, run mix deps.get, and compile"
      )
    end

    if Enum.any?(argv, &(&1 == "--config-file" or String.starts_with?(&1, "--config-file="))) do
      Hotcode.CLI.fail(
        :usage,
        "mix hotcode.check builds its own configuration; with your own --config-file use " <>
          "mix credo, with {Hotcode.Credo.Plugin, []} in its plugins"
      )
    end

    {:ok, _} = Application.ensure_all_started(:credo)
    {all?, argv} = pop_flag(argv, "--all")
    argv = if "--checks" in argv, do: argv, else: ["--checks", "Hotcode.Credo" | argv]
    argv = Enum.map(argv, &expand_dir/1)
    path = write_config(all?)

    try do
      ["--config-file", path | argv] |> Credo.run() |> finish()
    after
      File.rm(path)
    end
  end

  # Credo reads a directory given as a path as "no file" (0 files, "found no issues": a CI step
  # that passes without checking anything), so `lib/` becomes `lib/**/*.{ex,exs}`.
  defp expand_dir("-" <> _ = flag), do: flag

  defp expand_dir(arg) do
    if File.dir?(arg), do: Path.join(arg, "**/*.{ex,exs}"), else: arg
  end

  defp finish(exec) do
    case Credo.Execution.get_exit_status(exec) do
      0 -> :ok
      status -> exit({:shutdown, status})
    end
  end

  # An unpredictable name, created exclusively (never through someone else's symlink): Credo
  # evaluates this file.
  defp write_config(all?) do
    name = "hotcode_credo_" <> Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)
    path = Path.join(System.tmp_dir!(), name <> ".exs")
    File.write!(path, config_text(all?), [:exclusive])
    File.chmod!(path, 0o600)
    path
  end

  # --all: the project's own configuration with the plugin added
  defp config_text(true) do
    case user_config_text() do
      nil -> Install.fresh()
      text -> text |> Install.install_into() |> with_plugin()
    end
  end

  # default: ONLY the Hotcode rules, over the files the project's configuration reads
  defp config_text(false) do
    files = user_files()

    # a rule the project turned off by name (`checks: %{disabled: [{Hotcode.Credo.Check.NoNif, []}]}`)
    disabled = user_disabled()
    rules = Enum.reject(Hotcode.Credo.checks(), fn {mod, _} -> mod in disabled end)

    config = %{name: "default", checks: %{enabled: rules}}
    config = if files, do: Map.put(config, :files, files), else: config
    inspect(%{configs: [config]}, limit: :infinity) <> "\n"
  end

  defp with_plugin({:already, text}), do: text
  defp with_plugin({:patched, text}), do: text
  defp with_plugin(:manual), do: Hotcode.CLI.fail(:error, manual_message())

  defp user_config_path do
    Enum.find([".credo.exs", "config/.credo.exs"], &File.exists?/1)
  end

  defp user_config_text do
    with path when is_binary(path) <- user_config_path(), do: File.read!(path)
  end

  # `files:` of the "default" configuration (the file is the user's own Elixir, which Credo
  # evaluates anyway)
  defp user_files do
    with path when is_binary(path) <- user_config_path(),
         {%{configs: configs}, _} <- Code.eval_file(path),
         %{files: files} when is_map(files) <- Enum.find(configs, &(&1[:name] == "default")) do
      files
    else
      _ -> nil
    end
  rescue
    _ -> nil
  end

  defp user_disabled do
    with path when is_binary(path) <- user_config_path(),
         {%{configs: configs}, _} <- Code.eval_file(path),
         %{checks: %{disabled: disabled}} when is_list(disabled) <-
           Enum.find(configs, &(&1[:name] == "default")) do
      for {mod, _} <- disabled, do: mod
    else
      _ -> []
    end
  rescue
    _ -> []
  end

  defp manual_message do
    ".credo.exs has no plugins list to extend for this run: add {Hotcode.Credo.Plugin, []} to " <>
      "its plugins (mix hotcode.credo.install explains)"
  end

  defp pop_flag(argv, flag), do: {flag in argv, List.delete(argv, flag)}
end
