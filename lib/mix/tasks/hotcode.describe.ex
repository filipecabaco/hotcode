defmodule Mix.Tasks.Hotcode.Describe do
  @shortdoc "Prints what a patch envelope authorizes, without signing or sending it"
  @moduledoc """
      mix hotcode.describe patch.hcp [--json]

  Audience, version, expiry, applications that may restart, every module it replaces or
  removes, the OTP and Elixir it was built with, and how many signatures it has. A CI job
  runs this before signing so the log records what the signature authorized.
  """
  use Mix.Task

  @impl true
  def run(argv) do
    {opts, [file]} = Hotcode.CLI.parse(argv, [], 1)
    _ = opts

    with {:ok, bin} <- File.read(file),
         {:ok, info} <- Hotcode.Envelope.describe(bin) do
      Hotcode.CLI.show_info(info)
      Hotcode.CLI.ok(%{envelope: info})
    else
      _ -> Hotcode.CLI.fail(:usage, "#{file} is not a readable envelope")
    end
  end
end
