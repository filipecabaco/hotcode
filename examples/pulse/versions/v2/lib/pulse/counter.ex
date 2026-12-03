defmodule Pulse.Counter do
  @moduledoc "Kept in each channel's `socket.assigns.counter` for as long as the client stays."
  # v2: `last` remembers the checksum this client got last time
  defstruct n: 0, last: nil

  @doc "Counts one request: a checksum from the Rust NIF, a row in Postgres, one more served."
  def bump(%__MODULE__{} = c, client) do
    n = c.n + 1
    ck = Pulse.Native.checksum("pulse-#{n}")
    :ok = Pulse.Hit.record(client, n, ck)
    PulseStats.count()
    {%{c | n: n, last: ck}, ck}
  end
end
