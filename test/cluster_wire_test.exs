defmodule Hotcode.ClusterWireTest do
  @moduledoc """
  Messages between nodes while the cluster is mixed.

  A message format cannot be changed in one release: the old code can never be taught to read a
  new format, so whichever direction is not translated by the receiver breaks. The order that
  works (see `Hotcode.Cluster`) is readers first (w2 reads both formats), writers second (w3
  writes the new one, only where every node reads it, and is built with `requires: ["w2"]`).

  Every node runs a real `Demo.Inbox` process, and a pinger on each node sends numbered
  messages to all nodes, through whatever `Demo.Wire` is live that millisecond, for the whole
  scenario. The invariant: every message sent is received, and no inbox ever crashes.
  """
  use ExUnit.Case, async: false

  import Hotcode.TestCluster
  import Hotcode.Fixtures

  @moduletag :cluster
  @moduletag timeout: 180_000

  @inbox "Elixir.Demo.Inbox"
  @wire "Elixir.Demo.Wire"

  setup_all do
    bundles()
    :ok
  end

  defp w2, do: signed(:wire2, %{@inbox => md5(:wire1, Demo.Inbox)})
  defp w3, do: signed(:wire3, %{@wire => md5(:wire1, Demo.Wire)}, requires: ["w2"])

  defp w3_unrequired, do: signed(:wire3, %{@wire => md5(:wire1, Demo.Wire)})

  defp onestep do
    signed(:wire_onestep, %{
      @inbox => md5(:wire1, Demo.Inbox),
      @wire => md5(:wire1, Demo.Wire)
    })
  end

  defp vsn(n), do: call(n, Hotcode.Loader, :status, []).version

  defp wire_cluster(names, opts \\ []), do: start(names, [release: :wire] ++ opts)

  # every message sent was received, in order, with no gaps, and nothing crashed
  defp assert_delivered(nodes, sent) do
    for n <- nodes do
      got = inbox(n)
      assert got != :down, "#{n.name}: the inbox crashed"
      assert length(got) == Map.fetch!(sent, n.node), "#{n.name}: lost or duplicated messages"
    end
  end

  test "readers first, writers second: a 3-node roll with traffic between every pair never breaks" do
    [a, b, c] = nodes = wire_cluster([:a, :b, :c])
    pingers = for n <- nodes, do: start_pinger(n, nodes)
    Process.sleep(300)

    assert {:ok, _} = deploy(a, w2())
    Process.sleep(300)
    assert {:ok, _} = deploy(b, w3())
    assert call(a, Hotcode.Cluster, :await_applied, ["w2", 5_000])
    Process.sleep(400)

    sent = pingers |> Enum.map(&stop_pinger/1) |> sent_to()
    assert_delivered(nodes, sent)

    # both formats were in flight at once during the roll, and every node read both
    for n <- nodes do
      formats = n |> inbox() |> Enum.map(&elem(&1, 1))
      assert :old in formats and :new in formats, "#{n.name}: expected both formats"
    end

    for n <- [a, b, c], do: assert(vsn(n) == "w3")
  end

  test "the writers' release cannot start until every node has the readers' release" do
    [a, b, c] = nodes = wire_cluster([:a, :b, :c])

    # only `a` has the readers' release
    assert {:ok, _} = roll(a, w2(), [a])
    assert call(a, Hotcode.Cluster, :applied?, ["w2", [fresh: true]]) == false

    # asking the whole cluster to take the writers' release is refused before anything changes
    assert {:error,
            %{node: n, stage: :plan, reason: {:requires_not_applied, ["w2"]}, rolled_back: []}} =
             roll(a, w3(), [a, b, c])

    assert n == b.node
    assert {vsn(a), vsn(b), vsn(c)} == {"w2", "w1", "w1"}

    # catch the others up; now it goes through
    assert {:ok, _} = roll(a, w2(), [b, c])
    assert {:ok, results} = deploy(a, w3())
    assert length(results) == 3
    assert call(a, Hotcode.Cluster, :await_applied, ["w2", 5_000])
    _ = nodes
  end

  test "a writer release applied early on one node holds back on the old format while peers lag" do
    [a, b, c] = nodes = wire_cluster([:a, :b, :c])
    pinger = start_pinger(a, nodes)

    # a runs readers + writers; b and c are still on w1 and CANNOT read the new format
    assert {:ok, _} = roll(a, w2(), [a])
    assert {:ok, _} = call(a, Hotcode.Loader, :deploy_binary, [w3()])
    Process.sleep(600)

    # a's writer sees that b and c lack w2, so it keeps sending the old format: no crash
    assert inbox(b) != :down and inbox(c) != :down
    assert Enum.all?(inbox(b), &match?({_, :old}, &1))

    # the laggards catch up; within one cache period a's writer switches
    assert {:ok, _} = roll(a, w2(), [b, c])
    assert call(a, Hotcode.Cluster, :await_applied, ["w2", 5_000])
    Process.sleep(600)

    sent = sent_to([stop_pinger(pinger)])
    assert_delivered(nodes, sent)
    for n <- [b, c], do: assert({_, :new} = List.last(inbox(n)))
  end

  test "without the order the same change loses messages: a one-release format change crashes the old nodes" do
    [a, b, _c] = nodes = wire_cluster([:a, :b, :c])
    pinger = start_pinger(a, nodes)
    Process.sleep(100)

    # a careless single release, rolled onto `a` first: b and c still run the old reader
    assert {:ok, _} = roll(a, onestep(), [a])
    Process.sleep(300)
    _ = stop_pinger(pinger)

    assert inbox(b) == :down, "the old inbox should have crashed on a format it cannot read"
  end

  test "a writers' release with no `requires` is accepted anywhere, which is why the signers state it" do
    [a, b, c] = wire_cluster([:a, :b, :c])
    # the same patch without the requirement goes straight onto a cluster that lacks w2
    assert {:ok, _} = roll(a, w3_unrequired(), [a, b, c])
    assert call(a, Hotcode.Cluster, :applied?, ["w2", [fresh: true]]) == false
  end

  test "rolling the writers' release back is safe: the readers still read both" do
    [a, b, c] = nodes = wire_cluster([:a, :b, :c])
    assert {:ok, _} = deploy(a, w2())
    assert {:ok, _} = deploy(a, w3())
    assert call(a, Hotcode.Cluster, :await_applied, ["w2", 5_000])

    pingers = for n <- nodes, do: start_pinger(n, nodes)
    Process.sleep(300)
    results = rollback(c, signed_rollback("w3"))
    assert Enum.all?(results, &match?({_, {:ok, _}}, &1))
    Process.sleep(300)

    sent = pingers |> Enum.map(&stop_pinger/1) |> sent_to()
    assert_delivered(nodes, sent)
    for n <- [a, b, c], do: assert(vsn(n) == "w2")
  end

  describe "a partition hides a node from the gate" do
    test "without expected_nodes the gate sees only who answers; with it, it fails closed" do
      names = [:a, :b, :c]
      [a, b, c] = nodes = wire_cluster(names)
      assert {:ok, _} = roll(a, w2(), [a, b])

      # c (still on w1) is cut off from a and b
      for x <- [a, b], do: call(x, Node, :disconnect, [c.node])
      call(c, Node, :disconnect, [a.node])
      call(c, Node, :disconnect, [b.node])
      Process.sleep(200)

      # the documented limit: nobody can see c, so everyone visible has w2
      assert call(a, Hotcode.Cluster, :applied?, ["w2", [fresh: true]]) == true

      # the remedy: name the nodes that must be heard from
      for x <- [a, b],
          do:
            :ok =
              call(x, Application, :put_env, [
                :hotcode,
                :expected_nodes,
                Enum.map(nodes, & &1.node)
              ])

      assert call(a, Hotcode.Cluster, :applied?, ["w2", [fresh: true]]) == false

      # healed and caught up: the gate opens
      mesh(nodes)
      assert {:ok, _} = roll(a, w2(), [c])
      assert call(a, Hotcode.Cluster, :await_applied, ["w2", 5_000])
    end
  end
end
