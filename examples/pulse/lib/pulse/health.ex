defmodule Pulse.Health do
  @moduledoc """
  The health gate of a rolling deploy (`config :hotcode, health_check: {Pulse.Health, :check, []}`).
  `Hotcode.Rollout` runs it ON each node right after that node took the release (and `settle` ms
  later), before it moves on to the next node. A failure stops the roll and undoes the release on
  every node it already reached.

  The node is healthy when its endpoint and its stats application answer, and the unhealthy
  flag file does not exist. The flag (`elixir ctl.exs health c fail`) stands in for a node that
  does not serve after the release: a disk that filled up, a dependency it cannot reach.
  """

  def check do
    flag = Application.get_env(:pulse, :unhealthy_flag)

    cond do
      flag && File.exists?(flag) -> {:error, {:unhealthy, String.trim(File.read!(flag))}}
      Process.whereis(PulseWeb.Endpoint) == nil -> {:error, :endpoint_down}
      not stats?() -> {:error, :stats_down}
      true -> :ok
    end
  end

  defp stats? do
    match?(%{served: _}, PulseStats.info())
  catch
    :exit, _ -> false
  end
end
