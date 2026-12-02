defmodule Edge.Supervisor do
  @moduledoc """
  The edge: Postgres (an Ecto pool), PubSub, a broadcast hub, a TCP listener with a session per
  connection, and a Phoenix endpoint serving LiveView. Never changes between versions: no deploy
  touches a listening socket or a database connection.
  """
  use Supervisor

  def start_link(_), do: Supervisor.start_link(__MODULE__, :ok, name: __MODULE__)

  @impl true
  def init(:ok) do
    Supervisor.init(
      [
        Edge.Repo,
        {Phoenix.PubSub, name: Edge.PubSub},
        Edge.Hub,
        {DynamicSupervisor, name: Edge.TcpSessions, strategy: :one_for_one},
        Edge.TcpListener,
        EdgeWeb.Endpoint
      ],
      strategy: :one_for_one
    )
  end
end
