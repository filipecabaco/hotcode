defmodule TenVersions.Supervisor do
  @moduledoc """
  Version 2: unchanged tree.
  """
  use Supervisor

  def start_link(_), do: Supervisor.start_link(__MODULE__, :ok, name: __MODULE__)

  @impl true
  def init(:ok) do
    Supervisor.init(
      [
        {DynamicSupervisor, name: TenVersions.Sessions, strategy: :one_for_one},
        TenVersions.Listener
      ],
      strategy: :one_for_one
    )
  end
end
