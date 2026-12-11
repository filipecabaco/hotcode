defmodule Demo.Edge do
  @moduledoc """
  What this node serves over UDP: `Demo.Udp` (plain datagrams) and `Demo.H3` (HTTP/3).
  A module of its own, so that a release can change how they are started: v12 does.
  """
  use Supervisor

  def start_link(_), do: Supervisor.start_link(__MODULE__, nil, name: __MODULE__)

  # v12: the UDP server's mailbox moves off its heap, so that a burst of datagrams does not make
  # every garbage collection copy it. That is fixed when a process is spawned: no upgrade in
  # place can do it, so Hotcode REPLACES the process. `retain_state: [Demo.Udp]`
  # (config/runtime.exs) carries its state and its socket to the new one.
  @impl true
  def init(nil) do
    Supervisor.init(
      [{Demo.Udp, spawn_opt: [message_queue_data: :off_heap]}, Demo.H3],
      strategy: :one_for_one
    )
  end
end
