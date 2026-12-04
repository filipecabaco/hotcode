defmodule Pulse.Ticker do
  @moduledoc """
  Broadcasts a numbered tick to every client in `room:lobby`, ten times a second. Each tick
  also carries what the stats application reports (`PulseStats.info/0`) and the node that sent
  it: the PubSub is shared by the cluster, so a client receives the ticks of every node.
  """
  use Hotcode.Versioned, vsn: 2

  def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @impl true
  def init(nil) do
    schedule()
    {:ok, %{seq: 0, since: DateTime.utc_now()}}
  end

  # v5: the migration is fixed (the unit is milliseconds) ...
  @impl true
  def upgrade(1, s),
    do:
      s
      |> Map.delete(:started)
      |> Map.put(:since, DateTime.from_unix!(s.started, :millisecond))

  # ... but THE downgrade(2, state) CLAUSE WAS FORGOTTEN: once deployed, this release could
  # not be rolled back. The node finds out at deploy time and refuses it.

  @impl true
  def handle_info(:tick, s) do
    seq = s.seq + 1
    up = DateTime.diff(DateTime.utc_now(), s.since)
    tick = %{seq: seq, from: node(), v: Pulse.version(), up: up, stats: PulseStats.info()}
    PulseWeb.Endpoint.broadcast("room:lobby", "tick", tick)
    schedule()
    {:noreply, %{s | seq: seq}}
  end

  defp schedule, do: Process.send_after(self(), :tick, 100)
end
