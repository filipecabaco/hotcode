defmodule Demo.Session do
  @moduledoc """
  A v2 whose code_change/3 refuses every state. It is a plain GenServer (no
  `Hotcode.Versioned` chain to check on a copy), so only running the loaded code finds
  out: the deploy is undone after the tables of the same release were migrated.
  """
  use GenServer
  @vsn 2

  def start_link(socket), do: GenServer.start_link(__MODULE__, socket)

  @impl true
  def init(socket), do: {:ok, %{socket: socket, count: 0, history: []}}

  @impl true
  def code_change(_old, _state, _extra), do: {:error, :cannot_migrate_this_session}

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
