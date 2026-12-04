defmodule Hotcode.StructScanBenchTest do
  @moduledoc """
  What the struct scan costs with many processes. Not run by default (`:bench`):

      mix test --only bench test/struct_scan_bench_test.exs

  `HOTCODE_BENCH_IDLE` (default 20000) idle holders and `HOTCODE_BENCH_BUSY` (default 500)
  busy ones are started; each prints the time and memory of a plan (the scan reads every
  candidate state) and of a deploy (scan again, suspend, migrate, resume), the scheduler
  utilisation during the plan and the longest delay a 1 ms ticker saw. The numbers are in the
  "Operations" guide.
  """
  use ExUnit.Case, async: false

  alias Hotcode.Loader

  @moduletag :bench
  @moduletag timeout: :infinity

  setup_all do
    {:ok,
     v1: Hotcode.Test.build("test/fixtures/scanbench/v1", version: "scan-v1").binary,
     v2: Hotcode.Test.build("test/fixtures/scanbench/v2", version: "scan-v2").binary}
  end

  setup do
    reset()
    Application.put_env(:hotcode, :allowed_prefixes, ["Demo"])

    on_exit(fn ->
      Application.delete_env(:hotcode, :allowed_prefixes)
      Application.delete_env(:hotcode, :struct_scan)
      reset()
    end)

    :ok
  end

  defp reset do
    Loader.reset()

    for m <- [Demo.ScanItem, Demo.ScanHolder] do
      :code.purge(m)
      :code.delete(m)
      :code.purge(m)
    end
  end

  defp unpack(bin) do
    {:ok, bundle} = Hotcode.Bundle.unpack(bin)
    bundle
  end

  defp env(name, default),
    do: name |> System.get_env(Integer.to_string(default)) |> String.to_integer()

  # started idle, then (busy ones) all set to work at once: starting one by one on saturated
  # schedulers would take minutes
  defp start_holders(n, opts) do
    pids =
      for i <- 1..n do
        {:ok, pid} = apply(Demo.ScanHolder, :start, [Keyword.put(opts, :id, i)])
        pid
      end

    if opts[:busy], do: Enum.each(pids, &send(&1, :work))
    pids
  end

  defp stop(pids), do: Enum.each(pids, &Process.exit(&1, :kill))

  # {result, ms, memory delta in MB, scheduler utilisation 0..1, longest ticker delay in ms}
  defp measure(fun) do
    ticker = spawn(fn -> tick(System.monotonic_time(:millisecond), 0) end)
    :erlang.system_flag(:scheduler_wall_time, true)
    sw0 = :erlang.statistics(:scheduler_wall_time)
    mem0 = :erlang.memory(:total)
    t0 = System.monotonic_time(:microsecond)
    result = fun.()
    ms = (System.monotonic_time(:microsecond) - t0) / 1000
    mem = (:erlang.memory(:total) - mem0) / 1_048_576
    sw1 = :erlang.statistics(:scheduler_wall_time)
    send(ticker, {:report, self()})
    max_gap = receive(do: ({:gap, gap} -> gap))

    {active, total} =
      Enum.zip(Enum.sort(sw0), Enum.sort(sw1))
      |> Enum.reduce({0, 0}, fn {{_, a0, t0}, {_, a1, t1}}, {a, t} ->
        {a + (a1 - a0), t + (t1 - t0)}
      end)

    {result, ms, mem, active / max(total, 1), max_gap}
  end

  defp tick(last, max_gap) do
    receive do
      {:report, to} -> send(to, {:gap, max_gap})
    after
      1 ->
        now = System.monotonic_time(:millisecond)
        tick(now, max(max_gap, now - last))
    end
  end

  defp report(label, {_, ms, mem, util, gap}) do
    IO.puts(
      "#{String.pad_trailing(label, 44)} #{:erlang.float_to_binary(ms, decimals: 0)} ms, " <>
        "mem #{:erlang.float_to_binary(mem, decimals: 1)} MB, schedulers #{round(util * 100)}%, " <>
        "ticker max delay #{gap} ms"
    )
  end

  test "idle holders", ctx do
    n = env("HOTCODE_BENCH_IDLE", 20_000)
    {:ok, _} = Loader.deploy(unpack(ctx.v1))
    pids = start_holders(n, size: 100)
    IO.puts("\n#{n} idle holders, #{System.schedulers_online()} schedulers")

    for c <- [16, 64] do
      Application.put_env(:hotcode, :struct_scan, concurrency: c)
      m = measure(fn -> Loader.plan(unpack(ctx.v2)) end)
      {{:ok, plan}, _, _, _, _} = m
      assert plan.processes == n
      report("plan, concurrency #{c}", m)
    end

    Application.put_env(:hotcode, :struct_scan, only: ["Demo.Nothing"])
    report("plan, only: excludes them", measure(fn -> Loader.plan(unpack(ctx.v2)) end))

    Application.put_env(:hotcode, :struct_scan, max_processes: 1000)
    report("plan, max_processes: 1000 (refused)", measure(fn -> Loader.plan(unpack(ctx.v2)) end))

    for s <- [1, 64] do
      Application.put_env(:hotcode, :struct_scan, suspend_concurrency: s)
      m = measure(fn -> Loader.deploy(unpack(ctx.v2)) end)
      {{:ok, r}, _, _, _, _} = m
      assert r.migrated == n
      report("deploy, suspend_concurrency #{s}", m)
      report("rollback, suspend_concurrency #{s}", measure(fn -> Loader.rollback() end))
    end

    stop(pids)
  end

  # Every holder runs flat out, so the run queue holds about n processes: the deploy's own
  # processes (the loader, the read tasks) wait their turn behind them.
  for {label, cfg} <- [
        {"defaults", []},
        {"concurrency 64, suspend_concurrency 64", [concurrency: 64, suspend_concurrency: 64]}
      ] do
    test "busy holders with a large state, #{label}", ctx do
      n = env("HOTCODE_BENCH_BUSY", 500)
      Application.put_env(:hotcode, :struct_scan, unquote(cfg))
      {:ok, _} = Loader.deploy(unpack(ctx.v1))
      pids = start_holders(n, size: 10_000, busy: 2)
      IO.puts("\n#{n} busy holders (2 ms per message, 10 000-element payload), #{unquote(label)}")
      Process.sleep(500)

      m = measure(fn -> Loader.plan(unpack(ctx.v2)) end)
      {{:ok, plan}, _, _, _, _} = m
      report("plan (#{plan.processes} holders)", m)

      m = measure(fn -> Loader.deploy(unpack(ctx.v2), suspend_timeout: 30_000) end)
      report("deploy: #{inspect(elem(elem(m, 0), 0))}", m)
      stop(pids)
    end
  end
end
