defmodule Hotcode.ClusterMembersTest do
  @moduledoc """
  Every node keeps the table of the cluster: who runs which release, kept fresh by announcements
  and by a periodic probe, with a convergence report that alerts and changes nothing.
  """
  use ExUnit.Case, async: false

  import Hotcode.TestCluster
  import Hotcode.Fixtures

  alias Hotcode.Cluster.Members

  @moduletag :cluster
  @moduletag timeout: 180_000

  @key "Elixir.Demo.Session"

  setup_all do
    bundles()
    :ok
  end

  defp v2, do: signed(:v2, %{@key => md5(:v1, Demo.Session)})

  defp env(opts \\ []) do
    conf = [mode: :report, after_ms: 700, interval_ms: 150] |> Keyword.merge(opts)
    for n <- [:a, :b, :c], into: %{}, do: {n, [convergence: conf]}
  end

  defp members(node), do: call(node, Hotcode.Cluster, :members, [])
  defp report(node), do: call(node, Members, :report, [])
  defp seen(node), do: for(m <- members(node), into: %{}, do: {m.node, m.version})

  defp wait_until(fun, tries \\ 80) do
    cond do
      fun.() -> :ok
      tries == 0 -> flunk("condition not reached in time")
      true -> Process.sleep(100) && wait_until(fun, tries - 1)
    end
  end

  test "every node has the table of every node, with the release it runs" do
    [a, b, c] = start([:a, :b, :c], env: env())

    wait_until(fn -> map_size(seen(b)) == 3 end)
    assert seen(a) == %{a.node => "1", b.node => "1", c.node => "1"}
    assert seen(c) == seen(a)
    assert Enum.all?(members(a), &(&1.status == :up))
  end

  test "a node that deploys announces it: the peers know before the next probe" do
    # a probe every minute: only the announcement can explain a fast answer
    [a, b, c] = start([:a, :b, :c], env: env(interval_ms: 60_000, after_ms: 60_000))
    wait_until(fn -> map_size(seen(b)) == 3 end)

    assert {:ok, _} = roll(a, v2(), [a])
    wait_until(fn -> seen(b)[a.node] == "2" end, 30)
    assert seen(c)[a.node] == "2"
    assert seen(b)[b.node] == "1"
  end

  test "a cluster left on two releases is reported after the grace, and nothing is changed" do
    [a, b, c] = start([:a, :b, :c], env: env())
    wait_until(fn -> map_size(seen(b)) == 3 end)

    assert {:ok, _} = roll(a, v2(), [a])
    # not yet: the grace has not passed
    refute report(b).diverged?

    wait_until(fn -> report(b).diverged? end)
    assert %{versions: vs, majority: "1"} = report(b)
    assert vs == %{a.node => "2", b.node => "1", c.node => "1"}

    # a report, not an action: nobody was touched
    assert {call(a, Hotcode.Loader, :status, []).version,
            call(b, Hotcode.Loader, :status, []).version} ==
             {"2", "1"}

    # the cluster catches up: the report clears
    assert {:ok, _} = roll(a, v2(), [b, c])
    wait_until(fn -> not report(b).diverged? end)
    assert seen(c) == %{a.node => "2", b.node => "2", c.node => "2"}
  end

  test "a roll in progress is not a stall; the clock starts when it ends" do
    [a, b, c] = start([:a, :b, :c], env: env(after_ms: 600))
    wait_until(fn -> map_size(seen(b)) == 3 end)
    nodes = [a.node, b.node, c.node]

    :ok = call(a, Members, :rolling, [nodes, true])
    assert {:ok, _} = roll(a, v2(), [a])

    # longer than the grace, and still not diverged: a roll is running
    Process.sleep(1_500)
    assert %{rolling?: true, diverged?: false} = report(b)

    :ok = call(a, Members, :rolling, [nodes, false])
    wait_until(fn -> report(b).diverged? end)
    refute report(b).rolling?
  end

  test "a node that cannot be reached is reported and left alone" do
    [a, b, c] = start([:a, :b, :c], env: env())
    wait_until(fn -> map_size(seen(b)) == 3 end)

    for x <- [a, b], do: call(x, Node, :disconnect, [c.node])
    call(c, Node, :disconnect, [a.node])
    call(c, Node, :disconnect, [b.node])

    wait_until(fn -> c.node in report(a).down end)
    # two nodes on one release: nothing is diverged, and nothing is undone anywhere
    Process.sleep(1_200)
    refute report(a).diverged?
    assert call(c, Hotcode.Loader, :status, []).version == "1"
    assert Enum.find(members(a), &(&1.node == c.node)).status in [:down, :unreachable]
  end

  test "mode: :off keeps the table and says nothing" do
    [a, b, c] = start([:a, :b, :c], env: env(mode: :off, after_ms: 300))
    wait_until(fn -> map_size(seen(b)) == 3 end)
    assert {:ok, _} = roll(a, v2(), [a])

    Process.sleep(1_200)
    refute report(b).diverged?
    assert seen(b)[a.node] == "2"
    assert report(b).mode == :off
    _ = c
  end
end
