defmodule Demo.Adopt do
  @moduledoc "v1: a plain GenServer (no `use Hotcode.Versioned`, so its vsn is the compiler's MD5)."
  use GenServer, restart: :temporary

  def start_link(arg), do: GenServer.start_link(__MODULE__, arg)

  @impl true
  def init(n), do: {:ok, %{count: n}}

  @impl true
  def handle_call(:state, _, s), do: {:reply, s, s}
  def handle_call(:version, _, s), do: {:reply, "adopt-v1", s}
end
