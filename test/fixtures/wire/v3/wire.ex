defmodule Demo.Wire do
  @moduledoc """
  w3 (writers second): sends the new format, but only where every node is known to read it.
  Built with `requires: ["w2"]`.
  """
  def send_ping(node, n) do
    if Hotcode.Cluster.applied?("w2"),
      do: GenServer.cast({Demo.Inbox, node}, {:ping, %{n: n, v: 2}}),
      else: GenServer.cast({Demo.Inbox, node}, {:ping, n})
  end
end
