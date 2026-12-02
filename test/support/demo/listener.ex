defmodule Hotcode.Demo.Listener do
  @moduledoc """
  A TCP listener whose per-connection processes are supplied as a module
  (`:handler`, anything exposing `start_link(socket)`).

  This module is the "stable shell" and is never part of a bundle:

    * the listen socket is owned by this GenServer,
    * each accepted socket is owned by its handler process.

  A hot deploy only replaces handler code and migrates handler state. Neither
  owner process exits, so no socket is ever closed. The handler is called
  through a variable module (`handler.start_link/1`) so new connections always get
  the newest code.
  """

  use GenServer

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)
  def start(opts), do: GenServer.start(__MODULE__, opts)

  def port(pid), do: GenServer.call(pid, :port)

  def connections(pid) do
    pid |> GenServer.call(:sup) |> DynamicSupervisor.which_children() |> Enum.map(&elem(&1, 1))
  end

  @impl true
  def init(opts) do
    handler = Keyword.fetch!(opts, :handler)

    {:ok, lsock} =
      :gen_tcp.listen(Keyword.get(opts, :port, 0), [
        :binary,
        packet: :line,
        active: false,
        reuseaddr: true,
        ip: {127, 0, 0, 1}
      ])

    {:ok, sup} = DynamicSupervisor.start_link(strategy: :one_for_one)
    {:ok, port} = :inet.port(lsock)
    spawn_link(fn -> accept_loop(lsock, sup, handler) end)
    {:ok, %{lsock: lsock, sup: sup, port: port}}
  end

  @impl true
  def handle_call(:port, _from, st), do: {:reply, st.port, st}
  def handle_call(:sup, _from, st), do: {:reply, st.sup, st}

  defp accept_loop(lsock, sup, handler) do
    {:ok, sock} = :gen_tcp.accept(lsock)

    {:ok, pid} =
      DynamicSupervisor.start_child(sup, %{
        id: make_ref(),
        start: {handler, :start_link, [sock]},
        restart: :temporary
      })

    :ok = :gen_tcp.controlling_process(sock, pid)
    send(pid, :socket_ready)
    accept_loop(lsock, sup, handler)
  end
end
