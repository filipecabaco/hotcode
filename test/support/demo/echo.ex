defmodule Hotcode.Demo.Echo do
  @moduledoc "Owns a TCP socket and counts what it receives. Stable test code."
  use GenServer

  def start_link(_), do: GenServer.start_link(__MODULE__, nil)
  def adopt(pid, sock), do: GenServer.call(pid, {:adopt, sock})
  def link_helper(pid), do: GenServer.call(pid, :link_helper)

  @impl true
  def init(_), do: {:ok, %{sock: nil, count: 0}}

  @impl true
  def handle_call({:adopt, sock}, _, st) do
    :ok = :inet.setopts(sock, active: true)
    {:reply, :ok, %{st | sock: sock}}
  end

  def handle_call(:link_helper, _, st) do
    helper = spawn_link(fn -> Process.sleep(:infinity) end)
    {:reply, helper, Map.put(st, :helper, helper)}
  end

  @impl true
  def handle_info({:tcp, s, _data}, %{sock: s} = st) do
    count = st.count + 1
    :gen_tcp.send(s, "n=#{count}\n")
    {:noreply, %{st | count: count}}
  end

  def handle_info({:tcp_closed, _}, st), do: {:stop, :normal, st}
end
