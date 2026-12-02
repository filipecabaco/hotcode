defmodule Hotcode.Demo.Box do
  @moduledoc "A GenServer holding one value. Stable test code (never part of a patch)."
  use GenServer

  def start_link(initial), do: GenServer.start_link(__MODULE__, initial)
  def get(pid), do: GenServer.call(pid, :get)
  def put(pid, v), do: GenServer.call(pid, {:put, v})

  @impl true
  def init(initial), do: {:ok, initial}
  @impl true
  def handle_call(:get, _, s), do: {:reply, s, s}
  def handle_call({:put, v}, _, _), do: {:reply, :ok, v}
end
