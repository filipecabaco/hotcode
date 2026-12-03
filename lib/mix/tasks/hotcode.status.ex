defmodule Mix.Tasks.Hotcode.Status do
  @shortdoc "Shows the hot-deploy history of each node"
  @moduledoc """
      mix hotcode.status TARGET --key FILE [--cookie C] [--json]

  Exit codes: 0 ok, 2 usage, 3 node unreachable, 4 refused. See the CI guide.
  """
  use Mix.Task

  @impl true
  def run(argv) do
    {opts, [target]} =
      Hotcode.CLI.parse(argv, [key: [:string, :keep], cookie: :string, cacert: :string], 1)

    case target |> Hotcode.CLI.client(opts) |> Hotcode.Client.status() do
      {:ok, status} ->
        Hotcode.CLI.say(Hotcode.CLI.show(status))
        Hotcode.CLI.ok(%{status: status})

      {:error, reason} ->
        Hotcode.CLI.fail_reason("status failed", reason)
    end
  end
end
