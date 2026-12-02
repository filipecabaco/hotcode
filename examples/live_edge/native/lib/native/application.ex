defmodule Native.Application do
  @moduledoc false
  use Application

  @impl true
  def start(_type, _args) do
    Supervisor.start_link([Native.Stats], strategy: :one_for_one, name: Native.Supervisor)
  end
end
