defmodule Hotcode.CrossNodeTest do
  @moduledoc """
  `:cross_node_contract`: a plan lists the functions a patch removes or adds that the app calls
  on other nodes with a literal module and function (`:erpc`, `:rpc`, `Node.spawn`, `:gen_rpc`).
  """
  use ExUnit.Case, async: false

  alias Hotcode.{CrossNode, Loader}

  setup_all do
    {:ok,
     v1: Hotcode.Test.build("test/fixtures/crossnode/v1", version: "cross-v1"),
     v2: Hotcode.Test.build("test/fixtures/crossnode/v2", version: "cross-v2")}
  end

  setup do
    reset()
    on_exit(&reset/0)
    :ok
  end

  defp reset do
    Loader.reset()

    for m <- [Demo.Remote.Target, Demo.Remote.Caller] do
      :code.purge(m)
      :code.delete(m)
      :code.purge(m)
    end
  end

  defp unpack(release) do
    {:ok, bundle} = Hotcode.Bundle.unpack(release.binary)
    bundle
  end

  defp beam(release, mod), do: File.read!(Path.join(release.dir, "#{mod}.beam"))

  test "remote_calls/1 reads the call sites with literal module and function", ctx do
    calls = CrossNode.remote_calls(beam(ctx.v1, Demo.Remote.Caller))

    assert %{module: Demo.Remote.Target, function: :old, arity: 0, via: "erpc:call/4"} in strip(
             calls
           )

    assert %{module: Demo.Remote.Target, function: :ping, arity: 1, via: "rpc:call/4"} in strip(
             calls
           )

    assert %{module: Demo.Remote.Target, function: :stays, arity: 0, via: "erpc:call/5"} in strip(
             calls
           )

    # apply/3 is local
    assert length(calls) == 3

    calls = strip(CrossNode.remote_calls(beam(ctx.v2, Demo.Remote.Caller)))
    # Node.spawn/4 is inlined to :erlang.spawn/4; the argument list is built in place
    assert %{module: Demo.Remote.Target, function: :ping, arity: 2, via: "erlang:spawn/4"} in calls
    # a module in a variable is not recognised
    refute Enum.any?(calls, &(&1.function == :old))
  end

  defp strip(calls), do: Enum.map(calls, &Map.delete(&1, :caller))

  test "the plan warns about removed and added functions called across nodes", ctx do
    {:ok, _} = Loader.deploy(unpack(ctx.v1))
    {:ok, plan} = Loader.plan(unpack(ctx.v2))

    found =
      for f <- plan.findings, f.code == :cross_node_contract, do: {f.change, f.function}

    assert Enum.sort(found) ==
             Enum.sort(removed: "old/0", removed: "ping/1", added: "fresh/1", added: "ping/2")

    assert Enum.all?(plan.findings, &(&1.code != :cross_node_contract or &1.severity == :warn))

    [old] = Enum.filter(plan.findings, &(&1[:function] == "old/0"))
    assert old.caller == Demo.Remote.Caller
    assert old.message =~ "Hotcode.Cluster.applied?/1"
    assert is_binary(Hotcode.JSON.encode!(old))

    # a warning: the deploy goes ahead
    assert {:ok, _} = Loader.deploy(unpack(ctx.v2))
  end

  test "nothing is reported when no export changes", ctx do
    {:ok, _} = Loader.deploy(unpack(ctx.v1))
    {:ok, plan} = Loader.plan(unpack(ctx.v1))
    refute Enum.any?(plan.findings, &(&1.code == :cross_node_contract))
  end
end
