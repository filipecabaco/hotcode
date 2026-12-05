defmodule Hotcode.ClusterSpreadTest do
  @moduledoc """
  `convergence: [mode: :spread]` on real nodes (`:peer`, one BEAM each), with the table kept in a
  `:syn` scope (`members_backend: :syn`) and a `"region"` in each node's metadata, which the
  policy groups by: the operator deploys to the canaries only, they soak and promote themselves,
  and the other nodes pull the release from them, group by group, within the cap; a failing node halts it and the signed undo applies; a late node
  catches up; a partition heals and the spread continues; a node that forges its metadata cannot
  make anyone load what the signers did not sign for them. The 200-node behaviour is simulated in
  `spread_sim_test.exs`.
  """
  use ExUnit.Case, async: false

  import Hotcode.TestCluster
  import Hotcode.Fixtures

  @moduletag :cluster
  @moduletag :tmp_dir
  @moduletag timeout: 300_000

  @key "Elixir.Demo.Session"
  # soak 1 s (deadline 2 s), every sample healthy, a region of 3 upgrades one node at a time
  @policy [
    canary: 1,
    soak_ms: 1_000,
    success: 1.0,
    halt_failures: 2,
    max_unavailable_pct: 34,
    group_by: "region"
  ]

  setup_all do
    bundles()
    :ok
  end

  defp v2(opts), do: signed(:v2, %{@key => md5(:v1, Demo.Session)}, opts)

  defp spread_env(region, settle) do
    [
      convergence: [mode: :spread, after_ms: 600, interval_ms: 150, attempts: 2, backoff_ms: 200],
      members_backend: :syn,
      metadata: %{"region" => region},
      spread: [tick_ms: 100, sample_ms: 100, jitter_ms: 150, backoff_ms: 200, settle_ms: settle]
    ]
  end

  # spec: [{name, region, extra_env}]
  defp cluster(spec, dir, opts \\ []) do
    settle = Keyword.get(opts, :settle, 0)
    env = for {n, r, extra} <- spec, into: %{}, do: {n, spread_env(r, settle) ++ extra}
    nodes = start(Enum.map(spec, &elem(&1, 0)), store: dir, env: env)
    for n <- nodes, do: call(n, Hotcode.Cluster.Members, :announce, [])
    seen_by_all(nodes)
    nodes
  end

  defp seen_by_all(nodes) do
    wait_until(fn ->
      Enum.all?(nodes, fn n ->
        rows = call(n, Hotcode.Cluster.Members, :members, [])
        Enum.count(rows, &(&1.status == :up and &1.metadata != %{})) >= length(nodes)
      end)
    end)
  end

  defp vsn(node), do: call(node, Hotcode.Loader, :status, []).version
  defp spread(node), do: call(node, Hotcode.Spread, :status, [])
  defp on(nodes, v), do: Enum.filter(nodes, &(vsn(&1) == v))

  defp audit(dir, node) do
    case File.read(Path.join([dir, "#{node.name}", "audit.log"])) do
      {:ok, text} -> text |> String.split("\n", trim: true) |> Enum.map(&Hotcode.JSON.decode!/1)
      _ -> []
    end
  end

  defp events(dir, node, event), do: Enum.filter(audit(dir, node), &(&1["event"] == event))

  defp at(ev) do
    {:ok, dt, _} = DateTime.from_iso8601(ev["at"])
    DateTime.to_unix(dt, :microsecond)
  end

  # when a node's upgrade began (its deploy of "2") and ended (its health gate passed)
  defp window(dir, node) do
    [d] = for e <- events(dir, node, "deployed"), e["version"] == "2", do: e
    [i] = events(dir, node, "spread_infected")
    {at(d), at(i)}
  end

  defp wait_until(fun, tries \\ 300) do
    cond do
      fun.() -> :ok
      tries == 0 -> flunk("condition not reached in time")
      true -> Process.sleep(100) && wait_until(fun, tries - 1)
    end
  end

  # a CI job's view: `hotcode wait` / `hotcode status --spread` run from the test VM against one
  # node, over distribution. -> {exit code, last JSON line}
  defp cli(task, args) do
    me = self()

    ExUnit.CaptureIO.capture_io(:stderr, fn ->
      out =
        ExUnit.CaptureIO.capture_io(fn ->
          code =
            try do
              task.run(args ++ ["--json"])
              0
            catch
              :exit, {:shutdown, n} -> n
            end

          send(me, {:code, code})
        end)

      send(me, {:out, out})
    end)

    assert_received {:code, code}
    assert_received {:out, out}
    {code, out |> String.split("\n", trim: true) |> List.last() |> Hotcode.JSON.decode!()}
  end

  defp signed_resume(seq, signers \\ [:alice]) do
    Enum.reduce(
      signers,
      Hotcode.Envelope.build_resume(audience: "test", version: "2", release_seq: seq),
      &Hotcode.Envelope.sign(&2, priv(&1))
    )
  end

  # the rogue claims, in its :syn metadata, to run and spread "2" (the seq of `envelope`), and
  # keeps `envelope` in its store to serve; it runs no spread of its own (mode :report)
  defp forge_spreader(rogue, envelope, dir, file \\ "000001.hcp") do
    {:ok, %{statement: st}} = Hotcode.Envelope.unpack(envelope)
    seq = Hotcode.JSON.decode!(st)["seq"]
    store = Path.join(dir, "#{rogue.name}")
    File.mkdir_p!(store)
    File.write!(Path.join(store, file), envelope)
    policy = Hotcode.Spread.Policy.normalize(Hotcode.Spread.Policy.field(@policy))

    call(rogue, :ets, :insert, [
      Hotcode.Spread,
      {:meta, %{version: "2", seq: seq, role: :spreader, stage: :live}}
    ])

    call(rogue, :ets, :insert, [Hotcode.Spread, {:fanout, 4}])
    members = call(rogue, Process, :whereis, [Hotcode.Cluster.Members])

    forged = %{
      version: "2",
      history: ["2", "1"],
      releases: [],
      head: %{
        version: "2",
        seq: seq,
        rollout: policy,
        requires: [],
        auto_rollback: nil,
        applied_at: 0
      },
      required: [],
      metadata: %{"region" => "r"},
      spread: %{version: "2", seq: seq, role: :spreader, stage: :live, canary: false}
    }

    :ok = call(rogue, :syn, :join, [:hotcode, :nodes, members, forged])
    seq
  end

  defp cut(xs, ys) do
    for x <- xs, y <- ys do
      call(x, Node, :disconnect, [y.node])
      call(y, Node, :disconnect, [x.node])
    end

    :ok
  end

  test "canary first, automatic promotion, then region by region within the cap; a late node catches up",
       %{tmp_dir: dir} do
    spec =
      for r <- ["r1", "r2", "r3"], i <- 1..3 do
        {:"#{r}_#{i}", r, if(r == "r1" and i == 1, do: [canary: true], else: [])}
      end

    nodes = cluster(spec, dir, settle: 250)
    canary = hd(nodes)
    operator = Enum.at(nodes, 4)
    load = start_load(nodes)

    # the operator's only action: a signed deploy to the canaries (the configured one first)
    assert {:ok, [{c, _report}]} = deploy(operator, v2(rollout: @policy), scope: :canary)
    assert c == canary.node

    # during the soak nobody else moves, and the gate for a sender still says no
    Process.sleep(400)
    assert on(nodes, "2") == [canary]
    assert %{phase: :canary, release: %{version: "2"}} = spread(operator)
    refute call(operator, Hotcode.Cluster, :applied?, ["2", [fresh: true]])

    wait_until(fn -> length(on(nodes, "2")) == 9 end)
    wait_until(fn -> spread(List.last(nodes)).phase == :done end)
    assert call(operator, Hotcode.Cluster, :applied?, ["2", [fresh: true]])

    # the canary passed and promoted itself; every other node was infected by a pull
    assert [_] = events(dir, canary, "spread_canary_passed")
    assert [_] = events(dir, canary, "spread_promoted")

    for n <- tl(nodes), do: assert([%{"source" => _}] = events(dir, n, "spread_infected"))

    wait_until(fn -> Enum.any?(nodes, &(events(dir, &1, "spread_done") != [])) end)

    windows =
      for n <- tl(nodes), into: %{} do
        {n.name, window(dir, n)}
      end

    by_region =
      Enum.group_by(tl(nodes), &(&1.name |> Atom.to_string() |> String.slice(0, 2)), & &1.name)

    # max_unavailable_pct 34% of 3: one node of a region upgrading at a time
    for {_r, names} <- by_region do
      ws = names |> Enum.map(&windows[&1]) |> Enum.sort()

      for [{_s1, e1}, {s2, _e2}] <- Enum.chunk_every(ws, 2, 1, :discard),
          do: assert(s2 >= e1, "two nodes of one region upgraded at once: #{inspect(ws)}")
    end

    # region by region: the canary's region first, then by name
    span = fn r -> by_region[r] |> Enum.map(&windows[&1]) end
    last_end = fn r -> span.(r) |> Enum.map(&elem(&1, 1)) |> Enum.max() end
    first_start = fn r -> span.(r) |> Enum.map(&elem(&1, 0)) |> Enum.min() end
    assert first_start.("r2") >= last_end.("r1")
    assert first_start.("r3") >= last_end.("r2")

    # the clients of every node never noticed: no error, no lost increment, sockets kept
    assert_unbroken(stop_load(load))

    # what a CI job sees: one node asked, for the whole cluster
    target = to_string(operator.node)
    {0, %{"spread" => %{"phase" => "done"}}} = cli(Mix.Tasks.Hotcode.Status, [target, "--spread"])

    assert {0, %{"status" => "done", "spread" => %{"counts" => counts}}} =
             cli(Mix.Tasks.Hotcode.Wait, [target, "--timeout", "10s", "--interval", "1s"])

    assert counts == %{"spreader" => 1, "upgraded" => 8}
    # waiting for a halt that will not come: 6, the condition did not happen
    assert {6, _} = cli(Mix.Tasks.Hotcode.Wait, [target, "--halted", "--timeout", "10s"])

    # a node that joins late (still on the old release) catches up by itself
    late = start_one(:r2_4, store: dir, env: %{r2_4: spread_env("r2", 0)})
    all = nodes ++ [late]
    mesh(all)
    call(late, Hotcode.Cluster.Members, :announce, [])
    wait_until(fn -> vsn(late) == "2" end)
    # the event is written after the health gate, a moment after the version flips
    wait_until(fn -> events(dir, late, "spread_infected") != [] end)
    assert [%{"source" => _}] = events(dir, late, "spread_infected")
    wait_until(fn -> spread(late).phase == :done end)
  end

  test "ten nodes in four regions: one canary, the rest infected region by region under load", %{
    tmp_dir: dir
  } do
    # 10 real BEAMs: r1 has 3 (the canary's), r2 3, r3 2, r4 2
    layout = [r1: 3, r2: 3, r3: 2, r4: 2]

    spec =
      for {r, n} <- layout, i <- 1..n do
        {:"#{r}_#{i}", Atom.to_string(r), if(r == :r1 and i == 1, do: [canary: true], else: [])}
      end

    nodes = cluster(spec, dir, settle: 250)
    assert length(nodes) == 10
    canary = hd(nodes)
    operator = List.last(nodes)
    load = start_load(nodes)

    assert {:ok, [{c, _}]} = deploy(operator, v2(rollout: @policy), scope: :canary)
    assert c == canary.node

    wait_until(fn -> length(on(nodes, "2")) == 10 end, 600)
    wait_until(fn -> spread(operator).phase == :done end)

    # nobody was pushed a release: every node but the canary pulled it from a holder
    for n <- tl(nodes), do: assert([%{"source" => _}] = events(dir, n, "spread_infected"))

    windows = for n <- tl(nodes), into: %{}, do: {n.name, window(dir, n)}

    by_region =
      Enum.group_by(tl(nodes), &(&1.name |> Atom.to_string() |> String.slice(0, 2)), & &1.name)

    # the cap of 34%: a region of 3 never has two nodes upgrading at once
    for {_r, names} <- by_region do
      ws = names |> Enum.map(&windows[&1]) |> Enum.sort()

      for [{_s1, e1}, {s2, _e2}] <- Enum.chunk_every(ws, 2, 1, :discard),
          do: assert(s2 >= e1, "two nodes of one region upgraded at once: #{inspect(ws)}")
    end

    assert_unbroken(stop_load(load))

    target = to_string(operator.node)

    assert {0, %{"status" => "done", "spread" => %{"counts" => counts}}} =
             cli(Mix.Tasks.Hotcode.Wait, [target, "--timeout", "10s", "--interval", "1s"])

    assert counts == %{"spreader" => 1, "upgraded" => 9}
  end

  test "failing nodes halt the spread; the signed undo takes the release back everywhere", %{
    tmp_dir: dir
  } do
    sick = [health_check: {Hotcode.Fixtures, :health, [{:error, :sick}]}]

    spec =
      [{:a1, "r1", [canary: true]}, {:a2, "r1", []}, {:a3, "r1", []}] ++
        [{:b1, "r2", sick}, {:b2, "r2", sick}, {:b3, "r2", sick}]

    nodes = cluster(spec, dir)
    [a1, a2, a3, b1, b2, b3] = nodes
    policy = Keyword.put(@policy, :halt_failures, 2)

    # after_ms is ten minutes: a halt does not wait for it (the deadman's clock)
    assert {:ok, _} =
             deploy(a1, v2(rollout: policy, auto_rollback: [after_ms: 600_000]), scope: :canary)

    # r1 takes it; in r2 two nodes fail their health gate (each rolls itself back): halted
    wait_until(fn -> spread(a2).phase == :halted end)
    # each node sees it from its own table, a moment apart
    # (once undone, the policy went with the release: the limit shown is then a default)
    wait_until(fn -> match?(%{halted: {:failures, 2, _}}, spread(b3)) end)

    failed = Enum.filter([b1, b2, b3], &(events(dir, &1, "spread_failed") != []))
    assert length(failed) == 2

    for n <- failed do
      wait_until(fn -> events(dir, n, "rolled_back") != [] end)
      assert [%{"version" => "2"}] = events(dir, n, "rolled_back")
      assert vsn(n) == "1"
    end

    # the third node of r2 never started
    [untouched] = [b1, b2, b3] -- failed
    assert Enum.filter(events(dir, untouched, "deployed"), &(&1["version"] == "2")) == []

    # the release carries auto_rollback: the lowest node running it undoes it on every holder
    wait_until(fn -> on(nodes, "2") == [] end)
    # the audit event is written just after the undo
    wait_until(fn -> events(dir, a1, "cluster_auto_rollback") != [] end)
    assert [ev] = events(dir, a1, "cluster_auto_rollback")
    assert ev["via"] == "spread_halt"
    assert ev["coordinator"] == to_string(a1.node)
    assert Enum.sort(ev["nodes"]) == Enum.sort(Enum.map([a1, a2, a3], &to_string(&1.node)))
    for n <- [a2, a3], do: assert(events(dir, n, "cluster_auto_rollback") == [])

    wait_until(fn -> match?(%{phase: :halted, undone: true}, spread(b3)) end)

    # a CI job waiting for it to be done is told it halted: 5
    assert {5, %{"error" => %{"kind" => "failed", "detail" => %{"undone" => true}}}} =
             cli(Mix.Tasks.Hotcode.Wait, [to_string(b3.node), "--timeout", "10s"])

    # undone: too late to resume
    seq = call(b3, Hotcode.Spread, :status, []).release.seq
    assert {:error, :undone} = call(a1, Hotcode.Spread, :resume, [signed_resume(seq)])
  end

  test "a halted release resumed by a signed statement goes on and completes", %{tmp_dir: dir} do
    # r2's nodes are unhealthy until the operator fixes them (the health check reads this flag)
    sick = [health_check: {Application, :get_env, [:hotcode, :test_health, {:error, :sick}]}]

    spec =
      [{:a1, "r1", [canary: true]}, {:a2, "r1", []}, {:a3, "r1", []}] ++
        [{:b1, "r2", sick}, {:b2, "r2", sick}, {:b3, "r2", sick}]

    nodes = cluster(spec, dir)
    [a1, a2, _a3, b1, b2, b3] = nodes
    env = v2(rollout: Keyword.put(@policy, :halt_failures, 2))
    assert {:ok, _} = deploy(a1, env, scope: :canary)
    wait_until(fn -> Enum.all?(nodes, &(spread(&1).phase == :halted)) end)
    seq = spread(a2).release.seq
    untouched = Enum.find([b1, b2, b3], &(events(dir, &1, "spread_failed") == []))

    # halted: nobody takes a push either
    {:ok, bytes} = call(a1, Hotcode.Store, :envelope, ["2"])

    assert {:error, :halted} =
             call(untouched, Hotcode.Spread, :accept_push, [{"2", seq}, [{"2", bytes}], a1.node])

    # refused: a stranger's signature, another release
    assert {:error, {:insufficient_signatures, _}} =
             call(a2, Hotcode.Spread, :resume, [signed_resume(seq, [:eve])])

    assert {:error, {:not_current_release, _}} =
             call(a2, Hotcode.Spread, :resume, [signed_resume(seq + 1)])

    assert on(nodes, "2") |> length() == 3

    # the operator fixes r2, then resumes, through any node
    for n <- [b1, b2, b3], do: call(n, Application, :put_env, [:hotcode, :test_health, :ok])
    resume = signed_resume(seq)

    assert {:ok, %{resumed: resumed, refused: refused}} =
             call(a2, Hotcode.Spread, :resume, [resume])

    assert length(resumed) == 6 and refused == %{}

    # the third node of r2 goes; the two that loaded it and rolled it back after their own health
    # gate get ONE retry of that very statement, armed by the verified resume; it completes
    wait_until(fn -> length(on(nodes, "2")) == 6 end)
    wait_until(fn -> spread(b3).phase == :done end)
    assert spread(a2).failed == []

    for n <- [b1, b2, b3], n != untouched do
      assert length(for e <- events(dir, n, "deployed"), e["version"] == "2", do: e) == 2
    end

    for n <- nodes, do: assert([_] = events(dir, n, "spread_resumed"))

    # the same resume again is a replay
    assert {:error, {:replayed_or_stale, _}} = call(a2, Hotcode.Spread, :resume, [resume])
  end

  test "nodes that cannot pull are pushed to, one at a time per region", %{tmp_dir: dir} do
    no_pull = [
      spread: [
        tick_ms: 100,
        sample_ms: 100,
        jitter_ms: 150,
        backoff_ms: 200,
        settle_ms: 2_000,
        pull: false
      ]
    ]

    spec = [{:a, "r", [canary: true]}, {:b, "r", no_pull}, {:c, "r", no_pull}, {:d, "r", []}]
    nodes = cluster(spec, dir, settle: 2_000)
    [a, b, c, d] = nodes
    env = v2(rollout: Keyword.put(@policy, :max_unavailable_pct, 25))
    assert {:ok, _} = deploy(a, env, scope: :canary)
    seq = spread(a).release.seq
    {:ok, bytes} = call(a, Hotcode.Store, :envelope, ["2"])

    # while one node of the region upgrades, a push to another is refused: the cap holds for
    # pushes as for pulls
    capped =
      Enum.find_value(1..400, fn _ ->
        Process.sleep(25)
        rows = call(a, Hotcode.Cluster.Members, :members, [])
        busy = for m <- rows, match?(%{stage: :upgrading}, m.spread), do: m.node

        with [one] <- busy,
             other when other != nil <-
               Enum.find([b, c], &(&1.node != one and vsn(&1) == "1")) do
          call(other, Hotcode.Spread, :accept_push, [{"2", seq}, [{"2", bytes}], a.node])
        else
          _ -> nil
        end
      end)

    # refused by the decision (the view shows the busy node) or by the slot lock itself
    assert capped in [{:error, :cap}, {:skip, :cap}]

    wait_until(fn -> length(on(nodes, "2")) == 4 end, 600)
    wait_until(fn -> spread(a).phase == :done end)

    for n <- [b, c] do
      assert [%{"via" => "push", "source" => src}] = events(dir, n, "spread_infected")
      # any node that runs it pushes: the canary, or one upgraded before (even by a push)
      assert src in Enum.map(nodes -- [n], &to_string(&1.node))
    end

    assert [%{"via" => "pull"}] = events(dir, d, "spread_infected")
    assert Enum.any?(nodes, &(events(dir, &1, "spread_pushed") != []))

    # one at a time: the upgrade windows of the region never overlap
    ws = [b, c, d] |> Enum.map(&window(dir, &1)) |> Enum.sort()

    for [{_, e1}, {s2, _}] <- Enum.chunk_every(ws, 2, 1, :discard),
        do: assert(s2 >= e1, "two nodes upgraded at once: #{inspect(ws)}")
  end

  test "a forged, unsigned or wrong-audience push is refused, and costs the node nothing", %{
    tmp_dir: dir
  } do
    spec = [
      {:rogue, "r", [convergence: [mode: :report]]},
      {:v, "r",
       [spread: [tick_ms: 100, sample_ms: 100, jitter_ms: 150, backoff_ms: 200, pull: false]]}
    ]

    nodes = cluster(spec, dir)
    [rogue, v] = nodes

    # the victim sees the rogue as a spreader of "2" (forged metadata) and asks to be pushed
    eve =
      Hotcode.Envelope.build(bundle(:v2),
        audience: "test",
        base: %{@key => md5(:v1, Demo.Session)},
        rollout: @policy
      )
      |> Hotcode.Envelope.sign(priv(:eve))

    seq = forge_spreader(rogue, eve, dir)
    wait_until(fn -> spread(v).local[:wants_push] == true end)

    # pushed by the rogue: signed by an unknown key
    assert {:skip, {:push_refused, "2", {:insufficient_signatures, _}}} =
             call(v, Hotcode.Spread, :accept_push, [{"2", seq}, [{"2", eve}], rogue.node])

    # not signed at all

    unsigned =
      Hotcode.Envelope.build(bundle(:v2),
        audience: "test",
        base: %{@key => md5(:v1, Demo.Session)},
        rollout: @policy
      )

    assert {:skip, {:push_refused, "2", {:insufficient_signatures, _}}} =
             call(v, Hotcode.Spread, :accept_push, [{"2", seq}, [{"2", unsigned}], rogue.node])

    # a real signature for another environment
    prod = v2(rollout: @policy, audience: "prod")

    assert {:skip, {:push_refused, "2", {:wrong_audience, "prod"}}} =
             call(v, Hotcode.Spread, :accept_push, [{"2", seq}, [{"2", prod}], rogue.node])

    # a push that is not even the release named
    assert {:error, :bad_push} =
             call(v, Hotcode.Spread, :accept_push, [{"2", seq}, [{"3", eve}], rogue.node])

    assert vsn(v) == "1"
    assert spread(v).local.role == :pending
    assert events(dir, v, "spread_failed") == []
  end

  test "canaries picked by metadata: a bad or empty match refuses, the signed match picks", %{
    tmp_dir: dir
  } do
    # a has `canary: true` but is not in r2: the signed match picks b (first r2 node by name)
    spec = [{:a, "r1", [canary: true]}, {:b, "r2", []}, {:c, "r2", []}, {:d, "r3", []}]
    nodes = cluster(spec, dir)
    [a, b, _c, _d] = nodes
    env = v2(rollout: Keyword.merge(@policy, canary: 1, canary_match: %{"region" => "r2"}))

    # an operator's match no node has, or a malformed one, deploys nothing
    assert {:error, %{stage: :plan, reason: :no_canary_found}} =
             deploy(a, env, scope: :canary, canary_match: %{"region" => ["r9"]})

    assert {:error, %{stage: :plan, reason: :bad_canary_match}} =
             deploy(a, env, scope: :canary, canary_match: %{"region" => ""})

    assert on(nodes, "2") == []

    assert {:ok, [{canary, _}]} = deploy(a, env, scope: :canary)
    assert canary == b.node

    # the canary's group goes first, then the others; every node ends on the release
    wait_until(fn -> length(on(nodes, "2")) == 4 end)
    wait_until(fn -> spread(a).phase == :done end)
    assert [_] = events(dir, b, "spread_promoted")
    assert %{groups: %{"region=r1" => _, "region=r2" => _, "region=r3" => _}} = spread(a)
  end

  test "an operator's --canary-match overrides the policy's canaries for one deploy", %{
    tmp_dir: dir
  } do
    spec = [{:a, "r1", []}, {:b, "r1", []}, {:c, "r2", []}]
    nodes = cluster(spec, dir)
    [a, _b, c] = nodes

    # the policy says one canary (a, first by name); the operator asks for every r2 node
    assert {:ok, [{canary, _}]} =
             deploy(a, v2(rollout: @policy), scope: :canary, canary_match: %{"region" => ["r2"]})

    assert canary == c.node
    wait_until(fn -> length(on(nodes, "2")) == 3 end)
    assert [_] = events(dir, c, "spread_promoted")
  end

  test "require_promote: the canaries pass and wait for a signed promote, sent to any node", %{
    tmp_dir: dir
  } do
    spec = [{:a, "r", [canary: true]}, {:b, "r", []}, {:c, "r", []}]
    nodes = cluster(spec, dir)
    [a, b, c] = nodes
    env = v2(rollout: Keyword.put(@policy, :require_promote, true))
    {:ok, %{statement: st}} = Hotcode.Envelope.unpack(env)
    seq = Hotcode.JSON.decode!(st)["seq"]

    assert {:ok, _} = deploy(b, env, scope: :canary)
    wait_until(fn -> spread(a).local.stage == :passed end)
    Process.sleep(1_000)
    assert on(nodes, "2") == [a]

    promote = fn signers, version ->
      Enum.reduce(
        signers,
        Hotcode.Envelope.build_promote(audience: "test", version: version, release_seq: seq),
        &Hotcode.Envelope.sign(&2, priv(&1))
      )
    end

    # a promote for another release, or by a key nobody trusts, changes nothing
    assert {:error, {:not_current_release, _}} =
             call(c, Hotcode.Spread, :promote, [promote.([:alice], "3")])

    assert {:error, {:insufficient_signatures, _}} =
             call(c, Hotcode.Spread, :promote, [promote.([:eve], "2")])

    # sent to c (not a canary): verified there, forwarded to a, verified again, promoted
    assert {:ok, %{forwarded: [fwd]}} =
             call(c, Hotcode.Spread, :promote, [promote.([:alice], "2")])

    assert fwd == a.node
    wait_until(fn -> length(on(nodes, "2")) == 3 end)
    wait_until(fn -> events(dir, a, "spread_promoted") != [] end)
    assert [_] = events(dir, a, "spread_promoted")
  end

  test "a resume and the undo racing for the same halted release: exactly one wins, whole", %{
    tmp_dir: dir
  } do
    sick = [health_check: {Application, :get_env, [:hotcode, :test_health, {:error, :sick}]}]
    spec = [{:a, "r", [canary: true]}, {:b, "r", sick}, {:c, "r", []}]
    nodes = cluster(spec, dir)
    [a, b, c] = nodes
    policy = Keyword.put(@policy, :halt_failures, 1)
    env = v2(rollout: policy, auto_rollback: [after_ms: 600_000])
    assert {:ok, _} = deploy(a, env, scope: :canary)

    # a holds the roll lock (as a roll would): the undo cannot start, nor can a resume
    holder = call(a, Hotcode.Fixtures, :hold_roll_lock, [[a.node]])
    wait_until(fn -> Enum.all?(nodes, &(spread(&1).phase == :halted)) end)
    seq = spread(a).release.seq
    Process.sleep(1_000)
    assert events(dir, a, "cluster_auto_rollback") == []
    assert {:error, {:busy, :roll_lock}} = call(c, Hotcode.Spread, :resume, [signed_resume(seq)])

    # b is fixed; then the lock is let go and a resume sent at once: the undo (ticking every
    # 100 ms on a) and the resume now race for the same lock
    call(b, Application, :put_env, [:hotcode, :test_health, :ok])

    result =
      call(a, Hotcode.Fixtures, :release_then_resume, [holder, signed_resume(seq), c.node])

    Process.sleep(2_000)
    undos = Enum.flat_map(nodes, &events(dir, &1, "cluster_auto_rollback"))

    case result do
      {:ok, %{resumed: resumed}} ->
        # the resume won: delivered to every node, and the undo never ran (it found the release
        # no longer halted under the lock)
        assert length(resumed) == 3
        wait_until(fn -> length(on(nodes, "2")) == 3 end)
        wait_until(fn -> spread(c).phase == :done end)
        assert undos == []

      {:error, reason} when reason in [:undone, {:busy, :roll_lock}] ->
        # the undo won: the release is gone everywhere, and a resume now is refused as :undone
        wait_until(fn -> on(nodes, "2") == [] end)
        assert [_] = undos
        assert {:error, :undone} = call(c, Hotcode.Spread, :resume, [signed_resume(seq)])
    end

    # no half state either way: every node agrees
    assert nodes |> Enum.map(&vsn/1) |> Enum.uniq() |> length() == 1
  end

  test "a newer release built on the one spreading supersedes it; every node ends on it", %{
    tmp_dir: dir
  } do
    spec =
      [{:a1, "r1", [canary: true]}, {:a2, "r1", []}, {:a3, "r1", []}] ++
        [{:b1, "r2", []}, {:b2, "r2", []}, {:b3, "r2", []}]

    nodes = cluster(spec, dir, settle: 800)
    [a1, a2, a3 | r2] = nodes
    assert {:ok, _} = deploy(a1, v2(rollout: @policy), scope: :canary)

    # A ("2") has reached its first region; the second has not finished
    wait_until(fn -> vsn(a2) == "2" and vsn(a3) == "2" end)
    assert Enum.any?(r2, &(vsn(&1) == "1"))

    # B ("3"), built on "2" and requiring it, goes to the canary
    b = signed(:v3, %{@key => md5(:v2, Demo.Session)}, rollout: @policy, requires: ["2"])
    assert {:ok, _} = deploy(a1, b, scope: :canary)
    wait_until(fn -> match?(%{release: %{version: "3"}}, spread(a2)) end)

    # every node ends on "3"; a node that was still on "1" pulled "2" then "3", in order
    wait_until(fn -> length(on(nodes, "3")) == 6 end, 600)
    wait_until(fn -> spread(List.last(nodes)).phase == :done end)

    for n <- nodes do
      assert %{history: ["3", "2" | _]} = call(n, Hotcode.Loader, :status, [])
    end

    assert spread(a2).failed == []
  end

  test "a region split in two: only the side with a majority of the region upgrades", %{
    tmp_dir: dir
  } do
    spec = [
      {:a, "r", [canary: true]},
      {:b, "r", []},
      {:c, "r", []},
      {:d, "r", [canary: true]},
      {:e, "r", []}
    ]

    nodes = cluster(spec, dir)
    [a, b, c, d, e] = nodes
    # 40% of 5: two at a time in the region
    policy = Keyword.merge(@policy, max_unavailable_pct: 40, canary: 2)
    assert {:ok, targets} = deploy(a, v2(rollout: policy), scope: :canary)
    assert Enum.sort(Enum.map(targets, &elem(&1, 0))) == Enum.sort([a.node, d.node])

    # {a, b, c} | {d, e}: each side has a canary, so each could pull; only 3 of 5 is a majority
    cut([a, b, c], [d, e])
    wait_until(fn -> vsn(b) == "2" and vsn(c) == "2" end)
    Process.sleep(1_500)
    assert vsn(e) == "1"
    assert spread(e).local.waiting == :minority

    mesh(nodes)
    wait_until(fn -> vsn(e) == "2" end)
    wait_until(fn -> spread(e).phase == :done end)
  end

  test "a node that dies while upgrading does not block the others", %{tmp_dir: dir} do
    spec = [{:a, "r", [canary: true]}, {:b, "r", []}, {:c, "r", []}, {:d, "r", []}]
    nodes = cluster(spec, dir, settle: 1_500)
    [a | _] = nodes

    assert {:ok, _} =
             deploy(a, v2(rollout: Keyword.put(@policy, :max_unavailable_pct, 25)),
               scope: :canary
             )

    # the first node that says it is upgrading is killed while it holds the region's only slot
    victim =
      Enum.find_value(1..300, fn _ ->
        Process.sleep(50)

        Enum.find(tl(nodes), fn n ->
          Enum.any?(call(a, Hotcode.Cluster.Members, :members, []), fn m ->
            m.node == n.node and match?(%{stage: :upgrading}, m.spread)
          end)
        end)
      end)

    assert victim
    stop(victim)
    rest = nodes -- [victim]

    # its slot went with it: the others finish, and the dead node is not waited for
    wait_until(fn -> length(on(rest, "2")) == 3 end)
    wait_until(fn -> spread(a).phase == :done end)
    assert spread(a).up == 3
  end

  test "a partition stops the spread on the far side; healed, it continues", %{tmp_dir: dir} do
    spec =
      [{:a1, "r1", [canary: true]}, {:a2, "r1", []}, {:a3, "r1", []}] ++
        [{:b1, "r2", []}, {:b2, "r2", []}, {:b3, "r2", []}]

    nodes = cluster(spec, dir)
    {r1, r2} = Enum.split(nodes, 3)

    assert {:ok, _} = deploy(hd(r1), v2(rollout: @policy), scope: :canary)
    cut(r1, r2)

    # r1 finishes by itself; r2 cannot see a single node that has it, so it does nothing
    wait_until(fn -> length(on(r1, "2")) == 3 end)
    Process.sleep(1_000)
    assert on(r2, "2") == []
    assert spread(hd(r2)).phase == :idle

    mesh(nodes)
    wait_until(fn -> length(on(nodes, "2")) == 6 end)
    wait_until(fn -> spread(hd(r2)).phase == :done end)
  end

  test "forged metadata cannot make a node load an envelope its own checks refuse", %{
    tmp_dir: dir
  } do
    # the rogue runs no spread of its own: what the others see of it is only what it forges
    spec = [{:rogue, "r", [convergence: [mode: :report]]}, {:v1, "r", []}, {:v2, "r", []}]
    nodes = cluster(spec, dir)
    [rogue, v1, v2] = nodes

    forge = fn envelope, file ->
      {:ok, %{statement: st}} = Hotcode.Envelope.unpack(envelope)
      seq = Hotcode.JSON.decode!(st)["seq"]
      store = Path.join(dir, "rogue")
      File.mkdir_p!(store)
      File.write!(Path.join(store, file), envelope)

      policy = Hotcode.Spread.Policy.normalize(Hotcode.Spread.Policy.field(@policy))

      call(rogue, :ets, :insert, [
        Hotcode.Spread,
        {:meta, %{version: "2", seq: seq, role: :spreader, stage: :live}}
      ])

      call(rogue, :ets, :insert, [Hotcode.Spread, {:fanout, 4}])
      members = call(rogue, Process, :whereis, [Hotcode.Cluster.Members])

      forged = %{
        version: "2",
        history: ["2", "1"],
        releases: [],
        head: %{
          version: "2",
          seq: seq,
          rollout: policy,
          requires: [],
          auto_rollback: nil,
          applied_at: 0
        },
        required: [],
        metadata: %{"region" => "r"},
        spread: %{version: "2", seq: seq, role: :spreader, stage: :live, canary: false}
      }

      :ok = call(rogue, :syn, :join, [:hotcode, :nodes, members, forged])
      seq
    end

    # 1. the rogue claims to spread "2" and serves a patch signed by a key nobody trusts
    eve =
      Hotcode.Envelope.build(bundle(:v2),
        audience: "test",
        base: %{@key => md5(:v1, Demo.Session)},
        rollout: @policy
      )
      |> Hotcode.Envelope.sign(priv(:eve))

    forge.(eve, "000001.hcp")

    for n <- [v1, v2] do
      wait_until(fn -> call(n, Hotcode.Spread, :status, []).local[:role] == :failed end)
      assert vsn(n) == "1"

      assert {:refused, "2", {:insufficient_signatures, _}} =
               call(n, Hotcode.Spread, :status, []).local.last_error
    end

    # 2. a real signature, for another environment
    Process.sleep(1_100)
    prod = v2(rollout: @policy, audience: "prod")
    forge.(prod, "000002.hcp")

    for n <- [v1, v2] do
      wait_until(fn ->
        match?(
          {:refused, "2", {:wrong_audience, "prod"}},
          call(n, Hotcode.Spread, :status, []).local.last_error
        )
      end)

      assert vsn(n) == "1"
    end

    # every refusal is in the victims' audit log
    for n <- [v1, v2] do
      reasons = for e <- events(dir, n, "rejected"), do: e["reason"]
      assert Enum.any?(reasons, &(&1 =~ "insufficient_signatures"))
      assert Enum.any?(reasons, &(&1 =~ "wrong_audience"))
    end
  end
end
