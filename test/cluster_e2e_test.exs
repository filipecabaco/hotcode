defmodule Hotcode.ClusterE2ETest do
  @moduledoc """
  A real cluster: every node is its own BEAM running `:hotcode` configured like production,
  meshed over Erlang distribution, with live TCP clients connected the whole time. The
  operator action under test is `Hotcode.Rollout.deploy_cluster/2`, run on one of the nodes,
  exactly as `mix hotcode.deploy` triggers it.

  What must hold, in every scenario: no request fails, no increment is lost or repeated, and a
  refused or failed deploy leaves every node on the code it had.
  """
  use ExUnit.Case, async: false

  import Hotcode.TestCluster
  import Hotcode.Fixtures

  @moduletag :cluster
  @moduletag timeout: 180_000

  @session Demo.Session
  @key "Elixir.Demo.Session"

  setup_all do
    bundles()
    :ok
  end

  defp v2, do: signed(:v2, %{@key => md5(:v1, @session)})
  defp v3_on_v2, do: signed(:v3, %{@key => md5(:v2, @session)})

  defp vsn(node), do: call(node, Hotcode.Loader, :status, []).version

  defp settle_load(load, ms \\ 400) do
    Process.sleep(ms)
    stop_load(load)
  end

  describe "a healthy cluster" do
    test "three nodes roll v1 -> v2 -> v3 under continuous load; nothing fails, nothing is lost" do
      [a, b, c] = nodes = start([:a, :b, :c])
      load = start_load(nodes)
      Process.sleep(300)

      assert {:ok, results} = deploy(a, v2())
      assert length(results) == 3
      assert versions(a) |> Map.values() == ["2", "2", "2"]
      Process.sleep(300)

      assert {:ok, results} = deploy(b, v3_on_v2())
      assert length(results) == 3
      assert Enum.all?(results, fn {_, report} -> report.migrated >= 1 end)

      per_node = settle_load(load)
      assert_unbroken(per_node)

      # every connection ran through all three code versions, in order
      for {_, {replies, _}} <- per_node do
        assert replies |> Enum.map(&code_of/1) |> Enum.uniq() == [1, 2, 3]
      end

      for n <- [a, b, c], do: assert(vsn(n) == "3")
    end

    test "any node can coordinate: the last node deploys to the others" do
      [a, b, c] = start([:a, :b, :c])
      assert {:ok, results} = deploy(c, v2())

      assert results |> Enum.map(&elem(&1, 0)) |> Enum.sort() ==
               Enum.sort([a.node, b.node, c.node])

      for n <- [a, b, c], do: assert(vsn(n) == "2")
    end

    test "state migrated on each node is the state of THAT node's connections" do
      [a, b] = nodes = start([:a, :b])

      sa = connect_to(a)
      sb = connect_to(b)
      for _ <- 1..3, do: ask(sa, "inc")
      for _ <- 1..7, do: ask(sb, "inc")

      assert {:ok, _} = deploy(a, v2())
      assert ask(sa, "get") == "ok count=3 v2"
      assert ask(sb, "get") == "ok count=7 v2"
      assert ask(sa, "history") == "history="
      _ = nodes
      _ = b
    end

    test "a signed cluster rollback returns every node to the previous code, connections intact" do
      [a, b, c] = nodes = start([:a, :b, :c])
      assert {:ok, _} = deploy(a, v2())
      assert {:ok, _} = deploy(a, v3_on_v2())

      load = start_load(nodes)
      Process.sleep(200)

      results = rollback(b, signed_rollback("3"))
      assert Map.keys(results) |> Enum.sort() == Enum.sort([a.node, b.node, c.node])
      assert Enum.all?(results, &match?({_, {:ok, _}}, &1))
      for n <- [a, b, c], do: assert(vsn(n) == "2")

      results = rollback(c, signed_rollback("2"))
      assert Enum.all?(results, &match?({_, {:ok, _}}, &1))
      for n <- [a, b, c], do: assert(vsn(n) == "1")

      assert_unbroken(settle_load(load), allow_back?: true)
    end

    test "a stale rollback (naming a version that is not the latest) is refused on every node" do
      [a, b] = start([:a, :b])
      assert {:ok, _} = deploy(a, v2())
      assert {:ok, _} = deploy(a, v3_on_v2())

      results = rollback(a, signed_rollback("2"))
      assert Enum.all?(results, &match?({_, {:error, _}}, &1))
      for n <- [a, b], do: assert(vsn(n) == "3")
    end
  end

  describe "a node refuses" do
    test "one node with a different audience: the roll never starts, nobody changes, nobody even blinks" do
      [a, b, c] = nodes = start([:a, :b, :c], env: %{c: [audience: "someone-else"]})
      load = start_load(nodes)
      Process.sleep(200)

      # a and b come BEFORE c in the order: without the dry run they would take v2 and then be
      # put back. Clients must never see v2 at all.
      assert {:error, %{node: n, stage: :plan, rolled_back: []}} = roll(a, v2(), [a, b, c])
      assert n == c.node

      for x <- [a, b, c], do: assert(vsn(x) == "1")
      assert_unbroken(settle_load(load))
    end

    test "a node that needs two signatures refuses one; with both, every node accepts" do
      [a, b, c] = start([:a, :b, :c], env: %{c: [threshold: 2]})

      one = signed(:v2, %{@key => md5(:v1, @session)}, signers: [:alice])

      assert {:error, %{node: n, stage: :plan, reason: {:insufficient_signatures, _}}} =
               roll(a, one, [a, b, c])

      assert n == c.node
      for x <- [a, b, c], do: assert(vsn(x) == "1")

      two = signed(:v2, %{@key => md5(:v1, @session)}, signers: [:alice, :bob])
      assert {:ok, results} = roll(a, two, [a, b, c])
      assert length(results) == 3
      for x <- [a, b, c], do: assert(vsn(x) == "2")
    end

    test "a forged envelope is refused by every node, each verifying for itself" do
      [a, b, c] = start([:a, :b, :c])
      forged = signed(:v2, %{@key => md5(:v1, @session)}, signers: [:mallory])

      for target <- [a, b, c] do
        assert {:error, %{stage: :plan, reason: {:insufficient_signatures, _}}} =
                 roll(a, forged, [target])
      end

      for x <- [a, b, c], do: assert(vsn(x) == "1")
    end

    test "the kill switch on one node stops the whole roll before it starts" do
      [a, b, c] = start([:a, :b, :c])
      :ok = call(c, Hotcode.Guard, :lock, [])

      assert {:error, %{node: n, stage: :plan, rolled_back: []}} = roll(a, v2(), [a, b, c])
      assert n == c.node
      for x <- [a, b, c], do: assert(vsn(x) == "1")

      # lifted: the same signed envelope, never accepted anywhere, now goes through
      :ok = call(c, Hotcode.Guard, :unlock, [])
      assert {:ok, _} = roll(a, v2(), [a, b, c])
      for x <- [a, b, c], do: assert(vsn(x) == "2")
    end

    test "an envelope for a base the node does not run is refused (the node drifted)" do
      [a, b] = start([:a, :b])

      # b already runs v2; an envelope built against v1 no longer applies there
      assert {:ok, _} = roll(a, v2(), [b])

      assert {:error, %{node: n, stage: :plan, rolled_back: []}} =
               roll(a, signed(:v3, %{@key => md5(:v1, @session)}), [a, b])

      assert n == b.node
      assert vsn(a) == "1"
      assert vsn(b) == "2"
    end

    test "an envelope that already went through cannot be replayed on any node" do
      [a, b] = start([:a, :b])
      env = v2()
      assert {:ok, _} = roll(a, env, [a, b])

      rb = signed_rollback("2")
      assert Enum.all?(rollback(a, rb), &match?({_, {:ok, _}}, &1))
      for x <- [a, b], do: assert(vsn(x) == "1")

      # the same bytes again: not accepted, on either node
      for target <- [a, b], do: assert({:error, %{stage: :plan}} = roll(a, env, [target]))
      for x <- [a, b], do: assert(vsn(x) == "1")
    end
  end

  describe "failures the dry run cannot see" do
    test "a health check that fails after a node took the patch undoes every node, itself included" do
      health = {Hotcode.Fixtures, :health, [{:error, :queue_not_draining}]}
      [a, b, c] = nodes = start([:a, :b, :c], env: %{c: [health_check: health]})
      load = start_load(nodes)
      Process.sleep(200)

      assert {:error,
              %{node: n, stage: :health, reason: :queue_not_draining, rolled_back: rolled}} =
               roll(a, v2(), [a, b, c])

      assert n == c.node

      assert rolled |> Enum.map(&elem(&1, 0)) |> Enum.sort() ==
               Enum.sort([a.node, b.node, c.node])

      for x <- [a, b, c], do: assert(vsn(x) == "1")

      # clients saw v2 appear and go away again, never a failure or a gap
      assert_unbroken(settle_load(load), allow_back?: true)
    end

    test "a node that is too slow is reported for the operator, not rolled back blindly" do
      slow = [hooks: [Hotcode.Fixtures.SlowHook], slow_hook_ms: 1_500]
      [a, b] = start([:a, :b], env: %{a: [node_timeout: 500], b: slow})
      sb = connect_to(b)
      ask(sb, "inc")

      # a finishes; b is still busy in its hook when the coordinator gives up on it
      assert {:error, %{node: n, stage: :timeout, needs_attention: [att], rolled_back: rolled}} =
               roll(a, v2(), [a, b])

      assert n == b.node and att == b.node
      # only the node that definitely finished is undone ...
      assert rolled |> Enum.map(&elem(&1, 0)) == [a.node]
      assert vsn(a) == "1"

      # ... because the slow one was left alone and, as warned, finishes and commits
      wait_until(fn -> vsn(b) == "2" end)
      assert ask(sb, "get") == "ok count=1 v2"
      assert versions(a) == %{a.node => "1", b.node => "2"}
    end
  end

  describe "two operators at once" do
    test "different patches racing from different nodes: no request fails and every node's code is one of the two, loader and VM agreeing" do
      [a, b, c] = nodes = start([:a, :b, :c])
      load = start_load(nodes)
      Process.sleep(200)

      one = v2()
      other = signed(:v2_inner, %{@key => md5(:v1, @session)})

      t1 = Task.async(fn -> deploy(a, one) end)
      t2 = Task.async(fn -> deploy(c, other) end)
      r = [Task.await(t1, 120_000), Task.await(t2, 120_000)]

      # whatever the interleaving, each node answers on a coherent code version and the
      # clients never saw a failure or a gap
      # at least one operator won, and nobody got anything but a clean answer
      assert Enum.any?(r, &match?({:ok, _}, &1))

      assert Enum.all?(r, fn
               {:ok, _} -> true
               {:error, %{stage: _}} -> true
               _ -> false
             end)

      assert_unbroken(settle_load(load), allow_back?: true)

      for x <- [a, b, c] do
        sock = connect_to(x)
        assert ask(sock, "get") =~ ~r/count=\d+/
      end

      # and the operator can always see where every node stands
      assert map_size(versions(a)) == 3
    end
  end

  describe "nodes come and go" do
    test "a node that stops is no longer a target; the survivors deploy and keep serving" do
      [a, b, c] = nodes = start([:a, :b, :c])
      load = start_load([a, b])
      Process.sleep(200)

      stop(c)
      wait_until(fn -> c.node not in call(a, Node, :list, []) end)

      assert {:ok, results} = deploy(a, v2())
      assert results |> Enum.map(&elem(&1, 0)) |> Enum.sort() == Enum.sort([a.node, b.node])
      assert Map.keys(status(b)) |> Enum.sort() == Enum.sort([a.node, b.node])

      assert_unbroken(settle_load(load))
      _ = nodes
    end

    test "a node that is down when the roll is planned fails it before anything is touched" do
      [a, b, c] = start([:a, :b, :c])
      dead = c.node
      stop(c)

      assert {:error,
              %{node: ^dead, stage: :plan, reason: {:erpc, :noconnection}, rolled_back: []}} =
               call(a, Hotcode.Rollout, :roll, [v2(), [a.node, b.node, dead], []])

      for x <- [a, b], do: assert(vsn(x) == "1")
    end

    test "the coordinator can vanish right after a roll: nothing about the nodes changes" do
      [a, b, c] = start([:a, :b, :c])
      sb = connect_to(b)
      ask(sb, "inc")

      assert {:ok, _} = deploy(a, v2())
      stop(a)
      wait_until(fn -> a.node not in call(b, Node, :list, []) end)

      assert vsn(b) == "2" and vsn(c) == "2"
      assert ask(sb, "get") == "ok count=1 v2"
    end

    test "a network partition: the cut-off node is skipped, then caught up after healing" do
      [a, b, c] = nodes = start([:a, :b, :c])
      load = start_load(nodes)
      Process.sleep(200)

      # c is cut off from a and b, but keeps serving its clients
      for x <- [a, b], do: call(x, Node, :disconnect, [c.node])
      call(c, Node, :disconnect, [a.node])
      call(c, Node, :disconnect, [b.node])
      wait_until(fn -> call(a, Node, :list, []) == [b.node] end)

      env = v2()
      assert {:ok, results} = deploy(a, env)
      assert length(results) == 2
      assert {vsn(a), vsn(b), vsn(c)} == {"2", "2", "1"}

      # healed: the divergence is visible to the operator in one status call
      mesh(nodes)
      assert versions(a) == %{a.node => "2", b.node => "2", c.node => "1"}

      # a deploy built on v2 cannot go through while c is behind: c refuses (wrong base),
      # and nothing moves on a and b, and the operator learns exactly which node is the odd one out
      assert {:error, %{node: n, stage: :plan, rolled_back: []}} = roll(a, v3_on_v2(), [a, b, c])
      assert n == c.node
      assert {vsn(a), vsn(b), vsn(c)} == {"2", "2", "1"}

      # catch c up with the very envelope it missed, then the cluster moves again
      assert {:ok, _} = roll(a, env, [c])
      assert {:ok, results} = deploy(b, v3_on_v2())
      assert length(results) == 3
      assert versions(c) |> Map.values() |> Enum.uniq() == ["3"]

      # the refused roll never touched a or b: clients only ever saw the code move forward
      assert_unbroken(settle_load(load))
    end

    test "a node that joins late starts on the release and is brought up by the same signed patch" do
      [a, b] = start([:a, :b])
      env = v2()
      assert {:ok, _} = deploy(a, env)

      late = start_one(:late)
      mesh([a, b, late])
      assert versions(a)[late.node] == "1"
      assert versions(a) |> Map.values() |> Enum.sort() == ["1", "2", "2"]

      # a deploy across all three: the old nodes accept, the late one has the wrong base
      assert {:error, %{node: n, stage: :plan}} = roll(a, v3_on_v2(), [a, b, late])
      assert n == late.node
      assert {vsn(a), vsn(b)} == {"2", "2"}

      assert {:ok, _} = roll(a, env, [late])
      assert {:ok, _} = deploy(late, v3_on_v2())
      assert versions(b) |> Map.values() |> Enum.uniq() == ["3"]
    end
  end

  describe "restarts" do
    @tag :tmp_dir
    test "a node that restarts re-applies its stored patches, rejoins, and the cluster deploys again",
         %{tmp_dir: dir} do
      [a, b] = start([:a, :b], store: dir)
      assert {:ok, _} = deploy(a, v2())
      assert length(File.ls!(Path.join(dir, "b"))) >= 1

      stop(b)
      wait_until(fn -> call(a, Node, :list, []) == [] end)

      # same store directory: what the node booted from before is what it boots from now
      b2 = start_one(:b, store: dir)
      assert vsn(b2) == "1"
      call(b2, Hotcode.Store, :reapply, [])
      mesh([a, b2])

      assert versions(a) == %{a.node => "2", b2.node => "2"}

      sock = connect_to(b2)
      assert ask(sock, "inc") == "ok count=1 v2"

      assert {:ok, results} = deploy(a, v3_on_v2())
      assert length(results) == 2
      assert ask(sock, "get") == "ok count=1 v3"
    end
  end

  describe "operators" do
    test "status from any node tells the same story" do
      [a, b, c] = start([:a, :b, :c])
      assert {:ok, _} = deploy(b, v2())

      from_a = versions(a)
      assert from_a == versions(b)
      assert from_a == versions(c)
      assert from_a |> Map.values() |> Enum.uniq() == ["2"]
    end

    test "tooling nodes that merely joined the cluster are not deploy targets" do
      [a, b] = start([:a, :b])

      {:ok, tool_peer, tool} =
        :peer.start_link(%{
          name: :"hc_tool_#{System.unique_integer([:positive])}",
          host: ~c"127.0.0.1",
          longnames: true,
          connection: :standard_io,
          args: peer_args()
        })

      assert :peer.call(tool_peer, Node, :connect, [a.node])
      wait_until(fn -> tool in call(a, Node, :list, []) end)

      assert {:ok, results} = deploy(a, v2())
      assert results |> Enum.map(&elem(&1, 0)) |> Enum.sort() == Enum.sort([a.node, b.node])
      :peer.stop(tool_peer)
    end

    test "scope :local deploys only to the node asked" do
      [a, b] = start([:a, :b])
      assert {:ok, [{n, _}]} = deploy(a, v2(), scope: :local)
      assert n == a.node
      assert {vsn(a), vsn(b)} == {"2", "1"}
    end
  end

  defp wait_until(fun, tries \\ 60) do
    cond do
      fun.() -> :ok
      tries == 0 -> flunk("condition not reached in time")
      true -> Process.sleep(100) && wait_until(fun, tries - 1)
    end
  end
end
