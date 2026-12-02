defmodule Edge.Application do
  @moduledoc false
  use Application

  @impl true
  def start(_type, _args) do
    {:ok, _} = Application.ensure_all_started(:native)
    Edge.Supervisor.start_link([])
  end
end
