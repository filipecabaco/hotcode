defmodule Demo.Session do
  @moduledoc "v2 whose upgrade(1, _) matches but raises FunctionClauseError from a helper"
  use Hotcode.Versioned, vsn: 2

  def start_link(socket), do: GenServer.start_link(__MODULE__, socket)

  @impl true
  def init(socket), do: {:ok, %{socket: socket, count: 0, history: []}}

  @impl true
  def upgrade(1, state), do: Map.put(state, :history, history(state.count))

  # only defined for fresh sessions: a session that already counted raises FunctionClauseError
  # HERE, inside an upgrade clause that did match
  defp history(0), do: []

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
    reply(st, "ok count=#{st.count} v2")
  end

  defp command("get", st), do: reply(st, "ok count=#{st.count} v2")
  defp command("history", st), do: reply(st, "history=#{Enum.join(st.history, ",")}")
  defp command("version", st), do: reply(st, "v2")
  defp command(other, st), do: reply(st, "error unknown #{other}")

  defp reply(st, text) do
    :gen_tcp.send(st.socket, text <> "\n")
    {:noreply, st}
  end
end
