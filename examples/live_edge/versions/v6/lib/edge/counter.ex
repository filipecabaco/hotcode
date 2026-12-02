defmodule Edge.Counter do
  @moduledoc """
  Version 6: the same code as v5, shipped together with newer dependencies.

  One struct shared by TCP sessions and LiveViews: a change to it reaches both.
  """
  defstruct n: 0, history: [], cents: 0

  def new, do: %__MODULE__{}

  @doc "Counts one request; returns the new counter and a reply (a map every transport renders)."
  def bump(%__MODULE__{} = c, conn \\ "") do
    n = c.n + 1
    ck = Native.hash("edge-#{n}")
    :ok = Edge.Events.record(conn, n, ck, "fnv1a-rust-v2")
    c = %{c | n: n, history: Enum.take([n | c.history], 5), cents: n * 100}
    {c, %{v: 6, n: n, ck: ck, nif: Native.version(), hist: length(c.history), cents: c.cents}}
  end
end
