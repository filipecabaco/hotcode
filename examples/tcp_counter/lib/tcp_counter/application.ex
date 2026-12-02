defmodule TcpCounter.Application do
  @moduledoc false
  use Application

  @impl true
  def start(_type, _args) do
    children = [
      {DynamicSupervisor, name: TcpCounter.Sessions, strategy: :one_for_one},
      TcpCounter.Listener
    ]

    Supervisor.start_link(children, strategy: :one_for_one, name: TcpCounter.Supervisor)
  end
end
