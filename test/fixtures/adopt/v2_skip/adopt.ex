defmodule Demo.Adopt do
  @moduledoc "v2_skip: adopts `use Hotcode.Versioned` at vsn 2 straight away: refused."
  use Hotcode.Versioned, vsn: 2, restart: :temporary

  def start_link(arg), do: GenServer.start_link(__MODULE__, arg)

  @impl true
  def init(n), do: {:ok, %{count: n, seen: []}}

  def upgrade(1, s), do: Map.put(s, :seen, [])
  def downgrade(2, s), do: Map.delete(s, :seen)

  @impl true
  def handle_call(:state, _, s), do: {:reply, s, s}
  def handle_call(:version, _, s), do: {:reply, "adopt-v2-skip", s}
end
