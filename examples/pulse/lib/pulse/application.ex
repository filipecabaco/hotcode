defmodule Pulse.Application do
  @moduledoc false
  use Application

  # Never changes between versions: no deploy touches the database pool or the listener.
  @impl true
  def start(_type, _args) do
    # its own application, so that versions/v10 can restart it in place (see stats/mix.exs)
    {:ok, _} = Application.ensure_all_started(:pulse_stats)

    children = [
      Pulse.Repo,
      {Phoenix.PubSub, name: Pulse.PubSub},
      PulseWeb.Endpoint,
      # the workers a deploy may add to, remove from or change (Hotcode reconciles it)
      Pulse.Workers
    ]

    Supervisor.start_link(children, strategy: :one_for_one, name: Pulse.Supervisor)
  end
end
