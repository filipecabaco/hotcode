defmodule PulseStats.Counter do
  @moduledoc """
  Holds the number of answered requests. Its state must survive an in-place restart.

  When the application is restarted in place, the NEW process starts with a fresh state and
  is given the old one a moment later (Hotcode.AppSwap restores it right after start/2
  returns). A call answered in between would count from zero, and the
  restore would then overwrite that count. So a counter started by a restart answers
  `:not_ready` (callers retry) until its old state arrives, or for at most 2 s.
  """
  use GenServer

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(opts) do
    await? = Keyword.get(opts, :await_state, false)
    if await?, do: Process.send_after(self(), :stop_waiting, 2_000)
    {:ok, %{served: 0, ready: not await?}}
  end

  @impl true
  def handle_call(_msg, _from, %{ready: false} = s), do: {:reply, :not_ready, s}

  def handle_call(:count, _from, s) do
    served = s.served + 1
    {:reply, served, %{s | served: served}}
  end

  def handle_call(:info, _from, s),
    do: {:reply, %{served: s.served, app: :persistent_term.get(PulseStats, 0)}, s}

  @impl true
  def handle_info(:stop_waiting, s), do: {:noreply, %{s | ready: true}}
end
