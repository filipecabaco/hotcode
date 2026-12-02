defmodule Edge.TcpListener do
  @moduledoc false
  use GenServer

  def start_link(_), do: GenServer.start_link(__MODULE__, nil)

  @impl true
  def init(nil) do
    {:ok, listen} =
      :gen_tcp.listen(Application.get_env(:edge, :tcp_port, 4042),
        ip: {127, 0, 0, 1},
        reuseaddr: true,
        active: false,
        packet: :line,
        mode: :binary,
        nodelay: true
      )

    send(self(), :accept)
    {:ok, listen}
  end

  @impl true
  def handle_info(:accept, listen) do
    with {:ok, socket} <- :gen_tcp.accept(listen, 200) do
      {:ok, pid} =
        DynamicSupervisor.start_child(
          Edge.TcpSessions,
          # a connection that ended must not be restarted (and must not count towards the
          # supervisor's restart intensity: a crowd of short clients would take it down)
          Supervisor.child_spec({Edge.TcpSession, socket}, restart: :temporary)
        )

      :ok = :gen_tcp.controlling_process(socket, pid)
      send(pid, :go)
    end

    send(self(), :accept)
    {:noreply, listen}
  end
end
