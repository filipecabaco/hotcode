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

  # v4: `started` (unix milliseconds) becomes `since` (a DateTime), and ticks report uptime.
  # THE BUG: from_unix!/1 takes SECONDS, so on the live ticker this raises "invalid Unix
  # time". The node must refuse the release and put everything back.
  @impl true
  def migrate(1, s),
    do: s |> Map.delete(:started) |> Map.put(:since, DateTime.from_unix!(s.started))

  @impl true
  def downgrade(2, s),
    do: s |> Map.delete(:since) |> Map.put(:started, DateTime.to_unix(s.since, :millisecond))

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
