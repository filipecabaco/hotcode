defmodule Demo.Stuck do
  @moduledoc """
  PITFALL: a plain process looping through a *local* call never leaves the code
  version it started in. After two reloads the VM must kill it (`:code.purge`)
  or refuse to load (`:code.soft_purge`, which is what Hotcode.Loader uses).
  GenServers are fine: their loop calls the callback module with a remote call.
  """

  def start, do: spawn(fn -> loop() end)

  # local tail call: stays on the code version it was entered from
  defp loop do
    receive do
      {:ping, from} ->
        send(from, :pong_v1)
        loop()
    end
  end
end
