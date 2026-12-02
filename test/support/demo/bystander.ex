defmodule Demo.Bystander do
  @moduledoc "A GenServer that is NOT part of any patch but holds a struct that is (in its state)."
  use GenServer

  def start_link(held), do: GenServer.start_link(__MODULE__, held)
  def held(pid), do: GenServer.call(pid, :held)

  @impl true
  def init(held), do: {:ok, %{held: held, note: "unrelated"}}

  @impl true
  def handle_call(:held, _from, s), do: {:reply, s.held, s}
end
