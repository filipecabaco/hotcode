defmodule Demo.Closure do
  @moduledoc false
  use GenServer

  defstruct [:label, size: 0]

  def start_link(name), do: GenServer.start_link(__MODULE__, :ok, name: name)
  def make_fun, do: fn x -> {:v2, x} end
  def ext(x), do: x

  @impl true
  def init(:ok) do
    {:ok,
     %{callbacks: [fn x -> x end], ext: &Demo.Closure.ext/1, item: %Demo.Closure{label: "a"}}}
  end
end
