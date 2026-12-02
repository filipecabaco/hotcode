defmodule Demo.Linger do
  @moduledoc "A GenServer plus a plain process that stays on this code version (a local-loop)."
  use Hotcode.Versioned, vsn: 1

  def start_link(_), do: GenServer.start_link(__MODULE__, nil)
  def get(pid), do: GenServer.call(pid, :get)
  def spin, do: spawn(fn -> loop() end)

  # local tail call: never leaves the code version it started in
  defp loop do
    receive do
      :stop -> :ok
      _ -> loop()
    end
  end

  @impl true
  def init(_), do: {:ok, %{n: 1}}

  @impl true
  def handle_call(:get, _, s), do: {:reply, s, s}
end
