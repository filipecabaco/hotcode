defmodule DepApp.Application do
  @moduledoc false
  use Application

  def start(_type, _args) do
    result =
      Supervisor.start_link(
        [
          {DynamicSupervisor, name: DepApp.Sessions, strategy: :one_for_one},
          DepApp.Listener
        ],
        strategy: :one_for_one
      )

    # a clustered run: join the node named in CLUSTER_PEER (distribution comes from the VM flags)
    with peer when is_binary(peer) <- System.get_env("CLUSTER_PEER") do
      spawn(fn -> join(String.to_atom(peer), 100) end)
    end

    result
  end

  defp join(_peer, 0), do: :gave_up

  defp join(peer, tries) do
    unless Node.connect(peer) == true do
      Process.sleep(100)
      join(peer, tries - 1)
    end
  end
end

defmodule DepApp.Listener do
  @moduledoc false
  use GenServer

  def start_link(_), do: GenServer.start_link(__MODULE__, nil)

  def init(nil) do
    {:ok, l} =
      :gen_tcp.listen(Application.fetch_env!(:dep_app, :port),
        ip: {127, 0, 0, 1},
        reuseaddr: true,
        active: false,
        packet: :line,
        mode: :binary
      )

    send(self(), :accept)
    {:ok, l}
  end

  def handle_info(:accept, l) do
    with {:ok, s} <- :gen_tcp.accept(l, 200) do
      {:ok, pid} = DynamicSupervisor.start_child(DepApp.Sessions, {DepApp.Session, s})
      :ok = :gen_tcp.controlling_process(s, pid)
      send(pid, :go)
    end

    send(self(), :accept)
    {:noreply, l}
  end
end

defmodule DepApp.Session do
  @moduledoc """
  One process per connection. Its state holds a struct that belongs to a DEPENDENCY, and each
  reply calls the dependency, including through one of its protocols.
  """
  use GenServer, restart: :temporary

  def start_link(socket), do: GenServer.start_link(__MODULE__, socket)

  def init(socket), do: {:ok, %{socket: socket, n: 0, shape: Fxdep.Shape.new()}}

  def handle_info(:go, s) do
    :inet.setopts(s.socket, active: true)
    {:noreply, s}
  end

  def handle_info({:tcp, _, _line}, s) do
    n = s.n + 1

    desc =
      try do
        Fxdep.Describe.describe(5)
      rescue
        Protocol.UndefinedError -> "none"
      end

    :gen_tcp.send(
      s.socket,
      "n=#{n} greet=#{Fxdep.greet()} int=#{desc} shape=#{inspect(Map.from_struct(s.shape))}\n"
    )

    {:noreply, %{s | n: n}}
  end

  def handle_info({:tcp_closed, _}, s), do: {:stop, :normal, s}
end

defmodule DepApp.Health do
  @moduledoc false
  # `config :hotcode, health_check:` when HEALTH_FAIL=1 (config/runtime.exs): never healthy
  def check, do: {:error, :nope}
end

defmodule DepApp.SlowDeploy do
  @moduledoc false
  # a hook that takes its time after a real deploy (never on a plan or a preflight)
  @behaviour Hotcode.Hook

  @impl true
  def after_deploy(_report), do: Process.sleep(Application.fetch_env!(:hotcode, :slow_deploy_ms))
end
