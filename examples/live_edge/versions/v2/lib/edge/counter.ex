defmodule Edge.Counter do
  @moduledoc """
  Version 2: history of recent counts.

  One struct shared by TCP sessions and LiveViews: a change to it reaches both.
  """
  defstruct n: 0, history: []

  def new, do: %__MODULE__{}

  @doc "Counts one request; returns the new counter and a reply (a map every transport renders)."
  def bump(%__MODULE__{} = c, conn \\ "") do
    n = c.n + 1
    ck = Native.hash("edge-#{n}")
    :ok = Edge.Events.record(conn, n, ck)
    c = %{c | n: n, history: Enum.take([n | c.history], 5)}
    {c, %{v: 2, n: n, ck: ck, nif: Native.version(), hist: length(c.history)}}
  end
end
