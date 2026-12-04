defmodule Hotcode.Spread.Plan do
  @moduledoc """
  The decisions of the spread, as pure functions of one node's view of the cluster: no process,
  no clock, no network. `Hotcode.Spread` calls `decide/4` on every tick with the rows of its
  `Hotcode.Cluster.Members` table and carries out what it answers; the simulation in the test
  suite (200 nodes, no BEAMs) calls the same function with simulated rows and a simulated clock.

  A row is `{node, %{status: :up | :down | :unreachable, version:, releases:, head:, region:,
  spread:}}`, where `head` is the signed patch on top of the node's stack (with its `rollout`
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
  """
  def release(rows) do
    lin = Hotcode.Cluster.Members.lineage_of(rows)

    if lin.state in [:behind, :converged] and lin.head != nil do
      head = lin.head

      Enum.find_value(rows, fn {_n, r} ->
        case r.status == :up and Map.get(r, :head) do
          %{version: ^head, seq: seq, rollout: %{} = policy} = h ->
            %{version: head, seq: seq, policy: policy, auto_rollback: h[:auto_rollback]}

          _ ->
            nil
        end
      end)
    end
  end

  @doc "The role a row says it has for `rel` (`:pending` when it says nothing about it)."
  def role_of(row, %{version: v, seq: s}) do
    case Map.get(row, :spread) do
      %{version: ^v, seq: ^s, role: role} when role != nil -> role
      _ -> if row.version == v, do: :holder, else: :pending
    end
  end

  def stage_of(row, %{version: v, seq: s}) do
    case Map.get(row, :spread) do
      %{version: ^v, seq: ^s, stage: stage} -> stage
      _ -> nil
    end
  end

  def region_of(row), do: Map.get(row, :region) || "default"

  defp epoch_of(row), do: (Map.get(row, :spread) || %{}) |> Map.get(:epoch, 0)

  @doc """
  What every node can tell from the rows about `rel`: `%{up:, holders:, failed:, upgrading:,
  wants_push:, passed_canaries:, soaking_canaries:, promoted?:, done?:, halted:, known:}`.

  `epoch` is the `seq` of the last signed resume this node applied to the release (0: none):
  failures and halts said before it do not count toward a halt any more.
  """
  def summary(rows, rel, epoch \\ 0) do
    up = for {n, %{status: :up} = r} <- rows, do: {n, r}
    holders = for {n, r} <- up, r.version == rel.version, do: n
    failed = for {n, r} <- rows, role_of(r, rel) == :failed, do: n
    # the failures that count toward the halt: said since the last resume
    failed_now = for {n, r} <- rows, role_of(r, rel) == :failed, epoch_of(r) >= epoch, do: n

    wants_push =
      for {n, r} <- up,
          role_of(r, rel) == :pending,
          stage_of(r, rel) != :upgrading,
          match?(%{push: true}, Map.get(r, :spread)),
          do: n

    upgrading = for {n, r} <- up, stage_of(r, rel) == :upgrading, do: n

    passed =
      for {n, r} <- up,
          r.version == rel.version,
          role_of(r, rel) == :spreader or
            (role_of(r, rel) == :canary and stage_of(r, rel) == :passed),
          do: n

    # reachable canaries without a verdict yet: none of them may be overruled by another passing
    soaking =
      for {n, r} <- up,
          role_of(r, rel) == :canary and stage_of(r, rel) in [nil, :soaking],
          do: n

    promoted? =
      Enum.any?(up, fn {_n, r} -> r.version == rel.version and role_of(r, rel) in @sources end)

    said_halted =
      Enum.find_value(rows, fn {_n, r} ->
        case Map.get(r, :spread) do
          %{version: v, seq: s, stage: :halted} = m when v == rel.version and s == rel.seq ->
            if Map.get(m, :epoch, 0) >= epoch, do: Map.get(m, :reason) || :halted

          _ ->
            nil
        end
      end)

    limit = Policy.halt_limit(rel.policy, length(rows))

    # what every node can count for itself first; else what one said (a canary's deadline)
    halted =
      cond do
        length(failed_now) >= limit -> {:failures, length(failed_now), limit}
        said_halted != nil -> said_halted
        true -> nil
      end

    failed_set = MapSet.new(failed)

    # a node still in its health gate runs the release but may yet roll it back: not done
    done? =
      up != [] and upgrading == [] and
        Enum.all?(up, fn {n, r} -> r.version == rel.version or MapSet.member?(failed_set, n) end)

    %{
      up: up,
      holders: holders,
      failed: failed,
      upgrading: upgrading,
      wants_push: wants_push,
      passed_canaries: passed,
      soaking_canaries: soaking,
      promoted?: promoted?,
      done?: done?,
      halted: halted,
      known: length(rows)
    }
  end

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
  Whether `region`'s turn has come: always with `order: :any`; with `:region_by_region` the
  regions run one after the other, the canaries' regions first, then the others by name, and a
  region starts when every reachable node of the regions before it runs the release (past its
  health gate) or failed.
  """
  def region_turn?(region, rows, rel, sum) do
    if rel.policy.order == :any do
      true
    else
      failed = MapSet.new(sum.failed)

      first =
        for {_n, r} <- sum.up,
            role_of(r, rel) in [:canary, :spreader],
            uniq: true,
            do: region_of(r)

      all = for({_n, r} <- rows, uniq: true, do: region_of(r)) |> Enum.sort()
      order = Enum.sort(first) ++ (all -- first)
      before = Enum.take_while(order, &(&1 != region))

      upgrading = MapSet.new(sum.upgrading)

      # settled: runs it and passed its health gate, or failed
      Enum.all?(sum.up, fn {n, r} ->
        region_of(r) not in before or MapSet.member?(failed, n) or
          (r.version == rel.version and not MapSet.member?(upgrading, n))
      end)
    end
  end

  @doc """
  The group whose cap applies to `me` (its region, or the whole cluster with
  `per_region: false`): `%{key:, nodes:, cap:, busy:}`, `busy` the nodes of the group that say
  they are upgrading. The cap is enforced by locks (`Hotcode.Spread`); this is what each node
  reads before it asks for one.
  """
  def slot(me, region, rel, sum) do
    group =
      if rel.policy.per_region,
        do: for({n, r} <- sum.up, region_of(r) == region, do: n),
        else: for({n, _} <- sum.up, do: n)

    %{
      key: if(rel.policy.per_region, do: {:region, region}, else: :cluster),
      nodes: Enum.sort(group),
      cap: Policy.cap(rel.policy, length(group)),
      busy: Enum.count(sum.upgrading, &(&1 in group and &1 != me))
    }
  end

  @doc """
  Whether this node sees a strict majority of its cap's group (its region, or the cluster with
  `per_region: false`), counting every node the table knows in the group, reachable or not: two
  sides of a partition can never both see one, so the slots taken on each side add up to the cap
  at most. The same rule as the undo's quorum.
  """
  def group_majority?(region, rows, rel) do
    group =
      if rel.policy.per_region,
        do: for({_n, r} <- rows, region_of(r) == region, do: r),
        else: Enum.map(rows, &elem(&1, 1))

    up = Enum.count(group, &(&1.status == :up))
    up * 2 > length(group)
  end

  @doc """
  The nodes `me` may pull `rel` from: reachable nodes that run it as `:spreader` or `:upgraded`,
  those of its own region first (all of them, when its region has none yet).
  """
  def sources(region, rel, sum) do
    all =
      for {n, r} <- sum.up,
          r.version == rel.version,
          role_of(r, rel) in @sources,
          do: {n, region_of(r)}

    case for({n, ^region} <- all, do: n) do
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
    * `{:wait, why}`: pending, and not now (`:not_promoted`, `:region_order`, `:cap`, ...)
    * `{:undo, plan}`: this node coordinates the signed undo of a halted release
    * `:done`: every reachable node runs it (or failed)
    * `:idle`
  """
  def decide(me, rows, local, now) do
    case release(rows) do
      nil ->
        :none

      rel ->
        if local.rel != {rel.version, rel.seq},
          do: {:reset, rel},
          else: decide_for(me, rows, local, now, rel, summary(rows, rel, local[:epoch] || 0))
    end
  end

  defp decide_for(me, rows, local, now, rel, sum) do
    row = rows |> List.keyfind(me, 0) |> then(&(&1 && elem(&1, 1)))
    # what this node did itself counts even before its own row in the table says so (the table
    # hears of it a moment later): an upgraded node never pulls again
    mine? = row != nil and (row.version == rel.version or local.role in @sources)
    region = if row, do: region_of(row), else: "default"
    halted = local.halted || sum.halted

    cond do
      row == nil ->
        :idle

      halted != nil and local.halted == nil ->
        {:halt, halted}

      halted != nil ->
        case undo_plan(me, rows, local, now, rel) do
          {:act, plan} -> {:undo, plan}
          {:no, _} -> :idle
        end

      mine? and local.role in [nil, :pending] ->
        if sum.promoted?, do: {:become, :upgraded}, else: {:become, :canary}

      local.role == :canary and local.stage == :soaking ->
        case verdict(local.samples, local.soak_from, now, rel.policy) do
          :soaking -> :sample
          {:passed, ratio} -> {:canary_passed, ratio}
          {:halt, ratio} -> {:halt, {:canary_failed, ratio}}
        end

      # every reachable canary has passed (one still soaking may yet fail: it is not overruled),
      # at least min_canaries of them, and the signed promote when the policy asks for one
      local.role == :canary and local.stage == :passed ->
        enough? =
          length(sum.passed_canaries) >= rel.policy.min_canaries and sum.soaking_canaries == []

        signed? = not rel.policy.require_promote or local.promote_signed

        if enough? and signed?, do: :promote, else: :idle

      mine? and sum.done? and local.stage != :done ->
        :done

      # a spreader or upgraded node pushes to a pending node that asked for it, when it is the one
      # designated for that node (one pusher per node, no stampede)
      mine? and local.role in @sources ->
        case push_target(me, rows, local, now, rel, sum) do
          nil -> :idle
          {target, slot} -> {:push, target, slot}
        end

      mine? ->
        :idle

      local.role == :failed or local.busy ->
        :idle

      true ->
        pending(me, region, rows, local, now, rel, sum)
    end
  end

  defp pending(me, region, rows, local, now, rel, sum) do
    slot = slot(me, region, rel, sum)
    sources = sources(region, rel, sum)

    cond do
      not sum.promoted? -> {:wait, :not_promoted}
      not region_turn?(region, rows, rel, sum) -> {:wait, :region_order}
      # a partition: only the side that sees a strict majority of the group's known nodes starts
      # upgrades, so two sides never each use the whole cap
      not group_majority?(region, rows, rel) -> {:wait, :minority}
      # it asked to be pushed (it cannot pull): a spreader does it, under the same caps
      local[:wants_push] == true -> {:wait, :push}
      slot.busy >= slot.cap -> {:wait, :cap}
      local.next_at != nil and now < local.next_at -> {:wait, :backoff}
      sources == [] -> {:wait, :no_source}
      true -> {:pull, sources, slot}
    end
  end

  @doc """
  The pending node `me` pushes to now, with the slot of its group: a node that asked for a push
  (it could not pull `push_after_attempts` times, or may not pull at all), whose designated pusher
  (one of the sources of its region, chosen by a hash of its name) is `me`, whose region's turn
  has come, whose group is under its cap, and not before `local.push_next_at`.
  """
  def push_target(me, rows, local, now, rel, sum) do
    if (local[:push_next_at] || now) > now do
      nil
    else
      by_node = Map.new(sum.up)

      sum.wants_push
      |> Enum.sort()
      |> Enum.find_value(fn n ->
        r = by_node[n]
        region = region_of(r)
        srcs = region |> sources(rel, sum) |> Enum.sort()
        slot = slot(n, region, rel, sum)

        if srcs != [] and Enum.at(srcs, :erlang.phash2(n, length(srcs))) == me and
             region_turn?(region, rows, rel, sum) and slot.busy < slot.cap,
           do: {n, slot}
      end)
    end
  end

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
