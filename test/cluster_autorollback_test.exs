defmodule Hotcode.ClusterAutoRollbackTest do
  @moduledoc """
  `convergence: [mode: :auto]`: the deadman. A release whose SIGNED statement carries
  `auto_rollback` is undone on every node that has it when a reachable node could not catch up
  with it in time, decided by exactly one coordinator holding the roll lock, with a majority of
  the cluster visible. Every rail has its own test: no policy, a minority, only unreachable
  laggards, a roll's lock, the other modes, a release another one requires, a partition, never
  twice, and a failure that is alerted and not retried.
  """
  use ExUnit.Case, async: false

  import Hotcode.TestCluster
  import Hotcode.Fixtures

  alias Hotcode.Cluster.Members

  @moduletag :cluster
  @moduletag :tmp_dir
  @moduletag timeout: 180_000

  @key "Elixir.Demo.Session"
  # the signed deadline: from when the head was applied on the coordinator
  @after_ms 2_000

  setup_all do
    bundles()
    :ok
  end

  defp v2(opts \\ []), do: signed(:v2, %{@key => md5(:v1, Demo.Session)}, opts)
  defp v3(opts), do: signed(:v3, %{@key => md5(:v2, Demo.Session)}, opts)
  defp policy(ms \\ @after_ms), do: [auto_rollback: [after_ms: ms]]

  defp conf(opts),
    do:
      [mode: :auto, after_ms: 600, interval_ms: 150, attempts: 2, backoff_ms: 200]
      |> Keyword.merge(opts)

  # every node gets the same convergence settings, plus its own extra env
  defp env(names, opts, extra) do
    for n <- names, into: %{}, do: {n, [convergence: conf(opts)] ++ Map.get(extra, n, [])}
  end

  # `lagging` cannot take a patch signed by alice alone: it needs two signatures
  defp cluster(names, dir, opts) do
    lagging = Keyword.get(opts, :lagging, [])
    extra = Map.new(lagging, &{&1, [threshold: 2]})
    extra = Map.merge(extra, Keyword.get(opts, :extra, %{}), fn _, a, b -> a ++ b end)
    nodes = start(names, store: dir, env: env(names, Keyword.get(opts, :conf, []), extra))
    meshed(nodes)
    nodes
  end

  defp vsn(node), do: call(node, Hotcode.Loader, :status, []).version
  defp head(node), do: call(node, Hotcode.Loader, :status, []).head
  defp report(node), do: call(node, Members, :report, [])

  defp seen(node),
    do: for(m <- call(node, Members, :members, []), into: %{}, do: {m.node, m.version})

  defp audit(dir, node) do
    case File.read(Path.join([dir, "#{node.name}", "audit.log"])) do
      {:ok, text} -> text |> String.split("\n", trim: true) |> Enum.map(&Hotcode.JSON.decode!/1)
      _ -> []
    end
  end

  defp events(dir, node, event), do: Enum.filter(audit(dir, node), &(&1["event"] == event))

  # any trace of the deadman acting, or trying to, on any of these nodes
  defp auto_events(dir, nodes),
    do:
      Enum.flat_map(nodes, fn n ->
        events(dir, n, "cluster_auto_rollback") ++ events(dir, n, "cluster_auto_rollback_failed")
      end)

  defp wait_until(fun, tries \\ 150) do
    cond do
      fun.() -> :ok
      tries == 0 -> flunk("condition not reached in time")
      true -> Process.sleep(100) && wait_until(fun, tries - 1)
    end
  end

  defp meshed(nodes),
    do: wait_until(fn -> Enum.all?(nodes, &(seen(hd(nodes))[&1.node] != nil)) end)

  defp failed?(node), do: report(node).converge.state == :failed

  defp cut(xs, ys) do
    for x <- xs, y <- ys do
      call(x, Node, :disconnect, [y.node])
      call(y, Node, :disconnect, [x.node])
    end

    :ok
  end

  describe "the headline: a node that is reachable but cannot take the patch" do
    test "after the signed deadline the head release is undone on every node that has it", %{
      tmp_dir: dir
    } do
      [a, b, c] = nodes = cluster([:a, :b, :c], dir, lagging: [:c])
      load = start_load(nodes)

      # c is not a target: it needs two signatures, and this patch has one
      assert {:ok, _} = roll(a, v2(policy()), [a, b])

      # B. every node that applied it keeps the signed policy, the seq and when it applied it
      for n <- [a, b] do
        assert %{
                 version: "2",
                 seq: seq,
                 auto_rollback: %{after_ms: @after_ms, attempts: nil},
                 applied_at: at,
                 applied_at_wall: wall
               } = head(n)

        assert is_integer(seq) and is_integer(at)
        assert abs(wall - System.os_time(:millisecond)) < 60_000
      end

      # c tries to catch up, and cannot
      wait_until(fn -> failed?(c) end)

      assert %{last_error: {:insufficient_signatures, %{valid: 1, required: 2}}} =
               report(c).converge

      # C. the deadman: one coordinator (a, the lowest name with the head) undoes "2" on a and b
      wait_until(fn -> vsn(a) == "1" and vsn(b) == "1" end)
      assert vsn(c) == "1"

      wait_until(fn -> events(dir, a, "cluster_auto_rollback") != [] end)
      assert [ev] = events(dir, a, "cluster_auto_rollback")
      assert ev["version"] == "2"
      assert ev["coordinator"] == to_string(a.node)
      assert Enum.sort(ev["nodes"]) == Enum.sort([to_string(a.node), to_string(b.node)])
      assert ev["laggards"] == [to_string(c.node)]
      assert ev["why"] =~ "after_ms: #{@after_ms}"

      # only the coordinator acted; every node reports it
      assert events(dir, b, "cluster_auto_rollback") == []
      assert events(dir, c, "cluster_auto_rollback") == []

      for n <- nodes do
        wait_until(fn -> report(n).converge.state == :rolled_back end)
        assert %{version: "2", result: :ok, coordinator: coord} = report(n).converge.auto_rollback
        assert coord == a.node
      end

      # each undo went through that node's own loader, marked as the deadman's
      for n <- [a, b] do
        assert [%{"version" => "2", "via" => "auto_rollback"}] = events(dir, n, "rolled_back")
      end

      # the cluster is on one release again, and the clients never noticed
      wait_until(fn -> seen(a) |> Map.values() |> Enum.uniq() == ["1"] end)
      Process.sleep(500)
      assert_unbroken(stop_load(load), allow_back?: true)
    end
  end

  describe "a restart" do
    # A node BOOTED (not a running node asked to replay): the release's v1 beams are on its code
    # path, its env is set before :hotcode starts, and the application replays the store itself.
    defp boot(dir) do
      {:ok, peer, node} =
        :peer.start_link(%{
          name: :"hc_boot_#{System.unique_integer([:positive])}",
          host: ~c"127.0.0.1",
          longnames: true,
          connection: :standard_io,
          args: peer_args() ++ [~c"-pa", String.to_charlist(dir(:v1))]
        })

      n = %{name: :boot, node: node, peer: peer}
      :ok = call(n, Application, :load, [:hotcode])

      env = [
        trusted_keys: [%{name: "alice", public: pub(:alice)}],
        audience: "test",
        allowed_prefixes: ["Demo"],
        unsafe_allow_unsigned: false,
        store_dir: Path.join(dir, "boot"),
        convergence: conf(after_ms: 600_000)
      ]

      for {k, v} <- env, do: :ok = call(n, Application, :put_env, [:hotcode, k, v])
      {:ok, _} = call(n, Application, :ensure_all_started, [:hotcode])
      n
    end

    test "a stored patch with a policy comes back at boot with the policy on its stack entry", %{
      tmp_dir: dir
    } do
      n = boot(dir)
      assert {:ok, _} = call(n, Hotcode.Loader, :deploy_binary, [v2(policy(600_000))])
      before = head(n)
      assert %{version: "2", auto_rollback: %{after_ms: 600_000, attempts: nil}} = before
      stop(n)

      # the same store directory, a fresh VM: the application replays the patch while it starts
      n = boot(dir)

      assert %{version: "2", seq: seq, auto_rollback: %{after_ms: 600_000, attempts: nil}} =
               head(n)

      assert seq == before.seq
      assert call(n, Demo.Session, :module_info, [:attributes])[:vsn] == [2]

      # the policy is the one that authorizes the deadman's undo, after the restart too
      assert {:ok, _} = call(n, Hotcode.Loader, :auto_rollback, ["2", seq])
      assert call(n, Demo.Session, :module_info, [:attributes])[:vsn] == [1]
      stop(n)
    end
  end

  describe "rails" do
    test "never without the policy in the signed statement", %{tmp_dir: dir} do
      [a, b, c] = cluster([:a, :b, :c], dir, lagging: [:c])

      assert {:ok, _} = roll(a, v2(), [a, b])
      assert head(a).auto_rollback == nil

      wait_until(fn -> failed?(c) end)
      Process.sleep(@after_ms + 1_500)

      assert {vsn(a), vsn(b), vsn(c)} == {"2", "2", "1"}
      assert auto_events(dir, [a, b, c]) == []

      # and the loader path refuses it on its own, whoever asks
      seq = head(a).seq

      assert {:error, :no_auto_rollback_policy} =
               call(a, Hotcode.Loader, :auto_rollback, ["2", seq])

      assert vsn(a) == "2"
    end

    test "never with half or less of the cluster visible", %{tmp_dir: dir} do
      # three nodes the cluster expects and cannot reach: 3 of 6 visible is not a majority
      ghosts = for i <- 1..3, do: :"hc_ghost#{i}@127.0.0.1"
      extra = Map.new([:a, :b, :c], &{&1, [expected_nodes: ghosts]})
      [a, b, c] = cluster([:a, :b, :c], dir, lagging: [:c], extra: extra)

      assert {:ok, _} = roll(a, v2(policy()), [a, b])
      wait_until(fn -> Enum.all?(ghosts, &(&1 in report(a).down)) end)
      wait_until(fn -> failed?(c) end)
      Process.sleep(@after_ms + 1_500)

      assert %{state: :behind, up: 3, known: 6} = call(a, Members, :lineage, [])
      assert {vsn(a), vsn(b), vsn(c)} == {"2", "2", "1"}
      assert auto_events(dir, [a, b, c]) == []
    end

    test "never when the only node behind cannot be reached", %{tmp_dir: dir} do
      [a, b, c] = cluster([:a, :b, :c], dir, lagging: [:c])

      assert {:ok, _} = roll(a, v2(policy()), [a, b])
      cut([a, b], [c])
      wait_until(fn -> c.node in report(a).down and c.node in report(b).down end)
      Process.sleep(@after_ms + 1_500)

      # a and b see one release among the reachable nodes: nothing lags that they can see
      assert %{state: :converged, up: 2, known: 3} = call(a, Members, :lineage, [])
      assert {vsn(a), vsn(b), vsn(c)} == {"2", "2", "1"}
      assert auto_events(dir, [a, b, c]) == []
    end

    test "never while a node that has the head cannot be reached (it could not be undone)", %{
      tmp_dir: dir
    } do
      [a, b, c, d] = cluster([:a, :b, :c, :d], dir, lagging: [:c])

      assert {:ok, _} = roll(a, v2(policy()), [a, b, d])
      # d runs "2" and drops out: a, b and c are a majority, c is behind and stuck
      cut([a, b, c], [d])
      wait_until(fn -> d.node in report(a).down end)
      wait_until(fn -> failed?(c) end)
      Process.sleep(@after_ms + 1_500)

      assert %{state: :behind, up: 3, known: 4} = call(a, Members, :lineage, [])
      assert {vsn(a), vsn(b), vsn(c), vsn(d)} == {"2", "2", "1", "2"}
      assert auto_events(dir, [a, b, c, d]) == []

      # d is back: every node that has "2" can be reached, and it is undone on all three
      mesh([a, b, c, d])
      wait_until(fn -> vsn(a) == "1" and vsn(b) == "1" and vsn(d) == "1" end)
      # the audit event is written just after the undo: wait for it rather than race it
      wait_until(fn -> auto_events(dir, [a, b, c, d]) != [] end)
      assert [_] = auto_events(dir, [a, b, c, d])
    end

    test "never while a roll holds the lock; it acts once the lock is free", %{tmp_dir: dir} do
      [a, b, c] = cluster([:a, :b, :c], dir, lagging: [:c])
      after_ms = 3_500

      assert {:ok, _} = roll(a, v2(policy(after_ms)), [a, b])
      # c gives up first (its pulls need the same lock), then a roll takes the lock and keeps it
      wait_until(fn -> failed?(c) end)
      holder = call(b, Hotcode.Fixtures, :hold_roll_lock, [[a.node, b.node, c.node]])

      Process.sleep(after_ms + 1_500)
      assert {vsn(a), vsn(b)} == {"2", "2"}
      assert auto_events(dir, [a, b, c]) == []

      # the same conditions, the lock released: so it was the lock that held it
      :ok = call(b, Hotcode.Fixtures, :release_roll_lock, [holder])
      wait_until(fn -> vsn(a) == "1" and vsn(b) == "1" end)
    end

    test "never in :converge mode (nor :report), and a node not in :auto refuses the undo", %{
      tmp_dir: dir
    } do
      [a, b, c] = cluster([:a, :b, :c], dir, lagging: [:c], conf: [mode: :converge])

      assert {:ok, _} = roll(a, v2(policy()), [a, b])
      wait_until(fn -> failed?(c) end)
      Process.sleep(@after_ms + 1_500)

      assert {vsn(a), vsn(b), vsn(c)} == {"2", "2", "1"}
      assert auto_events(dir, [a, b, c]) == []

      seq = head(b).seq

      assert {:error, :auto_rollback_disabled} =
               call(b, Hotcode.Loader, :auto_rollback, ["2", seq])

      # report mode: c does not even try to pull, so nothing is ever decided
      for n <- [a, b, c] do
        :ok = call(n, Application, :put_env, [:hotcode, :convergence, conf(mode: :report)])
      end

      Process.sleep(@after_ms)
      assert {vsn(a), vsn(b)} == {"2", "2"}
      assert auto_events(dir, [a, b, c]) == []
    end

    test "never a release that another applied release requires", %{tmp_dir: dir} do
      [a, b, c, d] = cluster([:a, :b, :c, :d], dir, lagging: [:c])

      assert {:ok, _} = roll(a, v2(policy(2_500)), [a, b, d])
      # d alone moves on to "3", which needs "2" live: undoing "2" would break it
      assert {:ok, _} =
               call(d, Hotcode.Loader, :deploy_binary, [v3(requires: ["2"])])

      seq = head(a).seq

      # on d itself, the loader refuses: a newer entry requires it
      assert {:error, {:required_by, ["3"]}} =
               call(d, Hotcode.Loader, :auto_rollback, ["2", seq])

      wait_until(fn -> seen(a)[d.node] == "3" end)

      # d is cut off: a, b and c are a majority, a and b on "2", c behind it and stuck
      cut([a, b, c], [d])
      wait_until(fn -> d.node in report(a).down end)
      wait_until(fn -> failed?(c) end)
      Process.sleep(2_500 + 1_500)

      assert %{state: :behind, head: "2", up: 3, known: 4} = call(a, Members, :lineage, [])
      assert {vsn(a), vsn(b), vsn(c), vsn(d)} == {"2", "2", "1", "3"}
      assert auto_events(dir, [a, b, c, d]) == []
    end

    test "a partition: each half sees half the cluster, and neither acts", %{tmp_dir: dir} do
      [a, b, c, d] = cluster([:a, :b, :c, :d], dir, lagging: [:b, :d])

      # each half has a node on "2" and a node that cannot take it
      assert {:ok, _} = roll(a, v2(policy(3_000)), [a, c])
      cut([a, b], [c, d])
      wait_until(fn -> c.node in report(a).down and a.node in report(c).down end)
      wait_until(fn -> failed?(b) and failed?(d) end)
      Process.sleep(3_000 + 1_500)

      for x <- [a, c],
          do: assert(%{state: :behind, up: 2, known: 4} = call(x, Members, :lineage, []))

      assert {vsn(a), vsn(b), vsn(c), vsn(d)} == {"2", "1", "2", "1"}
      assert auto_events(dir, [a, b, c, d]) == []

      # healed: a majority sees it again, and one coordinator undoes "2" on both
      mesh([a, b, c, d])
      wait_until(fn -> vsn(a) == "1" and vsn(c) == "1" end)
      # the audit event is written just after the undo: wait for it rather than race it
      wait_until(fn -> auto_events(dir, [a, b, c, d]) != [] end)
      assert [_] = auto_events(dir, [a, b, c, d])
    end

    test "never twice, and never further down the stack", %{tmp_dir: dir} do
      [a, b, c] = cluster([:a, :b, :c], dir, lagging: [:c])

      # two releases, both with a policy that acts once a laggard has made one failed attempt
      # (so c's failed pulls keep counting after the first undo); c can take neither
      p = [auto_rollback: [after_ms: @after_ms, attempts: 1]]
      assert {:ok, _} = roll(a, v2(p), [a, b])
      assert {:ok, _} = roll(a, v3(p), [a, b])
      seq3 = head(a).seq
      assert head(a).auto_rollback == %{after_ms: @after_ms, attempts: 1}

      wait_until(fn -> vsn(a) == "2" and vsn(b) == "2" end)
      wait_until(fn -> auto_events(dir, [a, b, c]) != [] end)
      assert [%{"version" => "3"}] = auto_events(dir, [a, b, c])

      # "2" is now the head, with its policy, long past its deadline, c still behind with its
      # failed attempt: still not undone, because an auto rollback disarms the deadman for every
      # release applied before it (it only ever takes back the release it was armed for)
      assert call(c, Members, :report, []).converge.attempts >= 1
      Process.sleep(@after_ms + 2_000)
      assert {vsn(a), vsn(b), vsn(c)} == {"2", "2", "1"}
      assert [%{"version" => "3"}] = auto_events(dir, [a, b, c])

      # the loader path is idempotent: a node already back is skipped
      assert {:ok, :not_applied} = call(a, Hotcode.Loader, :auto_rollback, ["3", seq3])
      assert {vsn(a), vsn(b)} == {"2", "2"}
    end

    test "a failed undo is alerted, and not retried", %{tmp_dir: dir} do
      [a, b, c] = cluster([:a, :b, :c], dir, lagging: [:c])

      assert {:ok, _} = roll(a, v2(policy()), [a, b])
      # b's operator pulled the kill switch: b refuses the undo
      :ok = call(b, Hotcode, :lock, [])

      wait_until(fn -> events(dir, a, "cluster_auto_rollback_failed") != [] end)
      assert [ev] = events(dir, a, "cluster_auto_rollback_failed")
      assert ev["failed"] == [to_string(b.node)]
      assert ev["results"] =~ ":locked"
      assert {vsn(a), vsn(b)} == {"1", "2"}

      for n <- [a, b, c] do
        wait_until(fn -> report(n).converge.state == :rollback_failed end)
      end

      # b is now the one node ahead, with the policy: it must not try again
      Process.sleep(@after_ms + 1_500)
      assert {vsn(a), vsn(b)} == {"1", "2"}
      assert [_] = auto_events(dir, [a, b, c])
    end
  end
end
