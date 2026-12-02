defmodule Demo.Sup do
  use Supervisor

  def start_link(_), do: Supervisor.start_link(__MODULE__, nil)

  @impl true
  def init(_) do
    # same children as v1, but :a is now started with a different argument
    Supervisor.init(
      [%{id: :a, start: {Hotcode.Demo.Box, :start_link, [99]}}],
      strategy: :one_for_one
    )
  end
end
