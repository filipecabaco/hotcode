defmodule Hotcode.Spread.Plan do
  @moduledoc """
  The decisions of the spread, as pure functions of one node's view of the cluster: no process,
  no clock, no network. `Hotcode.Spread` calls `decide/4` on every tick with the rows of its
  `Hotcode.Cluster.Members` table and carries out what it answers; the simulation in the test
  suite (200 nodes, no BEAMs) calls the same function with simulated rows and a simulated clock.

  A row is `{node, %{status: :up | :down | :unreachable, version:, releases:, head:,
  metadata:, spread:}}`, where `head` is the signed patch on top of the node's stack (with its `rollout`
  policy, `seq`, `auto_rollback`, `applied_at`) and `spread` what the node says about the release
  it works on: `%{version:, seq:, role:, stage:, health:, canary:, reason:, updated_at:}`.

  The local state of the deciding node is a map with `rel` (`{version, seq}` it works on),
  `role`, `stage`, `halted`, `promote_signed`, `samples` (`[{at_ms, weight}]`, canary health),
  `soak_from`, `busy` (a pull or an undo in flight), `next_at`, `undo_attempts`.
  """

  alias Hotcode.Spread.Policy

  @sources [:spreader, :upgraded]

  @doc """
  The release being spread: the head of the reachable nodes' lineage when its signed statement
  carries a rollout policy, as `%{version:, seq:, policy:, auto_rollback:}`, else `nil` (no
  release, a release without a policy, or a fork, which is never spread).

  The policy is what the rows say, and a row is only what its node says. `me` (the deciding
  node) takes the policy from its own row when it runs the release: that entry is the one its
  own loader verified. When the rows that report the same `{version, seq}` do not all carry the
  same policy and `auto_rollback`, the release carries `conflict: [node]` (every node reporting
  it) and `summary/3` reports it halted, `{:policy_conflict, nodes}`: a node that forges its
  row can stop a spread, as it could already by saying it halted, but cannot widen its policy.
  """
  def release(rows, me \\ nil),
    do: rows |> Hotcode.Cluster.Members.lineage_of() |> release_of(rows, me)

  defp release_of(%{state: state, head: head}, rows, me)
       when state in [:behind, :converged] and head != nil,
       do: rows |> Enum.flat_map(&policy_head(&1, head)) |> chosen(me)

  defp release_of(_lin, _rows, _me), do: nil

  defp chosen([], _me), do: nil

  defp chosen([{_n, first} | _] = heads, me) do
    rel = heads |> List.keyfind(me, 0, {me, first}) |> elem(1)
    same = for {n, h} <- heads, {h.version, h.seq} == {rel.version, rel.seq}, do: {n, h}

    if Enum.all?(same, fn {_n, h} -> signed_part(h) == signed_part(rel) end),
      do: rel,
      else: Map.put(rel, :conflict, same |> Enum.map(&elem(&1, 0)) |> Enum.sort())
  end

  defp signed_part(h), do: {h.policy, h.auto_rollback}

  # the head's entry on a reachable node, when its signed statement carries a rollout policy
  defp policy_head({n, %{status: :up} = r}, head) do
    case Map.get(r, :head) do
      %{version: ^head, seq: seq, rollout: %{} = policy} = h ->
        [{n, %{version: head, seq: seq, policy: policy, auto_rollback: h[:auto_rollback]}}]

      _ ->
        []
    end
  end

  defp policy_head(_row, _head), do: []

  @doc "The role a row says it has for `rel` (`:pending` when it says nothing about it)."
  def role_of(row, %{version: _, seq: _} = rel), do: said_role(Map.get(row, :spread), row, rel)

  defp said_role(%{version: v, seq: s, role: role}, _row, %{version: v, seq: s}) when role != nil,
    do: role

  defp said_role(_spread, row, %{version: v}) when row.version == v, do: :holder
  defp said_role(_spread, _row, _rel), do: :pending

  def stage_of(row, %{version: v, seq: s}) do
    case Map.get(row, :spread) do
      %{version: ^v, seq: ^s, stage: stage} -> stage
      _ -> nil
    end
  end

  @doc "The metadata a row says its node has (`%{}` when none)."
  def metadata_of(row), do: Map.get(row, :metadata) || %{}

  @doc """
  The group of a row under `policy`: the value of its metadata key `group_by` (`nil` for a node
  without that key: those nodes form one group), or `:cluster` when the policy groups nothing
  (also a policy normalized by a build that had no `group_by`: it does not crash the tick).
  """
  def group_of(row, policy) do
    case Map.get(policy, :group_by) do
      nil -> :cluster
      key -> Map.get(metadata_of(row), key)
    end
  end

  defp epoch_of(row), do: (Map.get(row, :spread) || %{}) |> Map.get(:epoch, 0)

  @doc """
  What every node can tell from the rows about `rel`: `%{up:, holders:, failed:, upgrading:,
  wants_push:, passed_canaries:, soaking_canaries:, promoted?:, done?:, halted:, known:}`.

  `epoch` is the `seq` of the last signed resume this node applied to the release (0: none):
  failures and halts said before it do not count toward a halt any more. A row's epoch is what
  its node says: once this node has verified a resume, only failures and halts said under THAT
  resume count, so a row claiming an epoch this node never verified (a forged one far in the
  future, say) cannot keep the release halted past it.

  A release whose rows disagree about its policy (`release/2`, `conflict`) is halted:
  `{:policy_conflict, nodes}`.
  """
  def summary(rows, rel, epoch \\ 0) do
    up = for {n, %{status: :up} = r} <- rows, do: {n, r}
    holders = for {n, r} <- up, r.version == rel.version, do: n
    failed = for {n, r} <- rows, role_of(r, rel) == :failed, do: n

    wants_push =
      for {n, r} <- up,
          role_of(r, rel) == :pending,
          stage_of(r, rel) != :upgrading,
          match?(%{push: true}, Map.get(r, :spread)),
          do: n

    upgrading = for {n, r} <- up, stage_of(r, rel) == :upgrading, do: n
    passed = for {n, r} <- up, r.version == rel.version, passed?(r, rel), do: n

    # reachable canaries without a verdict yet: none of them may be overruled by another passing
    soaking = for {n, r} <- up, soaking?(r, rel), do: n

    %{
      up: up,
      holders: holders,
      failed: failed,
      upgrading: upgrading,
      wants_push: wants_push,
      passed_canaries: passed,
      soaking_canaries: soaking,
      promoted?: Enum.any?(up, fn {_n, r} -> source?(r, rel) end),
      done?: done?(up, upgrading, MapSet.new(failed), rel),
      halted: conflict_halt(rel) || halt_of(rows, rel, epoch),
      known: length(rows)
    }
  end

  defp conflict_halt(%{conflict: [_ | _] = nodes}), do: {:policy_conflict, nodes}
  defp conflict_halt(_rel), do: nil

  defp halt_of(rows, rel, epoch) do
    # the failures that count toward the halt: said since the last resume
    failed_now =
      Enum.count(rows, fn {_n, r} ->
        role_of(r, rel) == :failed and since_resume?(epoch_of(r), epoch)
      end)

    said_halted = Enum.find_value(rows, fn {_n, r} -> said_halted(r, rel, epoch) end)
    halted(failed_now, Policy.halt_limit(rel.policy, length(rows)), said_halted)
  end

  # before any resume (0) everything a node said counts; after one, what was said under it
  defp since_resume?(_said, 0), do: true
  defp since_resume?(said, epoch), do: said == epoch

  # a canary that passed, or one that already promoted itself
  defp passed?(r, rel), do: passed_role?(role_of(r, rel), r, rel)

  defp passed_role?(:spreader, _r, _rel), do: true
  defp passed_role?(:canary, r, rel), do: stage_of(r, rel) == :passed
  defp passed_role?(_role, _r, _rel), do: false

  defp soaking?(r, rel), do: role_of(r, rel) == :canary and stage_of(r, rel) in [nil, :soaking]

  # runs the release and serves it
  defp source?(r, rel), do: r.version == rel.version and role_of(r, rel) in @sources

  # what a node said about the release: halted (since the last resume), with its reason
  defp said_halted(r, rel, epoch), do: halt_said(Map.get(r, :spread), rel, epoch)

  defp halt_said(%{version: v, seq: s, stage: :halted} = m, rel, epoch)
       when v == rel.version and s == rel.seq do
    if since_resume?(Map.get(m, :epoch, 0), epoch), do: Map.get(m, :reason) || :halted
  end

  defp halt_said(_spread, _rel, _epoch), do: nil

  # what every node can count for itself first; else what one said (a canary's deadline)
  defp halted(failed_now, limit, _said_halted) when failed_now >= limit,
    do: {:failures, failed_now, limit}

  defp halted(_failed_now, _limit, said_halted), do: said_halted

  # a node still in its health gate runs the release but may yet roll it back: not done
  defp done?([], _upgrading, _failed_set, _rel), do: false
  defp done?(_up, [_ | _], _failed_set, _rel), do: false

  defp done?(up, [], failed_set, rel),
    do: Enum.all?(up, fn {n, r} -> r.version == rel.version or MapSet.member?(failed_set, n) end)

  @doc """
  The canary verdict from its health samples (`[{at_ms, weight}]`, weight 1.0 for a good
  sample, 0.0 for a bad one, or a ratio a `canary_check` returned): `:soaking`,
  `{:passed, ratio}` once `soak_ms` has passed and the samples of the last `soak_ms` reach
  `success`, or `{:halt, ratio}` when the `deadline_ms` passes first.
  """
  def verdict(samples, soak_from, now, policy) do
    elapsed = now - soak_from
    window = for {at, w} <- samples, at >= now - policy.soak_ms, do: w
    ratio = if window == [], do: nil, else: Enum.sum(window) / length(window)

    cond do
      elapsed >= policy.soak_ms and ratio != nil and ratio >= policy.success -> {:passed, ratio}
      elapsed >= policy.deadline_ms -> {:halt, ratio}
      true -> :soaking
    end
  end

  @doc """
  Whether `group`'s turn has come: always with `order: :any` (the default without `group_by`);
  with `:group_by_group` the groups run one after the other, the canaries' groups first, then the
  others by value (the group of nodes without the key last), and a group starts when every
  reachable node of the groups before it runs the release (past its health gate) or failed.
  """
  def group_turn?(group, rows, rel, sum) do
    if rel.policy.order == :any do
      true
    else
      failed = MapSet.new(sum.failed)
      g = &group_of(&1, rel.policy)

      first =
        for {_n, r} <- sum.up,
            role_of(r, rel) in [:canary, :spreader],
            uniq: true,
            do: g.(r)

      all = for({_n, r} <- rows, uniq: true, do: g.(r)) |> sort_groups()
      order = sort_groups(first) ++ (all -- first)
      before = Enum.take_while(order, &(&1 != group))

      upgrading = MapSet.new(sum.upgrading)

      # settled: runs it and passed its health gate, or failed
      Enum.all?(sum.up, fn {n, r} ->
        g.(r) not in before or MapSet.member?(failed, n) or
          (r.version == rel.version and not MapSet.member?(upgrading, n))
      end)
    end
  end

  # by value, the nodes without the key (`nil`) last
  defp sort_groups(groups), do: Enum.sort_by(groups, &{is_nil(&1), &1})

  @doc """
  The group whose cap applies to `me` (the nodes sharing its `group_by` value, or the whole
  cluster without `group_by`): `%{key:, nodes:, cap:, busy:}`, `busy` the nodes of the group that
  say they are upgrading. The cap is enforced by locks (`Hotcode.Spread`); this is what each node
  reads before it asks for one.
  """
  def slot(me, group, rel, sum) do
    nodes = for({n, r} <- sum.up, group_of(r, rel.policy) == group, do: n)

    %{
      key: slot_key(group, rel.policy),
      nodes: Enum.sort(nodes),
      cap: Policy.cap(rel.policy, length(nodes)),
      busy: Enum.count(sum.upgrading, &(&1 in nodes and &1 != me))
    }
  end

  defp slot_key(:cluster, _policy), do: :cluster
  defp slot_key(group, %{group_by: key}), do: {:group, key, group}

  @doc """
  Whether this node sees a strict majority of its cap's group (the nodes sharing its `group_by`
  value, or the cluster without `group_by`), counting every node the table knows in the group,
  reachable or not: two sides of a partition can never both see one, so the slots taken on each
  side add up to the cap at most. The same rule as the undo's quorum.
  """
  def group_majority?(group, rows, rel) do
    members = for {_n, r} <- rows, group_of(r, rel.policy) == group, do: r
    up = Enum.count(members, &(&1.status == :up))
    up * 2 > length(members)
  end

  @doc """
  The nodes `me` may pull `rel` from: reachable nodes that run it as `:spreader` or `:upgraded`,
  those of its own group first (all of them, when its group has none yet, or without
  `group_by`).
  """
  def sources(group, rel, sum) do
    all =
      for {n, r} <- sum.up,
          r.version == rel.version,
          role_of(r, rel) in @sources,
          do: {n, group_of(r, rel.policy)}

    case for({n, g} <- all, g == group, do: n) do
      [] -> Enum.map(all, &elem(&1, 0))
      local -> local
    end
  end

  @doc """
  What `me` does now. One of:

    * `:none`: no release is being spread (the local state stays, for the status)
    * `{:reset, rel}`: a release this node has not worked on: start over for it
    * `{:halt, reason}`: the release is halted (said by a node, or too many failures): stop
    * `{:become, :canary | :upgraded}`: this node runs the release and has no role yet
    * `:sample`: a canary soaking: take a health sample if one is due
    * `{:canary_passed, ratio}` / `{:halt, {:canary_failed, ratio}}`: the soak's verdict
    * `:promote`: enough canaries passed (and the signed promote, when the policy asks for one)
    * `{:pull, sources, slot}`: pull the release from one of `sources`, in a slot of `slot`
    * `{:wait, why}`: pending, and not now (`:not_promoted`, `:group_order`, `:cap`, ...)
    * `{:undo, plan}`: this node coordinates the signed undo of a halted release
    * `:done`: every reachable node runs it (or failed)
    * `:idle`
  """
  def decide(me, rows, local, now), do: decide_release(release(rows, me), me, rows, local, now)

  defp decide_release(nil, _me, _rows, _local, _now), do: :none

  defp decide_release(%{version: v, seq: s} = rel, _me, _rows, %{rel: mine}, _now)
       when mine != {v, s},
       do: {:reset, rel}

  defp decide_release(rel, me, rows, local, now) do
    sum = summary(rows, rel, local[:epoch] || 0)

    case List.keyfind(rows, me, 0) do
      nil ->
        :idle

      {_me, row} ->
        decide_for(%{me: me, row: row, rows: rows, now: now, rel: rel, sum: sum}, local)
    end
  end

  # `ctx`: this node's name and row, the rows, the clock, the release and its summary. Each rule
  # of the state machine is one clause below, tried in the order the rules apply.
  defp decide_for(ctx, local) do
    halted = local.halted || ctx.sum.halted

    cond do
      halted != nil -> decide_halted(halted, ctx, local)
      mine?(ctx, local) -> decide_mine(ctx, local)
      true -> decide_other(ctx, local)
    end
  end

  # what this node did itself counts even before its own row in the table says so (the table
  # hears of it a moment later): an upgraded node never pulls again
  defp mine?(%{row: row, rel: rel}, local),
    do: row.version == rel.version or local.role in @sources

  defp decide_halted(halted, _ctx, %{halted: nil}), do: {:halt, halted}

  defp decide_halted(_halted, ctx, local),
    do: ctx.me |> undo_plan(ctx.rows, local, ctx.now, ctx.rel) |> undo_decision()

  defp undo_decision({:act, plan}), do: {:undo, plan}
  defp undo_decision({:no, _reason}), do: :idle

  # a node that runs the release (or did its part for it)
  defp decide_mine(%{sum: sum}, %{role: role}) when role in [nil, :pending],
    do: if(sum.promoted?, do: {:become, :upgraded}, else: {:become, :canary})

  defp decide_mine(ctx, %{role: :canary, stage: stage} = local) when stage in [:soaking, :passed],
    do: decide_canary(ctx, local)

  defp decide_mine(%{sum: %{done?: true}}, %{stage: stage}) when stage != :done, do: :done

  # a spreader or upgraded node pushes to a pending node that asked for it, when it is the one
  # designated for that node (one pusher per node, no stampede)
  defp decide_mine(ctx, %{role: role} = local) when role in @sources,
    do: ctx.me |> push_target(ctx.rows, local, ctx.now, ctx.rel, ctx.sum) |> push_decision()

  defp decide_mine(_ctx, _local), do: :idle

  defp push_decision(nil), do: :idle
  defp push_decision({target, slot}), do: {:push, target, slot}

  # a node that does not run the release
  defp decide_other(ctx, %{role: :canary, stage: stage} = local)
       when stage in [:soaking, :passed],
       do: decide_canary(ctx, local)

  defp decide_other(_ctx, %{role: :failed}), do: :idle
  defp decide_other(_ctx, %{busy: busy}) when busy not in [nil, false], do: :idle
  defp decide_other(ctx, local), do: pending(ctx, local)

  defp decide_canary(ctx, %{stage: :soaking} = local),
    do: local.samples |> verdict(local.soak_from, ctx.now, ctx.rel.policy) |> soak_decision()

  # every reachable canary has passed (one still soaking may yet fail: it is not overruled),
  # at least min_canaries of them, and the signed promote when the policy asks for one
  defp decide_canary(%{rel: rel, sum: sum}, %{stage: :passed} = local) do
    enough? =
      length(sum.passed_canaries) >= rel.policy.min_canaries and sum.soaking_canaries == []

    signed? = not rel.policy.require_promote or local.promote_signed

    if enough? and signed?, do: :promote, else: :idle
  end

  defp soak_decision(:soaking), do: :sample
  defp soak_decision({:passed, ratio}), do: {:canary_passed, ratio}
  defp soak_decision({:halt, ratio}), do: {:halt, {:canary_failed, ratio}}

  defp pending(%{me: me, row: row, rows: rows, now: now, rel: rel, sum: sum}, local) do
    group = group_of(row, rel.policy)
    slot = slot(me, group, rel, sum)
    sources = sources(group, rel, sum)

    cond do
      not sum.promoted? -> {:wait, :not_promoted}
      not group_turn?(group, rows, rel, sum) -> {:wait, :group_order}
      # a partition: only the side that sees a strict majority of the group's known nodes starts
      # upgrades, so two sides never each use the whole cap
      not group_majority?(group, rows, rel) -> {:wait, :minority}
      # it asked to be pushed (it cannot pull): a spreader does it, under the same caps
      local[:wants_push] == true -> {:wait, :push}
      slot.busy >= slot.cap -> {:wait, :cap}
      backing_off?(local, now) -> {:wait, :backoff}
      sources == [] -> {:wait, :no_source}
      true -> {:pull, sources, slot}
    end
  end

  defp backing_off?(%{next_at: nil}, _now), do: false
  defp backing_off?(%{next_at: next_at}, now), do: now < next_at

  @doc """
  The pending node `me` pushes to now, with the slot of its group: a node that asked for a push
  (it could not pull `push_after_attempts` times, or may not pull at all), whose designated pusher
  (one of the sources of its group, chosen by a hash of its name) is `me`, whose group's turn
  has come, whose group is under its cap, and not before `local.push_next_at`.
  """
  def push_target(me, rows, local, now, rel, sum) do
    if (local[:push_next_at] || now) > now do
      nil
    else
      by_node = Map.new(sum.up)

      sum.wants_push
      |> Enum.sort()
      |> Enum.find_value(fn n -> push_slot(n, by_node[n], me, {rows, rel, sum}) end)
    end
  end

  # `{n, slot}` when `me` is the designated pusher of `n` (row `r`) and may push to it now
  defp push_slot(n, r, me, {rows, rel, sum}) do
    group = group_of(r, rel.policy)
    srcs = group |> sources(rel, sum) |> Enum.sort()
    slot = slot(n, group, rel, sum)

    if designated?(srcs, n, me) and group_turn?(group, rows, rel, sum) and slot.busy < slot.cap,
      do: {n, slot}
  end

  defp designated?([], _n, _me), do: false
  defp designated?(srcs, n, me), do: Enum.at(srcs, :erlang.phash2(n, length(srcs))) == me

  @doc """
  Whether `me` undoes a halted release now, and with which plan: only when the release's signed
  statement carries `auto_rollback`, `me` is the lowest-named reachable node running it, a strict
  majority of the table is reachable, no unreachable node was last seen on it, nothing requires
  it, and fewer than 5 undo attempts were made. The same rails as the deadman
  (`Hotcode.Cluster.Members`), except its clock: a halt is the signal, so the undo does not wait
  for the policy's `after_ms` (that deadline is the deadman's, for a cluster that cannot follow a
  release without a rollout policy).
  """
  def undo_plan(me, rows, local, now, rel) do
    lin = Hotcode.Cluster.Members.lineage_of(rows)
    by_node = Map.new(rows)
    head = by_node[me] && Map.get(by_node[me], :head)

    with {:policy, %{after_ms: _}} <- {:policy, rel.auto_rollback},
         {:lineage, true} <- {:lineage, lin.state in [:behind, :converged]},
         {:ahead, true} <- {:ahead, me in lin.ahead and lin.head == rel.version},
         {:coordinator, true} <- {:coordinator, me == Enum.min(lin.ahead)},
         {:head, %{version: v, seq: s} = h} when v == rel.version and s == rel.seq <-
           {:head, head},
         {:attempts, true} <- {:attempts, (local[:undo_attempts] || 0) < 5},
         {:quorum, true} <- {:quorum, lin.up * 2 > lin.known},
         {:holder_unreachable, []} <-
           {:holder_unreachable,
            for({n, r} <- rows, r.status != :up, r.version == rel.version, do: n)},
         {:required_by, []} <-
           {:required_by, for({n, r} <- rows, rel.version in Map.get(r, :required, []), do: n)} do
      {:act,
       %{
         version: rel.version,
         seq: rel.seq,
         policy: rel.auto_rollback,
         ahead: lin.ahead,
         behind: lin.behind,
         up: lin.up,
         known: lin.known,
         elapsed_ms: if(is_integer(h[:applied_at]), do: now - h.applied_at, else: 0)
       }}
    else
      {reason, _} -> {:no, reason}
    end
  end
end
