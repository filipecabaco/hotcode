defmodule TenVersions.Ticker do
  @moduledoc """
  Counts ticks. The tick COUNT is state; the interval is configuration.

  The interval is kept outside the state on purpose: when the child spec changes and the
  process is swapped, the old state (the count) is carried into the new process, which would
  otherwise overwrite the new interval with the old one.
  """
  use GenServer

  def start_link(interval_ms), do: GenServer.start_link(__MODULE__, interval_ms, name: __MODULE__)

  @doc """
  The tick count. Callers must tolerate this process being SWAPPED (replaced by a fresh one
  when its child spec changes): for a few milliseconds the registered name does not exist
  and a plain `GenServer.call/2` would exit, taking the calling session and its connection
  with it. A short bounded retry is the cure.
  """
  def count(tries \\ 50) do
    GenServer.call(__MODULE__, :count)
  catch
    :exit, _ when tries > 0 ->
      Process.sleep(5)
      count(tries - 1)
  end

  @impl true
  def init(interval_ms) do
    Process.put(:interval, interval_ms)
    schedule()
    {:ok, 0}
  end

  @impl true
  def handle_call(:count, _from, ticks), do: {:reply, ticks, ticks}

  @impl true
  def handle_info(:tick, ticks) do
    schedule()
    {:noreply, ticks + 1}
  end

  defp schedule, do: Process.send_after(self(), :tick, Process.get(:interval))
end
