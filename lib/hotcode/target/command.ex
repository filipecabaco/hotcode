defmodule Hotcode.Target.Command do
  @moduledoc """
  `cmd:COMMAND`: any command that forwards a local port to a node's Hotcode endpoint. For
  platforms with their own forwarding tool, and anything else you can script.

      mix hotcode.deploy "cmd:fly proxy {port}:4747 -a web" --key k
      mix hotcode.deploy "cmd:gcloud compute ssh web-1 -- -N -L {port}:127.0.0.1:4747" --key k

  `{port}` is replaced with a free local port and must appear in the command. The command is
  split like a shell would (quotes respected) but not run through a shell. For a platform you
  use often, a small `Hotcode.Target` adapter can also record what runs.
  """
  @behaviour Hotcode.Target

  @impl true
  def parse("cmd:" <> command) do
    argv = OptionParser.split(command)

    if argv != [] and Enum.any?(argv, &String.contains?(&1, "{port}")),
      do: {:ok, argv},
      else: :error
  end

  def parse(_), do: :error

  @impl true
  def tunnel(argv), do: {:command, argv}
end
