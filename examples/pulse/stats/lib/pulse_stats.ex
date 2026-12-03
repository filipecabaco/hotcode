defmodule PulseStats do
  @moduledoc """
  How many requests pulse has answered, kept by `PulseStats.Counter` in its own OTP
  application. Every tick carries `%{served: n, app: generation}`: `served` must never go
  backwards (the checker verifies it, and that it counted every answer exactly once), and
  `app` says which `PulseStats.Application.start/2` ran last.

  While the application is restarted in place (versions/v10) the counter does not exist for a
  few milliseconds, and a counter that has just been started again answers `:not_ready` until
  it has its old state back: both calls tolerate that with a short bounded retry.
  """

  @doc "Counts one answered request; returns the new total."
  def count, do: call(:count)

  @doc "`%{served: n, app: generation}`"
  def info, do: call(:info)

  defp call(msg, tries \\ 400) do
    case GenServer.call(PulseStats.Counter, msg) do
      :not_ready when tries > 0 -> retry(msg, tries)
      :not_ready -> exit(:stats_not_ready)
      reply -> reply
    end
  catch
    :exit, _ when tries > 0 -> retry(msg, tries)
  end

  defp retry(msg, tries) do
    Process.sleep(5)
    call(msg, tries - 1)
  end
end
