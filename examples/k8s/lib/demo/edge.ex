defmodule Demo.Edge do
  @moduledoc """
  What this node serves over UDP: `Demo.Udp` (plain datagrams) and `Demo.H3` (HTTP/3).
  A module of its own, so that a release can change how they are started: v12 does.
  """
  use Supervisor

  def start_link(_), do: Supervisor.start_link(__MODULE__, nil, name: __MODULE__)

  @impl true
  def init(nil), do: Supervisor.init([Demo.Udp, Demo.H3], strategy: :one_for_one)
end
