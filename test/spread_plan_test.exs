defmodule Hotcode.SpreadPlanTest do
  @moduledoc """
  The state machine of the spread (`Hotcode.Spread.Plan.decide/4`) on hand-made views: what one
  node does for every combination that matters, without any process.
  """
  use ExUnit.Case, async: true

  alias Hotcode.Spread.{Plan, Policy}

  @policy Policy.normalize(%{
            "canary" => 1,
            "soak_ms" => 10_000,
            "success" => 0.9,
            "halt_failures" => 2,
            "spread" => %{"max_unavailable_pct" => 50, "group_by" => "region"}
          })

  # a row: on "2" (the release, seq 2) or on "1"
  # `region` goes into the node's metadata, the key the policy groups by
  defp row(version, region, meta \\ nil, opts \\ []) do
    head =
      if version == "2",
        do: %{
          version: "2",
          seq: 2,
          rollout: Keyword.get(opts, :policy, @policy),
          auto_rollback: opts[:auto_rollback],
          applied_at: 0
        },
        else: %{version: "1", seq: 1, rollout: nil}

    %{
      status: Keyword.get(opts, :status, :up),
      version: version,
      releases: if(version == "2", do: ["2", "1"], else: ["1"]),
      head: head,
      required: [],
      metadata: if(region, do: %{"region" => region}, else: %{}),
      spread: meta
    }
  end

  defp meta(role, stage, extra \\ %{}),
    do: Map.merge(%{version: "2", seq: 2, role: role, stage: stage}, extra)

  defp local(overrides \\ %{}) do
    Map.merge(
      %{
        rel: {"2", 2},
        release: nil,
        role: :pending,
        stage: :idle,
        halted: nil,
        promote_signed: false,
        samples: [],
        soak_from: nil,
        busy: false,
        next_at: 0,
        undo_attempts: 0
      },
      overrides
    )
  end

  test "no release with a policy: nothing to do" do
    rows = [{:a, row("1", "r")}, {:b, row("1", "r")}]
    assert Plan.decide(:a, rows, local(%{rel: nil}), 0) == :none

    # a release without a policy is never spread
    rows = [{:a, row("2", "r", nil, policy: nil)}, {:b, row("1", "r")}]
    assert Plan.release(rows) == nil
  end

  test "a fork is never spread" do
    fork = %{row("2", "r") | version: "3", releases: ["3", "1"]}
    rows = [{:a, row("2", "r")}, {:b, fork}, {:c, row("1", "r")}]
    assert Plan.release(rows) == nil
  end

  test "a new release resets the local state" do
    rows = [{:a, row("2", "r")}, {:b, row("1", "r")}]

    assert {:reset, %{version: "2", seq: 2, policy: @policy}} =
             Plan.decide(:b, rows, local(%{rel: nil}), 0)
  end

  describe "the canary" do
    test "a node that runs it with no role becomes a canary, unless it is already promoted" do
      rows = [{:a, row("2", "r")}, {:b, row("1", "r")}]
      assert Plan.decide(:a, rows, local(), 0) == {:become, :canary}

      rows = [{:a, row("2", "r")}, {:s, row("2", "r", meta(:spreader, :live))}]
      assert Plan.decide(:a, rows, local(), 0) == {:become, :upgraded}
    end

    test "soaks, then passes with enough good samples, or halts at the deadline" do
      rows = [{:a, row("2", "r", meta(:canary, :soaking))}, {:b, row("1", "r")}]
      soaking = local(%{role: :canary, stage: :soaking, soak_from: 0})

      good = for t <- 0..10_000//1_000, do: {t, 1.0}
      assert Plan.decide(:a, rows, %{soaking | samples: good}, 5_000) == :sample
      assert {:canary_passed, 1.0} = Plan.decide(:a, rows, %{soaking | samples: good}, 10_000)

      bad = for t <- 0..20_000//1_000, do: {t, if(rem(t, 2000) == 0, do: 0.0, else: 1.0)}
      assert Plan.decide(:a, rows, %{soaking | samples: bad}, 10_000) == :sample
      # deadline_ms defaults to 2 x soak_ms
      assert {:halt, {:canary_failed, ratio}} =
               Plan.decide(:a, rows, %{soaking | samples: bad}, 20_000)

      assert ratio < 0.9
    end

    test "promotes when every reachable canary passed, never over one still soaking" do
      passed = local(%{role: :canary, stage: :passed})

      rows = [
        {:a, row("2", "r", meta(:canary, :passed))},
        {:c, row("2", "r", meta(:canary, :soaking))},
        {:b, row("1", "r")}
      ]

      assert Plan.decide(:a, rows, passed, 0) == :idle

      rows = List.keyreplace(rows, :c, 0, {:c, row("2", "r", meta(:canary, :passed))})
      assert Plan.decide(:a, rows, passed, 0) == :promote

      # a canary that went away does not hold the others back
      rows =
        List.keyreplace(rows, :c, 0, {:c, row("2", "r", meta(:canary, :soaking), status: :down)})

      assert Plan.decide(:a, rows, passed, 0) == :promote
    end

    test "with min_canaries, one canary passing is not enough" do
      p = %{@policy | min_canaries: 2}
      rows = [{:a, row("2", "r", meta(:canary, :passed), policy: p)}, {:b, row("1", "r")}]
      assert Plan.decide(:a, rows, local(%{role: :canary, stage: :passed}), 0) == :idle
    end

    test "require_promote waits for the signed promote" do
      p = %{@policy | require_promote: true}
      rows = [{:a, row("2", "r", meta(:canary, :passed), policy: p)}, {:b, row("1", "r")}]
      passed = local(%{role: :canary, stage: :passed})
      assert Plan.decide(:a, rows, passed, 0) == :idle
      assert Plan.decide(:a, rows, %{passed | promote_signed: true}, 0) == :promote
    end
  end

  describe "a pending node" do
    test "waits for a spreader" do
      rows = [{:a, row("2", "r", meta(:canary, :soaking))}, {:b, row("1", "r")}]
      assert Plan.decide(:b, rows, local(), 0) == {:wait, :not_promoted}
    end

    test "pulls from a spreader, its own group first" do
      rows = [
        {:s1, row("2", "r1", meta(:spreader, :live))},
        {:u2, row("2", "r2", meta(:upgraded, :live))},
        {:c, row("2", "r2", meta(:canary, :soaking))},
        {:b, row("1", "r2")}
      ]

      p = %{@policy | order: :any}

      rows =
        Enum.map(rows, fn {n, r} ->
          {n, put_in(r, [:head], %{r.head | rollout: if(r.version == "2", do: p)})}
        end)

      assert {:pull, [:u2], %{key: {:group, "region", "r2"}, cap: 1}} =
               Plan.decide(:b, rows, local(), 0)

      # no spreader in its group yet: any group's
      rows = List.delete(rows, List.keyfind(rows, :u2, 0))
      assert {:pull, [:s1], _} = Plan.decide(:b, rows, local(), 0)
    end

    test "never pulls again once it has done so itself (its own row may lag)" do
      rows = [{:s, row("2", "r", meta(:spreader, :live))}, {:b, row("1", "r")}]
      assert Plan.decide(:b, rows, local(%{role: :upgraded, stage: :live}), 0) == :idle
      assert Plan.decide(:b, rows, local(%{busy: true}), 0) == :idle
      assert Plan.decide(:b, rows, local(%{role: :failed}), 0) == :idle
    end

    test "waits for its group's turn: the canaries' group first, then by value" do
      rows = [
        {:s, row("2", "r2", meta(:spreader, :live))},
        {:p2, row("1", "r2")},
        {:p1, row("1", "r1")}
      ]

      # r2 has the spreader: it goes first; r1 waits until every reachable node of r2 has it
      assert {:pull, _, _} = Plan.decide(:p2, rows, local(), 0)
      assert Plan.decide(:p1, rows, local(), 0) == {:wait, :group_order}

      rows = List.keyreplace(rows, :p2, 0, {:p2, row("1", "r2", meta(:failed, :idle))})
      assert {:pull, _, _} = Plan.decide(:p1, rows, local(), 0)
    end

    test "without group_by there is one group: no turns, one cluster-wide cap, any source" do
      p = %{@policy | group_by: nil}

      with_p = fn {n, r} ->
        {n, put_in(r, [:head], %{r.head | rollout: if(r.version == "2", do: p)})}
      end

      rows =
        Enum.map(
          [
            {:s, row("2", "r2", meta(:spreader, :live))},
            {:u, row("1", "r2", meta(:pending, :upgrading))},
            {:p1, row("1", "r1")},
            {:p3, row("1", nil)}
          ],
          with_p
        )

      # r1 does not wait for r2: 50% of 4 is 2, one taken
      assert {:pull, [:s], %{key: :cluster, cap: 2, busy: 1}} = Plan.decide(:p1, rows, local(), 0)
      assert {:pull, [:s], %{key: :cluster}} = Plan.decide(:p3, rows, local(), 0)
    end

    test "groups by whatever metadata key the policy names" do
      p = %{@policy | group_by: "tier", order: :any}

      zoned = fn {n, r}, tier ->
        r = %{r | metadata: Map.put(r.metadata, "tier", tier)}
        {n, put_in(r, [:head], %{r.head | rollout: if(r.version == "2", do: p)})}
      end

      rows = [
        zoned.({:s1, row("2", "r1", meta(:spreader, :live))}, "edge"),
        zoned.({:s2, row("2", "r1", meta(:upgraded, :live))}, "core"),
        zoned.({:b, row("1", "r1")}, "core"),
        zoned.({:c, row("1", "r1")}, "edge")
      ]

      assert {:pull, [:s2], %{key: {:group, "tier", "core"}}} = Plan.decide(:b, rows, local(), 0)
      assert {:pull, [:s1], %{key: {:group, "tier", "edge"}}} = Plan.decide(:c, rows, local(), 0)
    end

    test "nodes without the group_by key form one group of their own, which goes last" do
      rows = [
        {:s, row("2", "r1", meta(:spreader, :live))},
        {:bare, row("1", nil)},
        {:p2, row("1", "r2")}
      ]

      # r1 (the spreader's) is done; r2 goes before the nodes with no "region" at all
      assert {:pull, [:s], %{key: {:group, "region", "r2"}}} = Plan.decide(:p2, rows, local(), 0)
      assert Plan.decide(:bare, rows, local(), 0) == {:wait, :group_order}

      rows = List.keyreplace(rows, :p2, 0, {:p2, row("2", "r2", meta(:upgraded, :live))})

      assert {:pull, sources, %{key: {:group, "region", nil}, nodes: [:bare]}} =
               Plan.decide(:bare, rows, local(), 0)

      assert Enum.sort(sources) == [:p2, :s]
    end

    test "a group's majority counts only its own nodes, the keyless group included" do
      rows = [
        {:s, row("2", "r1", meta(:spreader, :live))},
        {:bare, row("1", nil)},
        {:gone, row("1", nil, nil, status: :down)},
        {:gone2, row("1", nil, nil, status: :down)}
      ]

      p = %{@policy | order: :any}

      rows =
        Enum.map(rows, fn {n, r} ->
          {n, put_in(r, [:head], %{r.head | rollout: if(r.version == "2", do: p)})}
        end)

      # 1 of the 3 nodes without a region is reachable: no majority there, whatever r1 says
      assert Plan.decide(:bare, rows, local(), 0) == {:wait, :minority}
    end

    test "waits while its group is at the cap" do
      # 50% of a region of 4: 2 at once
      rows = [
        {:s, row("2", "r", meta(:spreader, :live))},
        {:u1, row("1", "r", meta(:pending, :upgrading))},
        {:u2, row("1", "r", meta(:pending, :upgrading))},
        {:b, row("1", "r")}
      ]

      assert Plan.decide(:b, rows, local(), 0) == {:wait, :cap}

      rows = List.keyreplace(rows, :u2, 0, {:u2, row("2", "r", meta(:upgraded, :live))})
      assert {:pull, _, %{busy: 1, cap: 2}} = Plan.decide(:b, rows, local(), 0)
    end

    test "waits for its backoff" do
      rows = [{:s, row("2", "r", meta(:spreader, :live))}, {:b, row("1", "r")}]
      assert Plan.decide(:b, rows, local(%{next_at: 1_000}), 500) == {:wait, :backoff}
    end
  end

  describe "halting" do
    test "halt_failures failed nodes halt it, for everyone" do
      rows = [
        {:s, row("2", "r", meta(:spreader, :live))},
        {:f1, row("1", "r", meta(:failed, :idle))},
        {:f2, row("1", "r", meta(:failed, :idle), status: :down)},
        {:b, row("1", "r")}
      ]

      assert Plan.decide(:b, rows, local(), 0) == {:halt, {:failures, 2, 2}}
      assert Plan.decide(:s, rows, local(%{role: :spreader}), 0) == {:halt, {:failures, 2, 2}}
      # halted: nothing more, ever, for this release
      assert Plan.decide(:b, rows, local(%{halted: :x}), 0) == :idle
    end

    test "one node saying it halted halts it" do
      rows = [
        {:a, row("2", "r", meta(:canary, :halted, %{reason: "canary_failed"}))},
        {:b, row("1", "r")}
      ]

      assert Plan.decide(:b, rows, local(), 0) == {:halt, "canary_failed"}
    end

    test "only a release with a signed auto_rollback is undone, by the lowest holder, with a majority" do
      ar = %{after_ms: 1_000, attempts: nil}

      rows = [
        {:a, row("2", "r", meta(:spreader, :halted), auto_rollback: ar)},
        {:c, row("2", "r", meta(:upgraded, :halted), auto_rollback: ar)},
        {:b, row("1", "r", meta(:failed, :idle))}
      ]

      halted = local(%{halted: :x, role: :spreader})

      assert {:undo, %{version: "2", ahead: [:a, :c], behind: [:b]}} =
               Plan.decide(:a, rows, halted, 5_000)

      # not the coordinator
      assert Plan.decide(:c, rows, halted, 5_000) == :idle
      # at once: the signed after_ms (1 s here) is the deadman's clock, not the halt's
      assert {:undo, _} = Plan.decide(:a, rows, halted, 0)
      # no policy: an operator decides
      no_ar = Enum.map(rows, fn {n, r} -> {n, put_in(r, [:head, :auto_rollback], nil)} end)
      assert Plan.decide(:a, no_ar, halted, 5_000) == :idle

      # a minority, or a holder it cannot reach: nothing
      down = for n <- [:x, :y, :w], do: {n, row("1", "r", nil, status: :down)}
      assert {:no, :quorum} = Plan.undo_plan(:a, rows ++ down, halted, 5_000, Plan.release(rows))

      cut = rows ++ [{:z, row("2", "r", nil, status: :down, auto_rollback: ar)}]

      assert {:no, :holder_unreachable} =
               Plan.undo_plan(:a, cut, halted, 5_000, Plan.release(rows))
    end
  end

  describe "push" do
    test "a node that asked for a push waits for it, and its designated pusher pushes" do
      rows = [
        {:s1, row("2", "r", meta(:spreader, :live))},
        {:s2, row("2", "r", meta(:upgraded, :live))},
        {:b, row("1", "r", meta(:pending, :waiting, %{push: true}))},
        {:c, row("1", "r")}
      ]

      assert Plan.decide(:b, rows, local(%{wants_push: true}), 0) == {:wait, :push}

      # exactly one of the sources is b's pusher
      pushes =
        for n <- [:s1, :s2],
            match?(
              {:push, :b, _},
              Plan.decide(n, rows, local(%{role: :spreader, stage: :live}), 0)
            ),
            do: n

      assert length(pushes) == 1

      # not over the cap of b's region (50% of 7: 3, all taken), not before push_next_at
      [pusher] = pushes
      spreader = local(%{role: :spreader, stage: :live})

      full =
        rows ++
          [
            {:u1, row("1", "r", meta(:pending, :upgrading))},
            {:u2, row("1", "r", meta(:pending, :upgrading))},
            {:u3, row("1", "r", meta(:pending, :upgrading))}
          ]

      refute match?({:push, _, _}, Plan.decide(pusher, full, spreader, 0))
      assert Plan.decide(pusher, rows, Map.put(spreader, :push_next_at, 100), 50) == :idle
    end

    test "nobody pushes into a halted release" do
      rows = [
        {:s, row("2", "r", meta(:spreader, :live))},
        {:f1, row("1", "r", meta(:failed, :idle))},
        {:f2, row("1", "r", meta(:failed, :idle))},
        {:b, row("1", "r", meta(:pending, :waiting, %{push: true}))}
      ]

      assert {:halt, _} = Plan.decide(:s, rows, local(%{role: :spreader, stage: :live}), 0)
    end
  end

  describe "resume" do
    test "failures and halts said before the resume no longer count; later ones do" do
      rows = [
        {:s, row("2", "r", meta(:spreader, :live))},
        {:f1, row("1", "r", meta(:failed, :idle, %{epoch: 0}))},
        {:f2, row("1", "r", meta(:failed, :idle, %{epoch: 0}))},
        {:h, row("1", "r", meta(:pending, :halted, %{epoch: 0, reason: "x"}))},
        {:b, row("1", "r")}
      ]

      rel = Plan.release(rows)
      assert Plan.summary(rows, rel, 0).halted == {:failures, 2, 2}
      assert Plan.summary(rows, rel, 7).halted == nil
      assert {:pull, _, _} = Plan.decide(:b, rows, local(%{epoch: 7}), 0)

      again =
        List.keyreplace(rows, :f1, 0, {:f1, row("1", "r", meta(:failed, :idle, %{epoch: 7}))})

      again =
        List.keyreplace(again, :f2, 0, {:f2, row("1", "r", meta(:failed, :idle, %{epoch: 7}))})

      assert Plan.summary(again, rel, 7).halted == {:failures, 2, 2}
    end
  end

  test "a partition: only a side that sees a strict majority of its group starts upgrades" do
    rows = [
      {:s, row("2", "r", meta(:spreader, :live))},
      {:b, row("1", "r")},
      {:x, row("1", "r", nil, status: :down)},
      {:y, row("1", "r", nil, status: :down)}
    ]

    # 2 of 4 reachable: not a majority, so b waits even with a source and a free slot
    assert Plan.decide(:b, rows, local(), 0) == {:wait, :minority}

    rows = List.keyreplace(rows, :y, 0, {:y, row("1", "r")})
    assert {:pull, _, _} = Plan.decide(:b, rows, local(), 0)

    # another group's nodes do not count for this group's majority
    other = for n <- [:o1, :o2, :o3], do: {n, row("1", "q", nil, status: :down)}
    assert {:pull, _, _} = Plan.decide(:b, rows ++ other, local(), 0)
  end

  test "a newer release built on the last one supersedes it; the old one's failures do not carry over" do
    # A = "2" halted with two failures; B = "3", built on "2", is at the head now
    b_head = %{version: "3", seq: 3, rollout: @policy, auto_rollback: nil, applied_at: 0}

    b = %{
      row("2", "r", meta(:spreader, :live))
      | version: "3",
        releases: ["3", "2", "1"],
        head: b_head
    }

    rows = [
      {:a, b},
      {:f1, row("1", "r", meta(:failed, :idle))},
      {:f2, row("1", "r", meta(:failed, :halted, %{reason: "failures"}))},
      {:p, row("2", "r", meta(:upgraded, :halted))}
    ]

    assert %{version: "3", seq: 3} = rel = Plan.release(rows)
    sum = Plan.summary(rows, rel)
    assert sum.halted == nil and sum.failed == []
    assert {:reset, %{version: "3"}} = Plan.decide(:f1, rows, local(), 0)
  end

  test "done: every reachable node runs it or failed" do
    rows = [
      {:a, row("2", "r", meta(:spreader, :live))},
      {:b, row("2", "r", meta(:upgraded, :live))},
      {:f, row("1", "r", meta(:failed, :idle))},
      {:d, row("1", "r", nil, status: :down)}
    ]

    assert Plan.decide(:a, rows, local(%{role: :spreader, stage: :live}), 0) == :done
    assert Plan.decide(:a, rows, local(%{role: :spreader, stage: :done}), 0) == :idle
  end
end
