defmodule Hotcode.Demo.Slow do
  @moduledoc "A worker whose start-up work (handle_continue) takes a while."
  use GenServer

  def start_link(ms), do: GenServer.start_link(__MODULE__, ms)
  def get(pid), do: GenServer.call(pid, :get, 30_000)

  @impl true
  def init(ms), do: {:ok, %{ms: ms, ready: false}, {:continue, :slow}}

  @impl true
  def handle_continue(:slow, st) do
    Process.sleep(st.ms)
    {:noreply, %{st | ready: true}}
  end

  @impl true
  def handle_call(:get, _, st), do: {:reply, st, st}
end
