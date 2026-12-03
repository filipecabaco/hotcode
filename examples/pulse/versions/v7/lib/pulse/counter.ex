defmodule Pulse.Counter do
  @moduledoc "Kept in each channel's `socket.assigns.counter` for as long as the client stays."
  defstruct n: 0, last: nil

  @doc "Counts one request: a checksum from the Rust NIF, a row in Postgres, one more served."
  def bump(%__MODULE__{} = c, client) do
    # THE REGRESSION, a "harmless reordering": the checksum is now taken BEFORE the count is
    # incremented, so every answer carries the checksum of the previous request
    ck = Pulse.Native.checksum("pulse-#{c.n}")
    n = c.n + 1
    :ok = Pulse.Hit.record(client, n, ck)
    PulseStats.count()
    {%{c | n: n, last: ck}, ck}
  end
end
