defmodule Beacon.Application do
  @moduledoc false
  use Application

  @impl true
  def start(_type, _args),
    do: Supervisor.start_link([Beacon.Ticker], strategy: :one_for_one, name: Beacon.Supervisor)
end
