defmodule TenVersions.Supervisor do
  @moduledoc """
  Version 7: the supervisor gains a child, a `Ticker`: the tree is reconciled in place (nothing uses it yet).
  """
  use Supervisor

  def start_link(_), do: Supervisor.start_link(__MODULE__, :ok, name: __MODULE__)

  @impl true
  def init(:ok) do
    Supervisor.init(
      [
        {DynamicSupervisor, name: TenVersions.Sessions, strategy: :one_for_one},
        TenVersions.Listener,
        %{id: :ticker, start: {TenVersions.Ticker, :start_link, [200]}}
      ],
      strategy: :one_for_one
    )
  end
end
