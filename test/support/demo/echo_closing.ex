defmodule Hotcode.Demo.EchoClosing do
  @moduledoc "Like Echo, but traps exits and closes its socket in terminate/2 (very common)."
  use GenServer

  def start_link(_), do: GenServer.start_link(__MODULE__, nil)

  @impl true
  def init(_) do
    Process.flag(:trap_exit, true)
    {:ok, %{sock: nil, count: 0}}
  end

  @impl true
  def handle_call({:adopt, sock}, _, st) do
    :ok = :inet.setopts(sock, active: true)
    {:reply, :ok, %{st | sock: sock}}
  end

  @impl true
  def handle_info({:tcp, s, _}, %{sock: s} = st) do
    count = st.count + 1
    :gen_tcp.send(s, "n=#{count}\n")
    {:noreply, %{st | count: count}}
  end

  def handle_info({:tcp_closed, _}, st), do: {:stop, :normal, st}
  def handle_info(_, st), do: {:noreply, st}

  @impl true
  def terminate(_reason, %{sock: sock}) when sock != nil, do: :gen_tcp.close(sock)
  def terminate(_, _), do: :ok
end
