defmodule Edge.Hub do
  @moduledoc """
  Pushes a numbered message to every connected socket (TCP and LiveView) ten times a second.
  Its state holds the subscribers' pids, so it is upgraded in place, never swapped.
  """
  use GenServer

  def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  # a cast, so a session starting while the hub is being upgraded never crashes
  def subscribe(pid), do: GenServer.cast(__MODULE__, {:subscribe, pid})

  @impl true
  def init(nil) do
    Process.send_after(self(), :tick, 100)
    {:ok, %{seq: 0, subs: %{}}}
  end

  @impl true
  def handle_cast({:subscribe, pid}, s) do
    ref = Process.monitor(pid)
    {:noreply, %{s | subs: Map.put(s.subs, pid, ref)}}
  end

  @impl true
  # REGRESSION: the sequence now advances by 2, so every subscriber misses a number
  def handle_info(:tick, s) do
    seq = s.seq + 2
    for {pid, _ref} <- s.subs, do: send(pid, {:push, seq})
    Process.send_after(self(), :tick, 100)
    {:noreply, %{s | seq: seq}}
  end

  def handle_info({:DOWN, _ref, :process, pid, _reason}, s),
    do: {:noreply, %{s | subs: Map.delete(s.subs, pid)}}
end
