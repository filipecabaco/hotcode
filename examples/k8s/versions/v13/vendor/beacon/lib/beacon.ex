defmodule Beacon do
  @moduledoc "A library that only works once its application is started: it ticks in a process."

  @doc "Ticks since the application started on this node."
  def ticks, do: GenServer.call(Beacon.Ticker, :ticks)
end
