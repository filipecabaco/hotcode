defmodule Hotcode.ClosureScanTest do
  @moduledoc """
  The plan reads the states of the processes a deploy touches and reports closures that point
  at code the deploy displaces (`:closure_in_state`), and the struct scan's knobs
  (`struct_scan: [only:, max_processes:]`).
  """
  use ExUnit.Case, async: false

  alias Hotcode.Loader

  setup_all do
    {:ok,
     v1: Hotcode.Test.build("test/fixtures/closure/v1", version: "closure-v1").binary,
     v2: Hotcode.Test.build("test/fixtures/closure/v2", version: "closure-v2").binary}
  end

  setup do
    reset()

    on_exit(fn ->
      for k <- [:block_on_closure_in_state, :struct_scan, :allowed_prefixes],
          do: Application.delete_env(:hotcode, k)

      reset()
    end)

    :ok
  end

  defp reset do
    Loader.reset()

    for m <- [Demo.Closure, Demo.ClosureKeeper] do
      :code.purge(m)
      :code.delete(m)
      :code.purge(m)
    end
  end

  defp unpack(bin) do
    {:ok, bundle} = Hotcode.Bundle.unpack(bin)
    bundle
  end

  defp plan(bin) do
    {:ok, plan} = Loader.plan(unpack(bin))
    plan
  end

  defp closure_findings(plan), do: Enum.filter(plan.findings, &(&1.code == :closure_in_state))

  test "a closure of the patched module kept in a process state is reported, with its path",
       ctx do
    {:ok, _} = Loader.deploy(unpack(ctx.v1))
    {:ok, pid} = apply(Demo.Closure, :start_link, [:closure_holder])

    assert [finding] = closure_findings(plan(ctx.v2))
    assert finding.severity == :warn
    assert finding.module == Demo.Closure
    assert finding.closure_module == Demo.Closure
    assert finding.path == "state.callbacks.0"
    assert finding.process == ":closure_holder"
    assert finding.processes == 1
    assert finding.message =~ ":badfun"

    # the external capture in the same state (&Demo.Closure.ext/1) is not reported, and a
    # warning does not stop the deploy
    assert {:ok, _} = Loader.deploy(unpack(ctx.v2))
    assert Process.alive?(pid)

    # it encodes as JSON (the plan travels over HTTP)
    assert is_binary(Hotcode.JSON.encode!(finding))
  end

  test "block_on_closure_in_state: true makes it a block", ctx do
    {:ok, _} = Loader.deploy(unpack(ctx.v1))
    {:ok, _pid} = apply(Demo.Closure, :start_link, [:closure_holder_blocked])
    Application.put_env(:hotcode, :block_on_closure_in_state, true)

    assert [%{severity: :block}] = closure_findings(plan(ctx.v2))
    assert {:error, {:blocked, [%{code: :closure_in_state}]}} = Loader.deploy(unpack(ctx.v2))
    assert Loader.status().version == "closure-v1"
  end

  test "a process that only holds a changed struct is read once, for the struct and the closure",
       ctx do
    Application.put_env(:hotcode, :allowed_prefixes, ["Demo"])
    {:ok, _} = Loader.deploy(unpack(ctx.v1))
    fun = apply(Demo.Closure, :make_fun, [])
    {:ok, keeper} = apply(Demo.ClosureKeeper, :start_link, [fun])

    # a closure made by code that is not in the patch is never reported
    {:ok, other} = apply(Demo.ClosureKeeper, :start_link, [fn x -> x end])

    plan = plan(ctx.v2)
    assert [finding] = closure_findings(plan)
    assert finding.module == Demo.ClosureKeeper
    assert finding.path == "state.1.0.1"
    assert finding.process == inspect(keeper)

    assert {:ok, report} = Loader.deploy(unpack(ctx.v2))
    # both keepers hold the changed struct: migrated
    assert report.processes >= 2
    assert {%{size: 0}, _} = :sys.get_state(keeper)
    assert {%{size: 0}, _} = :sys.get_state(other)
  end

  test "struct_scan: [only: ...] leaves out processes whose initial call does not match", ctx do
    Application.put_env(:hotcode, :allowed_prefixes, ["Demo"])
    {:ok, _} = Loader.deploy(unpack(ctx.v1))
    {:ok, keeper} = apply(Demo.ClosureKeeper, :start_link, [&Function.identity/1])

    Application.put_env(:hotcode, :struct_scan, only: ["Demo.Other"])
    assert plan(ctx.v2).processes == 0

    Application.put_env(:hotcode, :struct_scan, only: [Demo.ClosureKeeper])
    assert plan(ctx.v2).processes == 1

    assert {:ok, _} = Loader.deploy(unpack(ctx.v2))
    assert {%{size: 0}, _} = :sys.get_state(keeper)
  end

  test "struct_scan: [max_processes: n] refuses a larger scan in the plan, with a reason",
       ctx do
    Application.put_env(:hotcode, :allowed_prefixes, ["Demo"])
    {:ok, _} = Loader.deploy(unpack(ctx.v1))

    keepers =
      for _ <- 1..3 do
        {:ok, pid} = apply(Demo.ClosureKeeper, :start_link, [&Function.identity/1])
        pid
      end

    Application.put_env(:hotcode, :struct_scan, max_processes: 2)
    plan = plan(ctx.v2)
    assert [limit] = Enum.filter(plan.findings, &(&1.code == :struct_scan_limit))
    assert limit.severity == :block
    assert limit.message =~ "3 processes"

    assert {:error, {:blocked, [%{code: :struct_scan_limit}]}} = Loader.deploy(unpack(ctx.v2))
    # nothing was touched: the structs keep their old shape
    for pid <- keepers do
      {struct, _} = :sys.get_state(pid)
      refute Map.has_key?(struct, :size)
    end
  end

  describe "Hotcode.Closures.find/3" do
    test "walks maps, lists, tuples, structs and captured variables" do
      inner = fn -> :ok end
      outer = fn -> inner.() end
      state = %{"key" => {:a, [inner]}, nested: %URI{host: outer}}

      {hits, :complete} = Hotcode.Closures.find(state, [__MODULE__])
      paths = Enum.map(hits, & &1.path) |> Enum.sort()

      assert ~s(state["key"].1.0) in paths
      assert "state.nested.host" in paths
      assert "state.nested.host.(captured).0" in paths
    end

    test "stops at the bounds and says so" do
      deep = Enum.reduce(1..50, fn -> :ok end, fn _, acc -> [acc] end)
      assert {[], :truncated} = Hotcode.Closures.find(deep, [__MODULE__], max_depth: 10)

      wide = List.duplicate(:x, 1_000) ++ [fn -> :ok end]
      assert {[], :truncated} = Hotcode.Closures.find(wide, [__MODULE__], max_terms: 100)
      assert {[_], :complete} = Hotcode.Closures.find(wide, [__MODULE__])
    end

    test "external captures and other modules' closures are not reported" do
      assert {[], :complete} =
               Hotcode.Closures.find([&Enum.map/2, &String.upcase/1], [Enum, String])
    end
  end
end
