defmodule Hotcode.Demo.UdpEcho do
  @moduledoc "Owns a UDP socket and numbers the datagrams it answers. Stable test code."
  use GenServer

  def start_link(_), do: GenServer.start_link(__MODULE__, nil)
  def port(pid), do: GenServer.call(pid, :port)

  @impl true
  def init(_) do
    {:ok, sock} = :gen_udp.open(0, [:binary, active: true, ip: {127, 0, 0, 1}, recbuf: 1_000_000])
    {:ok, %{sock: sock, count: 0}}
  end

  @impl true
  def handle_call(:port, _, st), do: {:reply, elem(:inet.port(st.sock), 1), st}

  @impl true
  def handle_info({:udp, s, ip, port, _data}, %{sock: s} = st) do
    count = st.count + 1
    :gen_udp.send(s, ip, port, "n=#{count}")
    {:noreply, %{st | count: count}}
  end
end
