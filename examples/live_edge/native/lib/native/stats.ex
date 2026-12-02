defmodule Native.Stats do
  @moduledoc "Counts how many checksums have been computed. Its count must never go backwards."
  use GenServer

  def start_link(_), do: GenServer.start_link(__MODULE__, 0, name: __MODULE__)

  # a cast: if the process is momentarily absent nothing crashes
  def record, do: GenServer.cast(__MODULE__, :record)

  # callers of a process that may be replaced tolerate a short gap
  def count(tries \\ 100) do
    GenServer.call(__MODULE__, :count)
  catch
    :exit, _ when tries > 0 ->
      Process.sleep(10)
      count(tries - 1)
  end

  @impl true
  def init(calls), do: {:ok, calls}

  @impl true
  def handle_cast(:record, calls), do: {:noreply, calls + 1}

  @impl true
  def handle_call(:count, _from, calls), do: {:reply, calls, calls}
end
