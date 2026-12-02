defmodule Edge.Counter do
  @moduledoc """
  Version 7: a BIG REGRESSION: buggy NIF, a counting bug, a broken hub, reshaped state.

  One struct shared by TCP sessions and LiveViews: a change to it reaches both.
  """
  defstruct n: 0, cents: 0, streak: 0

  def new, do: %__MODULE__{}

  @doc "Counts one request; returns the new counter and a reply (a map every transport renders)."
  def bump(%__MODULE__{} = c, conn \\ "") do
    # REGRESSION: every 10th request is counted twice, so the count skips a number
    n = c.n + if rem(c.n, 10) == 9, do: 2, else: 1
    ck = Native.hash("edge-#{n}")
    :ok = Edge.Events.record(conn, n, ck, "fnv1a-rust-v2")
    c = %{c | n: n, cents: n * 100, streak: c.streak + 1}
    {c, %{v: 7, n: n, ck: ck, nif: Native.version(), cents: n * 100, streak: c.streak + 1}}
  end
end
