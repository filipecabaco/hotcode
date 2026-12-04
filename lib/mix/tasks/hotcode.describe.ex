defmodule Mix.Tasks.Hotcode.Describe do
  @shortdoc "Prints what a patch envelope authorizes (or what a saved manifest describes)"
  @moduledoc """
      mix hotcode.describe patch.hcp [--json]
      mix hotcode.describe manifest.json [--json]

  Audience, version, expiry, applications that may restart, every module it replaces or
  removes, the OTP and Elixir it was built with, and how many signatures it has. A CI job
  runs this before signing so the log records what the signature authorized.

  Given a manifest (`mix hotcode.manifest`, or a node's `/manifest` saved as JSON), it prints
  where it comes from, the audience and `allowed_prefixes`, the OTP and Elixir versions,
  `MIX_ENV`, the release, and how many applications and modules it lists.
  """
  use Mix.Task

  @impl true
  def run(argv) do
    {_opts, [file]} = Hotcode.CLI.parse(argv, [], 1)

    case File.read(file) do
      {:ok, "{" <> _} -> manifest(file)
      {:ok, bin} -> envelope(file, bin)
      {:error, _} -> Hotcode.CLI.fail(:usage, "#{file} is not a readable envelope")
    end
  end

  defp envelope(file, bin) do
    case Hotcode.Envelope.describe(bin) do
      {:ok, info} ->
        Hotcode.CLI.show_info(info)
        Hotcode.CLI.ok(%{envelope: info})

      _ ->
        Hotcode.CLI.fail(:usage, "#{file} is not a readable envelope")
    end
  end

  defp manifest(file) do
    case Hotcode.Manifest.read(file) do
      {:ok, m} ->
        info = Hotcode.Manifest.summary(m)
        s = &Hotcode.CLI.safe/1
        say = &Hotcode.CLI.say/1
        say.("")

        say.(
          "  manifest of: #{s.(info.source)}#{if info.node, do: " " <> s.(info.node), else: ""}"
        )

        say.("  audience:    #{s.(info.audience)}")
        say.("  prefixes:    #{info.allowed_prefixes |> List.wrap() |> Enum.map_join(", ", s)}")
        say.("  built with:  OTP #{s.(info.otp)} / Elixir #{s.(info.elixir)}")
        if info.mix_env, do: say.("  MIX_ENV:     #{s.(info.mix_env)}")

        if is_map(info.release),
          do: say.("  release:     #{s.(info.release["name"])} #{s.(info.release["version"])}")

        if info.built_at, do: say.("  built at:    #{s.(info.built_at)}")
        say.("  contents:    #{info.apps} applications, #{info.modules} modules")
        say.("")
        Hotcode.CLI.ok(%{manifest: info})

      {:error, why} ->
        Hotcode.CLI.fail(:usage, why)
    end
  end
end
