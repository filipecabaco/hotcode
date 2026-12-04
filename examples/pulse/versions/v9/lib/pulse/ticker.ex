defmodule Pulse.Ticker do
  @moduledoc """
  Broadcasts a numbered tick to every client in `room:lobby`, ten times a second. Each tick
  also carries what the stats application reports (`PulseStats.info/0`) and the node that sent
  it: the PubSub is shared by the cluster, so a client receives the ticks of every node.
  """
  use Hotcode.Versioned, vsn: 1

  def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @impl true
  def init(nil) do
    schedule()
    {:ok, %{seq: 0, started: System.system_time(:millisecond)}}
  end

  # v9: ticks say how many clients are joined, asked of Pulse.Census, the child versions/v8
  # added. `Census.count/0` returns nil if the census is not there (yet, or any more).
  @impl true
  def handle_info(:tick, s) do
    seq = s.seq + 1
    tick = %{seq: seq, from: node(), v: Pulse.version(), stats: PulseStats.info()}

    tick =
      case Pulse.Census.count() do
        n when is_integer(n) -> Map.put(tick, :clients, n)
        nil -> tick
      end

    PulseWeb.Endpoint.broadcast("room:lobby", "tick", tick)
    schedule()
    {:noreply, %{s | seq: seq}}
  end

  defp schedule, do: Process.send_after(self(), :tick, 100)
end
