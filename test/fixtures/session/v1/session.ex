defmodule Demo.Session do
  @moduledoc "v1: a connection that counts. Commands: inc, get, version"
  use Hotcode.Versioned, vsn: 1

  def start_link(socket), do: GenServer.start_link(__MODULE__, socket)

  @impl true
  def init(socket), do: {:ok, %{socket: socket, count: 0}}

  @impl true
  def handle_info(:socket_ready, %{socket: s} = st) do
    :inet.setopts(s, active: true)
    {:noreply, st}
  end

  def handle_info({:tcp, _, line}, st), do: command(String.trim(line), st)
  def handle_info({:tcp_closed, _}, st), do: {:stop, :normal, st}

  defp command("inc", st), do: reply(%{st | count: st.count + 1}, "count=#{st.count + 1}")
  defp command("get", st), do: reply(st, "count=#{st.count}")
  defp command("version", st), do: reply(st, "v1")
  defp command(other, st), do: reply(st, "error unknown #{other}")

  defp reply(st, text) do
    :gen_tcp.send(st.socket, text <> "\n")
    {:noreply, st}
  end
end
