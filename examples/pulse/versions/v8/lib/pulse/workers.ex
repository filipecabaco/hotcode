defmodule Pulse.Workers do
  @moduledoc """
  The supervisor whose children change between versions. When a deploy changes this module,
  Hotcode compares its child list before and after and applies the difference to the RUNNING
  tree: a child added is started (versions/v8), a child whose spec changed is replaced
  (versions/v9), a child removed is stopped. Rollbacks reconcile it back.
  """
  use Supervisor

  def start_link(_), do: Supervisor.start_link(__MODULE__, nil, name: __MODULE__)

  # init/1 is called again by every deploy that changes this module: keep it free of side
  # effects (Hotcode runs it in a throwaway process to learn which children it wants)
  @impl true
  def init(nil) do
    children = [
      Pulse.Ticker,
      # owns every feed connection: config :hotcode, retain_state: [Pulse.Feed]
      Pulse.Feed,
      {Pulse.Feed.Acceptor, Application.fetch_env!(:pulse, :feed_port)},
      # v8: a NEW child, started by the deploy. Nothing uses it before versions/v9.
      Pulse.Census
    ]

    Supervisor.init(children, strategy: :one_for_one)
  end
end
