defmodule Hotcode.SpreadSimTest do
  @moduledoc """
  The spread at the size it is meant for, SIMULATED: 200 nodes in 5 regions, no BEAMs. Every
  decision is the real one (`Hotcode.Spread.Plan.decide/4`); the clock, the view's delay, the
  transport, the locks and the loader are the simulation's (see `Hotcode.SpreadSim`). What these
  tests show is that the rules converge, keep the caps, halt, and spread the work; that a real
  node carries the rules out is what the `:peer` tests in `cluster_spread_test.exs` show.
  """
  use ExUnit.Case, async: true

  alias Hotcode.SpreadSim

  @moduletag timeout: 300_000

  @policy %{
    "canary" => 2,
    "soak_ms" => 30_000,
    "success" => 0.99,
    "halt_failures" => 3,
    "spread" => %{"fanout" => 4, "max_unavailable_pct" => 10}
  }

  # nodes whose health check fails after the deploy: n007, n012, n017, n022 are all in r1
  @bad_r1 [:n007, :n012, :n017, :n022]

  defp canaries(r), do: for({_at, :promoted, n} <- r.events, do: n)

  defp non_canary_max(r, key) do
    c = canaries(r)

    r.per_node
    |> Enum.reject(fn {n, _} -> n in c end)
    |> Enum.map(fn {_, x} -> x[key] end)
    |> Enum.max()
  end

  describe "200 nodes, 5 regions, region by region (the default)" do
    setup do
      %{r: SpreadSim.run(@policy)}
    end

    test "every node ends on the release, after the canaries' soak", %{r: r} do
      assert r.outcome == :done
      assert r.on_v2 == 200
      assert r.failed == []
      # nobody pulls before the canaries promoted, and they promote after soak_ms
      assert r.promoted_at >= 30_000
      assert r.first_infection_at > r.promoted_at
      # under the bounded rates: 40 nodes a region, 4 at once, 2 to 4 s each, 5 regions in turn
      assert r.done_at < 400_000
    end

    test "no region ever has more than max_unavailable_pct upgrading", %{r: r} do
      # 10% of 40 nodes
      for {_region, max} <- r.max_upgrading, do: assert(max <= 4)
      assert map_size(r.max_upgrading) == 5
    end

    test "regions go one after the other, the canaries' region first", %{r: r} do
      first_in =
        for {at, :infected, n} <- r.events, reduce: %{} do
          acc -> Map.put_new(acc, r.regions[n], at)
        end

      last_in =
        for {at, :infected, n} <- r.events, reduce: %{} do
          acc -> Map.put(acc, r.regions[n], at)
        end

      order = first_in |> Enum.sort_by(&elem(&1, 1)) |> Enum.map(&elem(&1, 0))
      assert hd(order) == "r0"

      # each region starts after the one before it has finished
      for [a, b] <- Enum.chunk_every(order, 2, 1, :discard) do
        assert first_in[b] >= last_in[a], "#{b} started before #{a} finished"
      end
    end

    test "no node does work in proportion to the cluster", %{r: r} do
      # envelopes served by the busiest node: a handful, not N
      assert r.max.served <= 20
      # serve calls a node made (busy answers included), and slot attempts
      assert r.max.fetches <= 10
      assert r.max.lock_tries <= 40
      # metadata updates: a pending node says pending, upgrading, upgraded, done
      assert non_canary_max(r, :publishes) <= 6
      # a canary also publishes each health sample: soak_ms / sample_ms of them
      assert r.max.publishes <= 40
      # every node but the canaries pulled exactly once, from someone
      assert r.total.served == 198
    end
  end

  test "order: :any runs the regions in parallel, much sooner, with the same caps" do
    rbr = SpreadSim.run(@policy)
    any = SpreadSim.run(put_in(@policy, ["spread", "order"], "any"))

    assert any.outcome == :done and any.on_v2 == 200
    assert any.done_at < div(rbr.done_at, 2)
    for {_region, max} <- any.max_upgrading, do: assert(max <= 4)
    # every pending node is eligible at once, so sources answer busy; the fanout holds
    assert any.max.served <= 20
  end

  test "a cluster-wide cap (per_region: false) holds across regions" do
    policy =
      put_in(@policy, ["spread"], %{
        "fanout" => 4,
        "max_unavailable_pct" => 5,
        "per_region" => false,
        "order" => "any"
      })

    r = SpreadSim.run(policy)
    assert r.outcome == :done
    # 5% of 200 nodes, all regions together
    assert r.max_upgrading |> Map.values() |> Enum.sum() <= 10 * 5
    assert Enum.max(Map.values(r.max_upgrading)) <= 10
  end

  describe "failures" do
    test "halt_failures failed nodes halt the spread: nobody starts a pull after it" do
      r = SpreadSim.run(@policy, bad: @bad_r1)

      assert r.outcome == :halted
      assert length(r.failed) >= 3
      # the halt is seen within the view's delay: at most what was already starting may start
      assert r.started_after_halt <= 4
      # region r0 finished, r1 stopped part way, r2..r4 never started
      on = for {_at, :infected, n} <- r.events, do: r.regions[n]
      assert "r0" in on
      refute Enum.any?(on, &(&1 in ["r2", "r3", "r4"]))
      assert r.on_v2 < 200
    end

    test "a halted release with a signed auto_rollback is undone by one coordinator, at once" do
      # after_ms is the deadman's deadline; a halt does not wait for it
      ar = %{after_ms: 600_000, attempts: nil}
      r = SpreadSim.run(@policy, bad: @bad_r1, auto_rollback: ar)

      assert r.outcome == :halted
      assert r.on_v2 == 0
      assert [{at, _one}] = for({at, :undo, n} <- r.events, do: {at, n})
      # as soon as the pulls already running ended (the undo needs their roll locks)
      assert at - r.halted_at < 10_000
    end

    test "a canary that is not healthy halts before anyone else pulls" do
      # n001 is the first canary (region r0)
      r = SpreadSim.run(@policy, bad: [:n001])

      assert r.outcome == :halted
      assert r.first_infection_at == nil
      # the two canaries still run it (no auto_rollback in this policy): an operator decides
      assert r.on_v2 == 2
    end
  end

  test "nodes that cannot pull are pushed to, under the same caps, by one pusher each" do
    # every tenth node (20 of 200, in every region) never reaches a source
    no_pull =
      for i <- 1..200,
          rem(i, 10) == 5,
          do: :"n#{String.pad_leading(Integer.to_string(i), 3, "0")}"

    r = SpreadSim.run(@policy, no_pull: no_pull)

    assert r.outcome == :done and r.on_v2 == 200
    pushed = for {_at, :pushed, n} <- r.events, do: n
    assert Enum.sort(pushed) == Enum.sort(no_pull)
    for {_region, max} <- r.max_upgrading, do: assert(max <= 4)
    # each was pushed once, by its designated pusher; a pusher's share stays small
    assert r.total.pushes == 20
    assert r.max.pushes <= 4
  end

  test "what grows with the cluster: metadata fan-out and the undo's lock, not per-node work" do
    policy = put_in(@policy, ["spread", "order"], "any")
    ar = %{after_ms: 600_000, attempts: nil}

    for n <- [50, 100, 200] do
      r = SpreadSim.run(policy, nodes: n)
      canaries = for {_, :promoted, c} <- r.events, do: c

      pubs =
        for {node, c} <- r.per_node, node not in canaries, uniq: true, do: c.publishes

      # every pending node: pending, upgrading, upgraded; each delivered to the n - 1 others
      assert pubs == [3]
      assert r.messages.metadata_per_node_max <= 40 * (n - 1)

      u = SpreadSim.run(@policy, nodes: n, bad: @bad_r1, auto_rollback: ar)
      assert u.on_v2 == 0
      # one lock over every node; one call per holder, 8 at a time
      assert u.undo.lock_participants == n
      assert u.undo.rounds == div(u.undo.holder_calls + 7, 8)
    end
  end

  test "the busiest node's share does not grow with the cluster" do
    small = SpreadSim.run(@policy, nodes: 100)
    large = SpreadSim.run(@policy, nodes: 200)

    assert small.outcome == :done and large.outcome == :done
    # twice the nodes: the busiest node serves and fetches about as much
    assert large.max.served <= small.max.served + 8
    assert large.max.fetches <= small.max.fetches + 4
    assert non_canary_max(large, :publishes) == non_canary_max(small, :publishes)
  end
end
