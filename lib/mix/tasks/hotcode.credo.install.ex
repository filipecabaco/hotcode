defmodule Mix.Tasks.Hotcode.Credo.Install do
  @shortdoc "Adds the Hotcode rules to your .credo.exs"
  @moduledoc """
      mix hotcode.credo.install [--path .credo.exs]

  Adds `{Hotcode.Credo.Plugin, []}` to the `plugins` of your Credo configuration, so every
  `mix credo` run includes the Hotcode rules:

  * no `.credo.exs`: one is written (Credo's defaults plus the plugin);
  * a `.credo.exs` with a `plugins: [...]` list: the plugin is added to it;
  * already installed: nothing changes;
  * any other shape: the file is left alone and the line to add is printed. It never rewrites
    a configuration it does not recognise.

  Credo itself is a dependency of yours, not of Hotcode:
  `{:credo, "~> 1.7", only: [:dev, :test], runtime: false}`.
  """
  use Mix.Task

  @plugin "{Hotcode.Credo.Plugin, []}"

  @fresh """
  %{
    configs: [
      %{
        name: "default",
        plugins: [#{@plugin}]
      }
    ]
  }
  """

  @impl true
  def run(argv) do
    {opts, []} = Hotcode.CLI.parse(argv, [path: :string], 0)
    path = opts[:path] || ".credo.exs"

    unless Code.ensure_loaded?(Credo) do
      Hotcode.CLI.say(
        "note: Credo is not in your dependencies yet: " <>
          "{:credo, \"~> 1.7\", only: [:dev, :test], runtime: false}"
      )
    end

    result =
      if File.exists?(path),
        do: patch(path, File.read!(path)),
        else: write_fresh(path)

    case result do
      {:ok, status} ->
        Hotcode.CLI.say(message(status, path))

        if File.exists?(path) and overrides_checks?(File.read!(path)) do
          Hotcode.CLI.say(
            "note: #{path} has a `checks: %{enabled: [...]}` list, which replaces the checks a plugin " <>
              "registers. Add `extra: Hotcode.Credo.checks()` next to it, or run mix hotcode.check."
          )
        end

        Hotcode.CLI.ok(%{status: status, path: path})

      :manual ->
        Hotcode.CLI.fail(
          :error,
          "#{path} has no plugins list I can extend; add this to the `plugins:` of your " <>
            "configuration: #{@plugin}"
        )
    end
  end

  @doc false
  def fresh, do: @fresh

  @doc false
  # exposed for tests: the new text of a configuration, or :manual
  def install_into(text) do
    lines = String.split(text, "\n")
    code? = fn line -> not Regex.match?(~r/^\s*#/, line) end

    if Enum.any?(lines, &(code?.(&1) and String.contains?(&1, "Hotcode.Credo.Plugin"))) do
      {:already, text}
    else
      # every `plugins: [` outside a comment (each configuration of the file gets the plugin)
      {out, patched} =
        Enum.map_reduce(lines, 0, fn line, n ->
          if code?.(line) and Regex.match?(~r/plugins:\s*\[/, line) do
            line =
              Regex.replace(~r/plugins:\s*\[(\s*\])?/, line, fn
                _, "" -> "plugins: [#{@plugin}, "
                _, _empty -> "plugins: [#{@plugin}]"
              end)

            {line, n + 1}
          else
            {line, n}
          end
        end)

      if patched > 0, do: {:patched, Enum.join(out, "\n")}, else: :manual
    end
  end

  @doc false
  # a `checks: %{enabled: [...]}` list REPLACES the checks a plugin registers
  def overrides_checks?(text) do
    text
    |> String.split("\n")
    |> Enum.any?(&(not Regex.match?(~r/^\s*#/, &1) and Regex.match?(~r/\benabled:\s*\[/, &1)))
  end

  defp patch(path, text) do
    case install_into(text) do
      {:already, _} ->
        {:ok, :already_installed}

      {:patched, new} ->
        File.write!(path, new)
        {:ok, :installed}

      :manual ->
        :manual
    end
  end

  defp write_fresh(path) do
    File.write!(path, @fresh)
    {:ok, :created}
  end

  defp message(:created, path), do: "wrote #{path}: Credo's defaults plus the Hotcode rules"
  defp message(:installed, path), do: "added the Hotcode plugin to #{path}"
  defp message(:already_installed, path), do: "#{path} already has the Hotcode plugin"
end
