defmodule Demo.Stuck do
  @moduledoc "v2 of the pitfall module; see v1."

  def start, do: spawn(fn -> loop() end)

  defp loop do
    receive do
      {:ping, from} ->
        send(from, :pong_v2)
        loop()
    end
  end
end
