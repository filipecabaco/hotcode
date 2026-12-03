defmodule Hotcode.WirePinger do
  @moduledoc false
  @compile {:no_warn_undefined, Demo.Wire}
  # Runs ON a node (not hot-loaded): sends numbered pings to targets as fast as it can, through
  # whatever `Demo.Wire` is live at that instant, and reports what it sent.

  def start(targets), do: spawn(fn -> loop(targets, 1, Map.new(targets, &{&1, 0})) end)

  def stop(pid) do
    ref = make_ref()
    send(pid, {:stop, self(), ref})

    receive do
      {^ref, sent} -> sent
    after
      5_000 -> :timeout
    end
  end

  defp loop(targets, n, sent) do
    receive do
      {:stop, from, ref} -> send(from, {ref, sent})
    after
      0 ->
        sent =
          Enum.reduce(targets, sent, fn t, acc ->
            Demo.Wire.send_ping(t, n)
            Map.update!(acc, t, &(&1 + 1))
          end)

        Process.sleep(2)
        loop(targets, n + 1, sent)
    end
  end
end
