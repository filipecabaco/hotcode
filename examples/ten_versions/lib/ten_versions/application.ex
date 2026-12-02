defmodule TenVersions.Application do
  @moduledoc false
  use Application

  @impl true
  def start(_type, _args), do: TenVersions.Supervisor.start_link([])
end
