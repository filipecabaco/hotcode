defmodule Demo.Session do
  @moduledoc "v3 whose downgrade(3, _) clause was deleted: only downgrade(2, _) is left"
  use Hotcode.Versioned, vsn: 3

  def start_link(socket), do: GenServer.start_link(__MODULE__, socket)

  @impl true
  def init(socket), do: {:ok, %{socket: socket, count: 0, history: [], trail: []}}

  @impl true
  def upgrade(1, state) do
    state |> Map.put(:history, []) |> Map.update(:trail, [1], &(&1 ++ [1]))
  end

  def upgrade(2, state), do: Map.update(state, :trail, [2], &(&1 ++ [2]))

  @impl true
  def downgrade(2, state), do: Map.delete(state, :history)

  @impl true
  def handle_info(:socket_ready, %{socket: s} = st) do
    :inet.setopts(s, active: true)
    {:noreply, st}
  end

  def handle_info({:tcp, _, line}, st), do: command(String.trim(line), st)
  def handle_info({:tcp_closed, _}, st), do: {:stop, :normal, st}

  defp command("inc", st) do
    st = %{st | count: st.count + 1, history: Enum.take([:inc | st.history], 5)}
    reply(st, "ok count=#{st.count} v3")
  end

  defp command("trail", st), do: reply(st, "trail=#{Enum.join(st.trail, ",")}")
  defp command("get", st), do: reply(st, "ok count=#{st.count} v3")
  defp command(other, st), do: reply(st, "error unknown #{other}")

  defp reply(st, text) do
    :gen_tcp.send(st.socket, text <> "\n")
    {:noreply, st}
  end
end
