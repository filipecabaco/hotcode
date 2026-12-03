defmodule Hotcode.ClusterGapsTest do
  @moduledoc """
  Rolls and the gate under concurrency, on real `:peer` nodes: two operators, a slow node, many
  callers of the gate at once, and releases a node got by a new image rather than a hot patch.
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

  defp loader_queue(node) do
    pid = call(node, Process, :whereis, [Hotcode.Loader])
    {:message_queue_len, n} = call(node, Process, :info, [pid, :message_queue_len])
    n
  end

  describe "a failed roll undoes only its own patch" do
    test "another patch landed on top meanwhile: that node is reported, not popped" do
      [a, b] = start([:a, :b])

      x = v2()
      # signed later, so its replay counter is above x's
      Process.sleep(5)
      y = v3_on_v2()

      # while the roll of x waits on b's health check, y is deployed on a by another path
      :ok =
        call(b, Application, :put_env, [
          :hotcode,
          :health_check,
          {Hotcode.Fixtures, :deploy_elsewhere_then_fail, [a.node, y]}
        ])

      assert {:error, %{node: failed, stage: :health, reason: :unhealthy} = failure} =
               roll(a, x, [a, b])

      assert failed == b.node

      # a: x is under y; undoing "the top" would have removed y and left x live
      assert failure.needs_attention == [a.node]
      rolled = Map.new(failure.rolled_back)
      assert rolled[a.node] == {:error, {:not_top, "2", "3"}}
      assert {:ok, _} = rolled[b.node]

      assert vsn(a) == "3"
      assert call(a, Hotcode.Loader, :status, []).history == ["3", "2", "1"]
      assert vsn(b) == "1"
    end

    test "the target is the signed deploy, not only its name: another seq is refused" do
      [a] = start([:a])
      assert {:ok, _} = roll(a, v2(), [a])

      assert {:error, {:not_top, "2", "2"}} =
               call(a, Hotcode.Loader, :rollback, [[target_version: "2", target_seq: 1]])

      assert {:error, {:not_top, "9", "2"}} =
               call(a, Hotcode.Loader, :rollback, [[target_version: "9"]])

      assert vsn(a) == "2"
      assert {:ok, _} = call(a, Hotcode.Loader, :rollback, [[target_version: "2"]])
      assert vsn(a) == "1"
    end
  end

  describe "one roll at a time" do
    test "a second roll from another node while one runs is refused before it touches anything" do
      [a, b, c] = start([:a, :b, :c])
      # the first roll stays busy in a's health check
      :ok =
        call(a, Application, :put_env, [
          :hotcode,
          :health_check,
          {Hotcode.Fixtures, :health_after, [1_500, :ok]}
        ])

      first = Task.async(fn -> deploy(a, v2()) end)
      wait_until(fn -> vsn(a) == "2" end)

      other = signed(:v2_inner, %{@key => md5(:v1, @session)})

      assert {:error, %{stage: :plan, reason: :roll_in_progress, node: n, rolled_back: []}} =
               deploy(c, other)

      assert n == c.node
      # also from the first roll's own coordinator
      assert {:error, %{reason: :roll_in_progress}} = deploy(a, other)

      assert {:ok, results} = Task.await(first, 60_000)
      assert length(results) == 3
      for x <- [a, b, c], do: assert(vsn(x) == "2")

      # released when the roll returns: the next one goes through
      :ok = call(a, Application, :delete_env, [:hotcode, :health_check])
      assert {:ok, _} = deploy(c, v3_on_v2())
      for x <- [a, b, c], do: assert(vsn(x) == "3")
    end
  end

  describe "the gate under load" do
    test "concurrent callers share one refresh instead of piling up on a slow node" do
      [a, b, _c] = start([:a, :b, :c])
      assert {:ok, _} = deploy(a, v2())
      assert call(a, Hotcode.Cluster, :await_applied, ["2", 5_000])

      # b is reachable but its loader does not answer: every probe of it waits out its timeout
      :ok = call(b, :sys, :suspend, [Hotcode.Loader])

      try do
        # the slow node is still a target and still a node the gate must hear from
        assert b.node in call(a, Hotcode.Rollout, :nodes, [[]])
        # past the cached `true` (cluster_cache_ms: 50): an expired true is never served
        Process.sleep(100)

        {answers, _ms} = call(a, Hotcode.Fixtures, :concurrent_applied, ["2", 50])
        assert Enum.all?(answers, &(&1 == false)), "a node that is too slow is not applied"

        # one status request reached b for 50 callers (each caller probing would queue 50)
        assert loader_queue(b) <= 1

        # the answer (false) expired: callers get it at once while ONE refresh runs behind them
        Process.sleep(100)
        {answers, ms} = call(a, Hotcode.Fixtures, :concurrent_applied, ["2", 50])
        assert Enum.all?(answers, &(&1 == false))
        assert ms < 1_000, "callers waited #{ms} ms for a refresh"
        assert loader_queue(b) <= 2
      after
        call(b, :sys, :resume, [Hotcode.Loader])
      end

      assert call(a, Hotcode.Cluster, :await_applied, ["2", 10_000])
    end

    test "only a newer probe's answer is stored" do
      # on the test VM's own cache table
      version = "order-#{System.unique_integer([:positive])}"
      t = System.monotonic_time(:millisecond)

      :ok = Hotcode.Cluster.store(version, false, t)
      # an older probe that finished later must not overwrite the newer false
      :ok = Hotcode.Cluster.store(version, true, t - 500)
      assert [{^version, false, _, ^t}] = :ets.lookup(Hotcode.Cluster, version)

      :ok = Hotcode.Cluster.store(version, true, t + 1)
      assert [{^version, true, _, _}] = :ets.lookup(Hotcode.Cluster, version)
    end
  end

  describe "a node that is reachable but slow" do
    test "its loader is stuck: the roll fails at plan on it and changes nothing" do
      [a, b, c] = start([:a, :b, :c])
      :ok = call(a, Application, :put_env, [:hotcode, :node_timeout, 1_000])
      :ok = call(c, :sys, :suspend, [Hotcode.Loader])

      try do
        assert {:error, %{node: n, stage: :plan, reason: {:erpc, :timeout}, rolled_back: []}} =
                 deploy(a, v2())

        assert n == c.node
        assert call(a, Hotcode.Cluster, :applied?, ["1", [fresh: true]]) == false
      after
        call(c, :sys, :resume, [Hotcode.Loader])
      end

      for x <- [a, b, c], do: assert(vsn(x) == "1")
      assert call(a, Hotcode.Cluster, :await_applied, ["1", 5_000])
    end

    test "the whole node is frozen: it stays a target and closes the gate" do
      [a, b] = start([:a, :b])
      assert call(a, Hotcode.Cluster, :applied?, ["1", [fresh: true]])

      os_pid = call(b, System, :pid, [])
      {_, 0} = System.cmd("kill", ["-STOP", os_pid])

      try do
        # the target probe does not answer: b is kept, not dropped as a tooling node
        assert b.node in call(a, Hotcode.Rollout, :nodes, [[]])
        assert call(a, Hotcode.Cluster, :applied?, ["1", [fresh: true]]) == false
      after
        System.cmd("kill", ["-CONT", os_pid])
      end

      assert call(a, Hotcode.Cluster, :await_applied, ["1", 10_000])
    end
  end

  describe "releases the image already contains" do
    test "config :hotcode, releases counts as live for requires and the gate, per node" do
      [a, b] = start([:a, :b], env: %{a: [releases: ["r0"]]})

      assert status(a)[a.node].releases == ["r0"]
      assert status(a)[b.node].releases == []
      refute call(a, Hotcode.Cluster, :applied?, ["r0", [fresh: true]])

      needs_r0 = signed(:v2, %{@key => md5(:v1, @session)}, requires: ["r0"])

      assert {:error,
              %{node: n, stage: :plan, reason: {:requires_not_applied, ["r0"]}, rolled_back: []}} =
               roll(a, needs_r0, [a, b])

      assert n == b.node

      # b's image is rebuilt with r0 folded in, and says so
      :ok = call(b, Application, :put_env, [:hotcode, :releases, ["r0"]])
      assert call(a, Hotcode.Cluster, :applied?, ["r0", [fresh: true]])
      assert {:ok, _} = roll(a, needs_r0, [a, b])
      for x <- [a, b], do: assert(vsn(x) == "2")
    end
  end

  defp wait_until(fun, tries \\ 100) do
    cond do
      fun.() -> :ok
      tries == 0 -> flunk("condition not reached in time")
      true -> Process.sleep(50) && wait_until(fun, tries - 1)
    end
  end
end
