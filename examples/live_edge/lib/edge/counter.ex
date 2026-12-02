defmodule Edge.Counter do
  @moduledoc """
  Version 1: baseline. A request counter, a checksum computed by a Rust NIF, one Postgres row
  per request.

  One struct shared by TCP sessions and LiveViews: a change to it reaches both.
  """
  defstruct n: 0

  def new, do: %__MODULE__{}

  @doc "Counts one request; returns the new counter and a reply (a map every transport renders)."
  def bump(%__MODULE__{} = c, conn \\ "") do
    n = c.n + 1
    ck = Native.hash("edge-#{n}")
    :ok = Edge.Events.record(conn, n, ck)
    {%{c | n: n}, %{v: 1, n: n, ck: ck, nif: Native.version()}}
  end
end
