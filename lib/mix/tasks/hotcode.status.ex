defmodule Mix.Tasks.Hotcode.Status do
  @shortdoc "Shows the hot-deploy history of each node"
  @moduledoc """
      mix hotcode.status TARGET --key FILE [--cookie C]
  """
  use Mix.Task

  @impl true
  def run(argv) do
    {opts, [target]} = OptionParser.parse!(argv, strict: [key: [:string, :keep], cookie: :string])

    case target |> Hotcode.CLI.client(opts) |> Hotcode.Client.status() do
      {:ok, status} -> Mix.shell().info(Hotcode.CLI.show(status))
      {:error, reason} -> Mix.raise("status failed: #{Hotcode.CLI.show(reason)}")
    end
  end
end
