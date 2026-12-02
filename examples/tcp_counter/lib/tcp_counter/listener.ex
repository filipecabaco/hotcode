defmodule TcpCounter.Listener do
  @moduledoc """
  Owns the listening socket and hands every accepted connection to a `Session`.

  This module never changes between versions, so a deploy never touches the listener or
  the sockets of open connections: they stay owned by the same processes throughout.
  """
  use GenServer

  def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @impl true
  def init(nil) do
    port = Application.get_env(:tcp_counter, :port, 4040)

    {:ok, listen} =
      :gen_tcp.listen(port, [
        :binary,
        packet: :line,
        active: false,
        reuseaddr: true,
        ip: {127, 0, 0, 1}
      ])

    spawn_link(fn -> accept_loop(listen) end)
    {:ok, %{listen: listen, port: port}}
  end

  defp accept_loop(listen) do
    {:ok, socket} = :gen_tcp.accept(listen)

    {:ok, session} =
      DynamicSupervisor.start_child(TcpCounter.Sessions, %{
        id: make_ref(),
        start: {TcpCounter.Session, :start_link, [socket]},
        restart: :temporary
      })

    :ok = :gen_tcp.controlling_process(socket, session)
    send(session, :go)
    accept_loop(listen)
  end
end
