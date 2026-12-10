defmodule Demo.Application do
  @moduledoc false
  use Application

  # Never changes between versions: no deploy touches the pool, the listener, the cluster or
  # the ETS tables. (v12 changes the children of Demo.Edge.)
  @impl true
  def start(_type, _args) do
    children =
      case Application.get_env(:demo, :role) do
        "swarm" ->
          [Demo.Swarm]

        _ ->
          :persistent_term.put({Demo, :rows}, :counters.new(1, [:write_concurrency]))
          Demo.DeployFeed.attach()

          [
            {DNSCluster, query: System.get_env("DNS_CLUSTER_QUERY") || :ignore},
            Demo.Repo,
            {Phoenix.PubSub, name: Demo.PubSub},
            {Registry, keys: :unique, name: Demo.Streams},
            Demo.Tables,
            Demo.Mesh,
            Demo.Reporter,
            Demo.Edge,
            DemoWeb.Endpoint
          ]
      end

    Supervisor.start_link(children, strategy: :one_for_one, name: Demo.Supervisor)
  end
end
