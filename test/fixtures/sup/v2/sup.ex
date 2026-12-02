defmodule Demo.Sup do
  use Supervisor

  def start_link(_), do: Supervisor.start_link(__MODULE__, nil)

  @impl true
  def init(_) do
    Supervisor.init(
      [
        %{id: :a, start: {Hotcode.Demo.Box, :start_link, [1]}},
        %{id: :b, start: {Hotcode.Demo.Box, :start_link, [2]}}
      ],
      strategy: :one_for_one
    )
  end
end
