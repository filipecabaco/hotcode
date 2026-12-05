defmodule Hotcode.FleetSimTest do
  @moduledoc """
  `Hotcode.Fleet` against a simulated fleet of up to 200 nodes (a fake transport): bounded
  parallelism, the canary stop, the failure threshold, group order, resume and the undo. The
  same code against real nodes over HTTP is in `fleet_http_test.exs`.
  """
  use ExUnit.Case, async: true

  import Hotcode.Fixtures

  alias Hotcode.Fleet
  alias Hotcode.Fleet.Target

  defmodule Sim do
    @moduledoc false
    # Every node's behaviour comes from `ctx[:plan]` (`%{url => behaviour}`, default `:ok`); every
    # call is recorded in the ETS table `ctx[:log]`, and the number of deploys in flight is kept
    # in `ctx[:gauge]` (an :atomics of [in flight, highest seen]).
    @behaviour Hotcode.Fleet.Transport

    def behaviour(t, ctx), do: Map.get(ctx[:plan], t.url, :ok)

    defp record(ctx, event),
      do: :ets.insert(ctx[:log], {System.unique_integer([:monotonic]), event})

    @impl true
    def status(t, ctx) do
      record(ctx, {:status, t.url})

      case behaviour(t, ctx) do
        :unreachable ->
          {:error, {:request_failed, :econnrefused}}

        :already ->
          {:ok, %{version: "2", history: ["2"], accepting: true}}

        _ ->
          if deployed?(t, ctx),
            do: {:ok, %{version: "2", history: ["2"], accepting: true}},
            else: {:ok, %{version: nil, history: [], accepting: true}}
      end
    end

    @impl true
    def plan(t, _env, ctx) do
      record(ctx, {:plan, t.url})

      case behaviour(t, ctx) do
        :refuse_plan -> {:error, {422, %{"error" => "base_mismatch"}}}
        _ -> {:ok, %{"changed" => ["Demo.Session"]}}
      end
    end

    @impl true
    def deploy(t, _env, ctx) do
      gauge = ctx[:gauge]
      now = :atomics.add_get(gauge, 1, 1)
      bump_max(gauge, now)
      record(ctx, {:deploy_start, t.url})
      Process.sleep(ctx[:deploy_ms] || 2)

      reply =
        case behaviour(t, ctx) do
          :node_health_fails ->
            {:error, {409, %{"ok" => false, "failure" => %{"stage" => "health"}}}}

          :refuse_deploy ->
            {:error, {409, %{"ok" => false, "failure" => %{"stage" => "plan"}}}}

          :timeout ->
            {:error, {:request_failed, :timeout}}

          _ ->
            :ets.insert(ctx[:log], {{:deployed, t.url}, true})
            {:ok, %{"ok" => true}}
        end

      record(ctx, {:deploy_end, t.url})
      :atomics.sub(gauge, 1, 1)
      reply
    end

    @impl true
    def rollback(t, env, ctx) do
      record(ctx, {:rollback, t.url, env})
      :ets.delete(ctx[:log], {:deployed, t.url})

      case behaviour(t, ctx) do
        :rollback_refused -> {:error, {:rollback_refused, %{"ok" => false}}}
        _ -> {:ok, %{}}
      end
    end

    @impl true
    def health(t, url, ctx) do
      record(ctx, {:health, t.url, url})

      case behaviour(t, ctx) do
        :unhealthy -> {:error, {:http_status, 503}}
        {:unhealthy_after, n} -> if count_health(t, ctx) > n, do: {:error, :sick}, else: :ok
        _ -> :ok
      end
    end

    defp count_health(t, ctx),
      do:
        ctx[:log]
        |> :ets.tab2list()
        |> Enum.count(&match?({_, {:health, u, _}} when u == t.url, &1))

    defp deployed?(t, ctx), do: :ets.member(ctx[:log], {:deployed, t.url})

    defp bump_max(gauge, now) do
      seen = :atomics.get(gauge, 2)

      if now > seen and :atomics.compare_exchange(gauge, 2, seen, now) != :ok,
        do: bump_max(gauge, now)
    end

    def events(ctx) do
      ctx[:log]
      |> :ets.tab2list()
      |> Enum.filter(fn {k, _} -> is_integer(k) end)
      |> Enum.sort()
      |> Enum.map(&elem(&1, 1))
    end
  end

  setup_all do
    {:ok, envelope: signed(:v2, %{"Elixir.Demo.Session" => nil})}
  end

  # `regions`: each target's metadata "region", in turn (`nil`: none)
  defp fleet(n, regions \\ [nil]) do
    for i <- 1..n do
      region = Enum.at(regions, rem(i - 1, length(regions)))

      %Target{
        url: "https://n#{i}.test:4747",
        metadata: if(region, do: %{"region" => region}, else: %{})
      }
    end
  end

  defp url(i), do: "https://n#{i}.test:4747"

  defp ctx(plan \\ %{}, extra \\ []) do
    Keyword.merge([log: :ets.new(:sim, [:public]), gauge: :atomics.new(2, []), plan: plan], extra)
  end

  defp run(env, targets, ctx, opts \\ []) do
    defaults = [
      transport: Sim,
      ctx: ctx,
      rollback: {:keys, [priv(:alice)]},
      sleep: fn _ -> :ok end
    ]

    Fleet.run(env, targets, Keyword.merge(defaults, opts))
  end

  defp max_in_flight(ctx), do: :atomics.get(ctx[:gauge], 2)

  defp statuses(report), do: Map.new(report.targets, &{&1.target, &1.status})

  describe "200 targets" do
    test "every target is deployed, never more than max_parallel at once", %{envelope: env} do
      c = ctx(%{}, deploy_ms: 5)
      assert {:ok, report} = run(env, fleet(200), c, max_parallel: 8, canary: 2)

      assert report.status == :deployed
      assert report.counts == %{deployed: 200}
      assert max_in_flight(c) <= 8
      # it did run in parallel
      assert max_in_flight(c) > 1
    end

    test "the canaries go first and alone: nothing else starts until they are done and checked",
         %{envelope: env} do
      c = ctx()
      assert {:ok, _} = run(env, fleet(50), c, max_parallel: 10, canary: 3)

      starts = for {:deploy_start, u} <- Sim.events(c), do: u
      assert Enum.take(starts, 3) |> Enum.sort() == Enum.sort([url(1), url(2), url(3)])

      events = Sim.events(c)
      last_canary_end = Enum.find_index(events, &(&1 == {:deploy_end, url(3)}))
      first_other = Enum.find_index(events, &(&1 == {:deploy_start, url(4)}))
      assert last_canary_end < first_other
    end

    test "a failed canary stops everything: no other target is touched", %{envelope: env} do
      c = ctx(%{url(1) => :node_health_fails})
      assert {:error, :failed, report} = run(env, fleet(200), c, max_parallel: 8, canary: 1)

      assert report.halted == :canary
      assert statuses(report)[url(1)] == :failed
      assert report.counts[:not_started] == 199
      assert for({:deploy_start, u} <- Sim.events(c), do: u) == [url(1)]
      # the node undid its own failed deploy; nothing for the fleet to roll back
      assert for({:rollback, u, _} <- Sim.events(c), do: u) == []
    end

    test "past --max-failures nothing new starts, and every target done is rolled back",
         %{envelope: env} do
      failing = Map.new(60..69, &{url(&1), :refuse_deploy})
      c = ctx(failing)

      assert {:error, :failed, report} =
               run(env, fleet(200), c, max_parallel: 4, canary: 1, max_failures: 3)

      assert report.halted == {:max_failures, 3}
      failed = for r <- report.targets, r.status == :failed, do: r.target
      # the 4th failure halts; up to max_parallel - 1 more in flight may fail as they finish
      assert length(failed) in 4..7
      assert report.counts[:not_started] > 100

      deployed_ever = for {:deploy_start, u} <- Sim.events(c), u not in Map.keys(failing), do: u
      rolled = for {:rollback, u, _} <- Sim.events(c), do: u
      assert Enum.sort(rolled) == Enum.sort(deployed_ever)
      assert Map.get(report.counts, :deployed, 0) == 0
      assert report.counts[:rolled_back] == length(deployed_ever)
      assert max_in_flight(c) <= 4
    end

    test "the undo is newest first and carries a rollback signed for this release",
         %{envelope: env} do
      c = ctx(%{url(6) => :refuse_deploy})
      assert {:error, :failed, _} = run(env, fleet(10), c, max_parallel: 1, canary: 1)

      rolled = for {:rollback, u, _} <- Sim.events(c), do: u
      assert rolled == Enum.map(5..1//-1, &url/1)

      [{:rollback, _, rb} | _] = Enum.filter(Sim.events(c), &match?({:rollback, _, _}, &1))

      assert {:ok, %{type: "rollback", version: "2", audience: "test", signatures: 1}} =
               Hotcode.Envelope.describe(rb)
    end

    test "failures within --max-failures: the push finishes, and still exits as failed",
         %{envelope: env} do
      c = ctx(%{url(10) => :refuse_deploy, url(20) => :timeout})

      assert {:error, :failed, report} =
               run(env, fleet(30), c, max_parallel: 3, max_failures: 2)

      assert report.halted == nil
      assert report.status == :failed
      assert report.counts == %{deployed: 28, failed: 1, unknown: 1}
      assert report.needs_attention == [url(20)]
      assert for({:rollback, _, _} <- Sim.events(c), do: 1) == []
    end
  end

  describe "survey" do
    test "a refusal at plan halts before any deploy: exit kind refused", %{envelope: env} do
      c = ctx(%{url(7) => :refuse_plan})
      assert {:error, :refused, report} = run(env, fleet(20), c, max_parallel: 5)
      assert report.halted == {:survey, 1}
      assert for({:deploy_start, _} <- Sim.events(c), do: 1) == []
    end

    test "unreachable targets only: exit kind unreachable, nothing changed", %{envelope: env} do
      c = ctx(%{url(1) => :unreachable, url(2) => :unreachable})
      assert {:error, :unreachable, _} = run(env, fleet(5), c)
      assert for({:deploy_start, _} <- Sim.events(c), do: 1) == []
    end

    test "--dry-run surveys and changes nothing", %{envelope: env} do
      c = ctx()

      assert {:ok, %{status: :planned, counts: %{planned: 12}}} =
               run(env, fleet(12), c, dry_run: true)

      assert for({:deploy_start, _} <- Sim.events(c), do: 1) == []
    end

    test "running it again resumes: targets already on the release are skipped",
         %{envelope: env} do
      c = ctx(%{url(30) => :refuse_deploy})
      assert {:error, :failed, _} = run(env, fleet(40), c, rollback: :none)
      deployed = for {:deploy_start, u} <- Sim.events(c), u != url(30), do: u
      assert length(deployed) == 29

      c2 = ctx(%{}, log: c[:log])
      :ets.match_delete(c[:log], {:_, {:deploy_start, :_}})
      assert {:ok, report} = run(env, fleet(40), c2)
      assert report.counts == %{skipped: 29, deployed: 11}
      assert length(for {:deploy_start, _} <- Sim.events(c2), do: 1) == 11
    end
  end

  describe "groups" do
    test "with group_by, deployed group by group, a group finished before the next starts",
         %{envelope: env} do
      c = ctx()
      targets = fleet(30, ["eu", "us", "ap"])

      assert {:ok, _} =
               run(env, targets, c,
                 max_parallel: 4,
                 canary: 1,
                 group_by: "region",
                 group_order: ["us"]
               )

      region = Map.new(targets, &{&1.url, &1.metadata["region"]})
      events = Sim.events(c)
      starts = for {:deploy_start, u} <- events, do: region[u]
      # us first (the canary is the first us target), then eu, then ap: order of first appearance
      assert Enum.dedup(starts) == ["us", "eu", "ap"]

      last_us_end =
        events
        |> Enum.with_index()
        |> Enum.filter(&match?({{:deploy_end, u}, _} when is_binary(u), &1))
        |> Enum.filter(fn {{_, u}, _} -> region[u] == "us" end)
        |> Enum.map(&elem(&1, 1))
        |> Enum.max()

      first_eu_start =
        Enum.find_index(
          events,
          &(match?({:deploy_start, u} when is_binary(u), &1) and region[elem(&1, 1)] == "eu")
        )

      assert last_us_end < first_eu_start
    end

    test "without group_by, the list's order, whatever the metadata", %{envelope: env} do
      c = ctx()
      targets = fleet(6, ["eu", "us"])
      assert {:ok, _} = run(env, targets, c, canary: 1)
      assert for({:deploy_start, u} <- Sim.events(c), do: u) == Enum.map(targets, & &1.url)
    end

    test "a canary_match no target has is a usage error: nothing surveyed, nothing deployed",
         %{envelope: env} do
      c = ctx()
      targets = fleet(4, ["eu", "us"])

      assert {:error, :usage, %{message: msg}} =
               run(env, targets, c, canary_match: %{"region" => "ap"})

      assert msg =~ "no target matches"
      assert Sim.events(c) == []

      # --canary 0 asks for no canaries and a match asks for some: contradictory, refused
      c = ctx()

      assert {:error, :usage, %{message: msg}} =
               run(env, targets, c, canary: 0, canary_match: %{"region" => "eu"})

      assert msg =~ "canary 0"
      assert Sim.events(c) == []

      assert {:error, :usage, %{message: msg}} =
               run(env, targets, ctx(), canary_match: %{"region" => ["eu", ""]})

      assert msg =~ "not a valid selector"
    end

    test "matching canaries already on the release: a rerun goes on without them",
         %{envelope: env} do
      targets = fleet(4, ["eu", "us"])
      eu = for t <- targets, t.metadata["region"] == "eu", into: %{}, do: {t.url, :already}

      assert {:ok, report} = run(env, targets, ctx(eu), canary_match: %{"region" => "eu"})
      assert report.counts == %{skipped: 2, deployed: 2}
      assert for(r <- report.targets, r.phase == :canary, do: r) == []
    end

    test "canary_match picks the canaries by metadata: all of them, or the first N",
         %{envelope: env} do
      targets =
        for {i, tier} <- [{1, "core"}, {2, "canary"}, {3, "core"}, {4, "canary"}, {5, "canary"}],
            do: %Target{url: url(i), metadata: %{"tier" => tier}}

      c = ctx()
      assert {:ok, report} = run(env, targets, c, canary_match: %{"tier" => "canary"})
      canaries = for r <- report.targets, r.phase == :canary, do: r.target
      assert canaries == [url(2), url(4), url(5)]

      c = ctx()

      assert {:ok, report} =
               run(env, targets, c, canary: 1, canary_match: %{"tier" => ["canary"]})

      assert [url(2)] == for(r <- report.targets, r.phase == :canary, do: r.target)
      # the canary first, then the rest in the list's order
      assert for({:deploy_start, u} <- Sim.events(c), do: u) ==
               [url(2), url(1), url(3), url(4), url(5)]
    end
  end

  describe "health" do
    test "a health URL is checked after each deploy, with {host} filled in", %{envelope: env} do
      c = ctx()
      assert {:ok, _} = run(env, fleet(3), c, health_url: "https://{host}:4000/healthz")

      urls = for {:health, _, u} <- Sim.events(c), do: u
      assert "https://n2.test:4000/healthz" in urls
      assert length(urls) == 3
    end

    test "an unhealthy target after its deploy is a failure, and is rolled back with the rest",
         %{envelope: env} do
      c = ctx(%{url(3) => :unhealthy})

      assert {:error, :failed, report} =
               run(env, fleet(5), c, health_url: "http://{host}/up", health_timeout_ms: 0)

      assert statuses(report)[url(3)] == :rolled_back
      assert statuses(report)[url(1)] == :rolled_back
      assert statuses(report)[url(5)] == :not_started
    end

    test "the canary is checked again after the soak; sick then means halt and undo",
         %{envelope: env} do
      c = ctx(%{url(1) => {:unhealthy_after, 1}})
      me = self()

      assert {:error, :failed, report} =
               run(env, fleet(10), c,
                 health_url: "http://{host}/up",
                 health_timeout_ms: 0,
                 soak_ms: 600_000,
                 sleep: fn ms -> send(me, {:slept, ms}) end
               )

      assert_received {:slept, 600_000}
      assert report.halted == :soak
      assert statuses(report)[url(1)] == :rolled_back
      assert report.counts[:not_started] == 9
    end
  end

  describe "rollback" do
    test "--no-rollback leaves the done targets on the release", %{envelope: env} do
      c = ctx(%{url(4) => :refuse_deploy})
      assert {:error, :failed, report} = run(env, fleet(6), c, rollback: :none)
      assert statuses(report)[url(2)] == :deployed
      assert for({:rollback, _, _} <- Sim.events(c), do: 1) == []
    end

    test "a refused rollback is reported as needing attention", %{envelope: env} do
      c = ctx(%{url(2) => :rollback_refused, url(3) => :refuse_deploy})
      assert {:error, :failed, report} = run(env, fleet(4), c)
      assert statuses(report)[url(2)] == :rollback_failed
      assert url(2) in report.needs_attention
    end
  end

  describe "parse_targets/1" do
    test "URL, key=value metadata and health= fields, comments and blank lines" do
      text = """
      # the fleet
      https://a:4747
      https://b:4747 region=eu-west tier=canary    # any keys

      https://c:4747/ zone=us-1 health=https://c/healthz
      """

      assert {:ok,
              [
                %Target{url: "https://a:4747", metadata: %{}},
                %Target{
                  url: "https://b:4747",
                  metadata: %{"region" => "eu-west", "tier" => "canary"}
                },
                %Target{
                  url: "https://c:4747",
                  metadata: %{"zone" => "us-1"},
                  health: "https://c/healthz"
                }
              ]} = Fleet.parse_targets(text)
    end

    test "bad lines are named" do
      assert {:error, "line 2: " <> _} = Fleet.parse_targets("https://a:1\napp@host\n")
      assert {:error, "line 1: " <> _} = Fleet.parse_targets("https://a:1 colour")
      assert {:error, "line 1: " <> _} = Fleet.parse_targets("https://a:1 =red")
      assert {:error, "line 1: " <> _} = Fleet.parse_targets("https://a:1 colour=")
      assert {:error, "line 1: " <> _} = Fleet.parse_targets("https://a:1=eu")

      assert {:error, "https://a:1 is listed twice"} =
               Fleet.parse_targets("https://a:1\nhttps://a:1")
    end

    test "order/3: grouped by a metadata key, group_order first, then by first appearance" do
      ts =
        for {u, z} <- [a: "x", b: "y", c: "x", d: nil, e: "z"],
            do: %Target{url: "#{u}", metadata: if(z, do: %{"zone" => z}, else: %{})}

      assert Enum.map(Fleet.order(ts, nil), & &1.url) == ~w(a b c d e)
      assert Enum.map(Fleet.order(ts, "zone"), & &1.url) == ~w(a c b d e)
      assert Enum.map(Fleet.order(ts, "zone", ["z", "y"]), & &1.url) == ~w(e b a c d)
      assert Enum.map(Fleet.order(ts, "other"), & &1.url) == ~w(a b c d e)
    end
  end

  test "an envelope that is not a deploy is a usage error" do
    rb = Hotcode.Envelope.build_rollback(audience: "test", target_version: "2")
    assert {:error, :usage, %{message: msg}} = run(rb, fleet(2), ctx())
    assert msg =~ "rollback"
  end
end
