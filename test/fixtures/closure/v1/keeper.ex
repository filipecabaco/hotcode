defmodule Demo.ClosureKeeper do
  @moduledoc false
  use GenServer

  def start_link(fun), do: GenServer.start_link(__MODULE__, fun)

  @impl true
  def init(fun), do: {:ok, {%Demo.Closure{label: "k"}, [on_done: fun]}}
end
