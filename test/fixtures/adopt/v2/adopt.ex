defmodule Demo.Adopt do
  @moduledoc "v2: the same state, now `use Hotcode.Versioned, vsn: 1` (first adoption)."
  use Hotcode.Versioned, vsn: 1, restart: :temporary

  def start_link(arg), do: GenServer.start_link(__MODULE__, arg)

  @impl true
  def init(n), do: {:ok, %{count: n}}

  @impl true
  def handle_call(:state, _, s), do: {:reply, s, s}
  def handle_call(:version, _, s), do: {:reply, "adopt-v2", s}
end
