defmodule Beacon.Ticker do
  @moduledoc false
  use GenServer

  def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @impl true
  def init(nil) do
    # fetch_env!: the .app file's env has to be there, or the application does not start
    :timer.send_interval(Application.fetch_env!(:beacon, :interval_ms), :tick)
    {:ok, 0}
  end

  @impl true
  def handle_info(:tick, n), do: {:noreply, n + 1}

  @impl true
  def handle_call(:ticks, _from, n), do: {:reply, n, n}
end
