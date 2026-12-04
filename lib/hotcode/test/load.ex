defmodule Hotcode.Test.Load do
  @moduledoc """
  The result of `Hotcode.Test.with_load/3`: traffic kept up while something (a deploy) ran.

    * `sent` - how many times the load function was called
    * `ok` - how many of those calls returned
    * `failed` - how many raised, exited or threw
    * `failures` - the first few failures, `{n, kind, reason}`
    * `during` - how many calls were started while the action ran
    * `result` - what the action returned

  The counts depend on the machine: assert on `failed`, `failures` and on what the receiving
  side counted (`Hotcode.Test.assert_no_lost_messages/2`), not on exact numbers.
  """

  defstruct sent: 0, ok: 0, failed: 0, failures: [], during: 0, result: nil

  @type t :: %__MODULE__{
          sent: non_neg_integer(),
          ok: non_neg_integer(),
          failed: non_neg_integer(),
          failures: [{pos_integer(), atom(), term()}],
          during: non_neg_integer(),
          result: term()
        }

  # counters: 1 sent, 2 ok, 3 failed, 4 sent while the action ran
  @sent 1
  @ok 2
  @failed 3
  @during 4
  @keep 10

  @doc false
  # The implementation of `Hotcode.Test.with_load/3`.
  def run(load, opts, action) when is_function(load, 1) and is_function(action, 0) do
    workers = Keyword.get(opts, :concurrency, 1)
    before = Keyword.get(opts, :before, 20)
    afterwards = Keyword.get(opts, :after, 20)
    timeout = Keyword.get(opts, :timeout, 10_000)

    counters = :counters.new(4, [:atomics])
    # 0: before the action, 1: during, 2: stop
    phase = :atomics.new(1, [])

    tasks =
      for _ <- 1..workers do
        Task.async(fn -> work(load, counters, phase, []) end)
      end

    try do
      wait_for(counters, before, timeout, "before the action")
      :atomics.put(phase, 1, 1)
      result = action.()
      :atomics.put(phase, 1, 0)
      wait_for(counters, ok_or_failed(counters) + afterwards, timeout, "after the action")
      :atomics.put(phase, 1, 2)

      failures =
        tasks
        |> Enum.flat_map(&Task.await(&1, timeout))
        |> Enum.sort()
        |> Enum.take(@keep)

      %__MODULE__{
        sent: :counters.get(counters, @sent),
        ok: :counters.get(counters, @ok),
        failed: :counters.get(counters, @failed),
        failures: failures,
        during: :counters.get(counters, @during),
        result: result
      }
    after
      :atomics.put(phase, 1, 2)
      Enum.each(tasks, &Task.shutdown(&1, :brutal_kill))
    end
  end

  defp work(load, counters, phase, failures) do
    case :atomics.get(phase, 1) do
      2 ->
        failures

      p ->
        n = count_sent(counters, p)
        failures = call_load(load, n, counters, failures)
        work(load, counters, phase, failures)
    end
  end

  # the number of this call
  defp count_sent(counters, p) do
    :counters.add(counters, @sent, 1)
    if p == 1, do: :counters.add(counters, @during, 1)
    :counters.get(counters, @sent)
  end

  defp call_load(load, n, counters, failures) do
    load.(n)
    :counters.add(counters, @ok, 1)
    failures
  catch
    kind, reason ->
      :counters.add(counters, @failed, 1)
      keep_failure(failures, {n, kind, reason})
  end

  defp keep_failure(failures, failure) when length(failures) < @keep, do: [failure | failures]
  defp keep_failure(failures, _failure), do: failures

  defp ok_or_failed(counters), do: :counters.get(counters, @ok) + :counters.get(counters, @failed)

  defp wait_for(counters, target, timeout, label) do
    deadline = System.monotonic_time(:millisecond) + timeout
    wait_until(counters, target, deadline, label)
  end

  defp wait_until(counters, target, deadline, label) do
    cond do
      ok_or_failed(counters) >= target ->
        :ok

      System.monotonic_time(:millisecond) > deadline ->
        raise "Hotcode.Test.with_load/3: the load did not reach #{target} completed calls " <>
                "#{label} (#{ok_or_failed(counters)} so far): is the load function blocked?"

      true ->
        Process.sleep(1)
        wait_until(counters, target, deadline, label)
    end
  end
end
