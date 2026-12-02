defmodule TenVersions.Supervisor do
  @moduledoc """
  Version 9: the Ticker's child spec changes (50 ms, was 200): swapped, its tick count kept.
  """
  use Supervisor

  def start_link(_), do: Supervisor.start_link(__MODULE__, :ok, name: __MODULE__)

  @impl true
  def init(:ok) do
    Supervisor.init(
      [
        {DynamicSupervisor, name: TenVersions.Sessions, strategy: :one_for_one},
        TenVersions.Listener,
        %{id: :ticker, start: {TenVersions.Ticker, :start_link, [50]}}
      ],
      strategy: :one_for_one
    )
  end
end
