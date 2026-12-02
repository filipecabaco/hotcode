defmodule Demo.Session do
  @moduledoc """
  A v2 whose migration is buggy: it blows up for any connection with count == 2.
  Used to prove that a failed deploy leaves every connection on v1.
  """
  use Hotcode.Versioned, vsn: 2

  def start_link(socket), do: GenServer.start_link(__MODULE__, socket)

  @impl true
  def init(socket), do: {:ok, %{socket: socket, count: 0, history: []}}

  @impl true
  def migrate(1, %{count: 2}), do: raise("cannot migrate a session with count 2")
  def migrate(1, state), do: Map.put(state, :history, [])

  @impl true
  def downgrade(2, state), do: Map.delete(state, :history)

  @impl true
  def handle_info(:socket_ready, %{socket: s} = st) do
    :inet.setopts(s, active: true)
    {:noreply, st}
  end

  def handle_info({:tcp, _, line}, st) do
    :gen_tcp.send(st.socket, "ok #{String.trim(line)} v2\n")
    {:noreply, st}
  end

  def handle_info({:tcp_closed, _}, st), do: {:stop, :normal, st}
end
