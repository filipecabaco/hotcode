defmodule Demo.Linger do
  use Hotcode.Versioned, vsn: 2

  def start_link(_), do: GenServer.start_link(__MODULE__, nil)
  def get(pid), do: GenServer.call(pid, :get)
  def extra(pid), do: GenServer.call(pid, :extra)
  def spin, do: spawn(fn -> loop() end)

  defp loop do
    receive do
      :stop -> :ok
      _ -> loop()
    end
  end

  @impl true
  def init(_), do: {:ok, %{n: 1, extra: :x}}

  @impl true
  def upgrade(1, s), do: Map.put(s, :extra, :x)

  @impl true
  def downgrade(2, s), do: Map.delete(s, :extra)

  @impl true
  def handle_call(:get, _, s), do: {:reply, s, s}
  def handle_call(:extra, _, s), do: {:reply, s.extra, s}
end
