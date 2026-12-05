defmodule Hotcode.SpreadSim do
  @moduledoc false
  # A simulation of the spread over many nodes without starting any BEAM.
  #
  # What is REAL here: every decision. Each simulated node calls `Hotcode.Spread.Plan.decide/4`,
  # the function `Hotcode.Spread` calls on a real node, with rows of the same shape and its own
  # local state of the same shape, and the result is carried out the way `Hotcode.Spread` carries
  # it out (jitter before the first pull, a slot below the cap, a source below its fanout, the
  # health gate, a rollback and `:failed` on a bad node, the halt, the undo).
  #
  # What is SIMULATED (the seams):
  #   * the clock: `now` is a number advanced by `dt` ms per step;
  #   * the view: every node reads the cluster as it was `view_delay_ms` ago (what `:syn` or the
  #     announcements take to arrive); all nodes see the same delayed snapshot;
  #   * the transport: a pull takes `transfer_ms` on the source (counted against its fanout) and
  #     `deploy_ms` on the target; a source over its fanout answers busy;
  #   * the locks: the slot of a group is a perfect lock (no partition);
  #   * the loader and the health check: a timer and `opts[:bad]` (nodes whose health fails).
  #
  # Per node it counts what the node does: `publishes` (metadata updates, each delivered by
  # `:syn` to every other node), `fetches` (serve calls it made, busy answers included),
  # `served` (envelopes it served), `busy` (requests it refused at its fanout), `lock_tries`.

  alias Hotcode.Spread.Plan

  @defaults [
    nodes: 200,
    regions: 5,
    canaries: 2,
    dt: 100,
    tick_ms: 500,
    sample_ms: 1_000,
    jitter_ms: 1_000,
    backoff_ms: 1_000,
    view_delay_ms: 200,
    transfer_ms: 200,
    deploy_ms: {2_000, 4_000},
    max_ms: 1_800_000,
    bad: [],
    # nodes whose pulls never reach a source (a firewall): they ask to be pushed
    no_pull: [],
    seed: 1,
    auto_rollback: nil
  ]

  def run(policy_json, opts \\ []) do
    opts = Keyword.merge(@defaults, opts)
    :rand.seed(:exsss, {opts[:seed], 7, 11})
    policy = Hotcode.Spread.Policy.normalize(policy_json)
    n = opts[:nodes]
    regions = for i <- 0..(opts[:regions] - 1), do: "r#{i}"

    names = for i <- 1..n, do: :"n#{String.pad_leading(Integer.to_string(i), 3, "0")}"

    nodes =
      names
      |> Enum.with_index()
      |> Map.new(fn {name, i} ->
        {name,
         %{
           region: Enum.at(regions, rem(i, length(regions))),
           version: "1",
           head: %{version: "1", seq: 1, rollout: nil},
           local: local(nil),
           meta: nil,
           op: nil,
           phase: :rand.uniform(opts[:tick_ms]),
           c: %{publishes: 0, fetches: 0, served: 0, busy: 0, lock_tries: 0, pushes: 0}
         }}
      end)

    # the operator: the release on the canaries (the first nodes of region r0), as a roll would
    canaries =
      names
      |> Enum.filter(&(nodes[&1].region == "r0"))
      |> Enum.take(opts[:canaries])

    head2 = %{
      version: "2",
      seq: 2,
      rollout: policy,
      auto_rollback: opts[:auto_rollback],
      applied_at: 0
    }

    nodes =
      Enum.reduce(canaries, nodes, fn c, acc ->
        Map.update!(acc, c, &%{&1 | version: "2", head: head2})
      end)

    st = %{
      now: 0,
      nodes: nodes,
      names: names,
      policy: policy,
      head2: head2,
      slots: %{},
      serving: %{},
      history: [],
      opts: opts,
      bad: MapSet.new(opts[:bad]),
      no_pull: MapSet.new(opts[:no_pull]),
      max_upgrading: %{},
      events: [],
      halted_at: nil,
      started_after_halt: 0,
      undo: nil,
      slot_reads: 0,
      done_at: nil
    }

    st = snapshot(st)
    loop(st)
  end

  defp local(rel),
    do: %{
      rel: rel,
      release: nil,
      role: nil,
      stage: :idle,
      halted: nil,
      promote_signed: false,
      samples: [],
      soak_from: nil,
      last_sample: nil,
      busy: false,
      next_at: nil,
      undo_attempts: 0,
      epoch: 0,
      pull_failures: 0,
      wants_push: false,
      push_next_at: nil
    }

  # -- the loop ------------------------------------------------------------------------------------

  defp loop(st) do
    cond do
      st.now >= st.opts[:max_ms] -> finish(st, :timeout)
      final?(st) -> finish(st, if(st.halted_at, do: :halted, else: :done))
      true -> st |> step() |> loop()
    end
  end

  # done: every node on "2" or failed, nothing in flight; halted: halted and nothing in flight
  defp final?(st) do
    in_flight = Enum.any?(st.nodes, fn {_, x} -> x.op != nil end)

    cond do
      in_flight -> false
      st.halted_at != nil -> st.now - st.halted_at > 5_000
      # and some node has seen it (its view lags by view_delay_ms)
      true -> st.done_at != nil
    end
  end

  defp step(st) do
    st = %{st | now: st.now + st.opts[:dt]}
    st = complete_ops(st)
    rows = view(st)

    st =
      Enum.reduce(st.names, st, fn name, st ->
        x = st.nodes[name]

        if rem(st.now + x.phase, st.opts[:tick_ms]) < st.opts[:dt],
          do: act(st, name, rows),
          else: st
      end)

    st |> track_cap() |> snapshot()
  end

  # what every node sees: the cluster `view_delay_ms` ago
  defp view(st) do
    cutoff = st.now - st.opts[:view_delay_ms]

    case Enum.find(st.history, fn {at, _} -> at <= cutoff end) do
      {_, rows} -> rows
      nil -> st.history |> List.last() |> elem(1)
    end
  end

  defp snapshot(st) do
    rows =
      for name <- st.names do
        x = st.nodes[name]

        {name,
         %{
           status: :up,
           version: x.version,
           releases: if(x.version == "2", do: ["2", "1"], else: ["1"]),
           head: x.head,
           required: [],
           # the simulated node's label, published as metadata: the policy groups by it
           metadata: %{"region" => x.region},
           spread: x.meta
         }}
      end

    keep = st.opts[:view_delay_ms] + 2 * st.opts[:dt]

    history =
      Enum.take_while([{st.now, rows} | st.history], fn {at, _} -> at >= st.now - keep end)

    %{st | history: history}
  end

  # -- one node's decision, carried out ---------------------------------------------------------------

  defp act(st, name, rows) do
    x = st.nodes[name]

    case Plan.decide(name, rows, x.local, st.now) do
      :none ->
        st

      {:reset, rel} ->
        l = %{local({rel.version, rel.seq}) | release: rel, role: :pending}
        publish(st, name, l)

      {:halt, reason} ->
        st = if st.halted_at, do: st, else: %{st | halted_at: st.now}
        publish(st, name, %{x.local | halted: reason, stage: :halted})

      {:become, :canary} ->
        publish(st, name, %{x.local | role: :canary, stage: :soaking, soak_from: st.now})

      {:become, :upgraded} ->
        publish(st, name, %{x.local | role: :upgraded, stage: :live})

      :sample ->
        l = x.local

        if l.last_sample == nil or st.now - l.last_sample >= st.opts[:sample_ms] do
          w = if MapSet.member?(st.bad, name), do: 0.0, else: 1.0
          publish(st, name, %{l | samples: [{st.now, w} | l.samples], last_sample: st.now})
        else
          st
        end

      {:canary_passed, _ratio} ->
        st |> event(:canary_passed, name) |> publish(name, %{x.local | stage: :passed})

      :promote ->
        st |> event(:promoted, name) |> publish(name, %{x.local | role: :spreader, stage: :live})

      {:pull, sources, slot} ->
        if MapSet.member?(st.no_pull, name),
          do: failed_pull(st, name),
          else: pull(st, name, sources, slot)

      {:push, target, slot} ->
        push(st, name, target, slot)

      {:wait, _} ->
        st

      {:undo, plan} ->
        undo(st, name, plan)

      :done ->
        st = if st.done_at, do: st, else: %{st | done_at: st.now}
        put(st, name, %{x | local: %{x.local | stage: :done}})

      :idle ->
        st
    end
  end

  defp publish(st, name, local) do
    x = st.nodes[name]
    {v, s} = local.rel || {nil, nil}

    meta = %{
      version: v,
      seq: s,
      role: local.role,
      stage: local.stage,
      canary: false,
      push: local.wants_push,
      epoch: local.epoch
    }

    c = Map.update!(x.c, :publishes, &(&1 + 1))
    put(st, name, %{x | local: local, meta: meta, c: c})
  end

  defp put(st, name, x), do: %{st | nodes: Map.put(st.nodes, name, x)}

  defp event(st, kind, name), do: %{st | events: [{st.now, kind, name} | st.events]}

  defp pull(st, name, sources, slot) do
    x = st.nodes[name]
    l = x.local

    cond do
      # Hotcode.Spread.start_pull/4: the first eligible moment waits a random part of jitter_ms
      l.next_at == nil ->
        put(st, name, %{x | local: %{l | next_at: st.now + :rand.uniform(st.opts[:jitter_ms])}})

      true ->
        x = %{x | c: Map.update!(x.c, :lock_tries, &(&1 + 1))}
        holders = Map.get(st.slots, slot.key, MapSet.new())

        if MapSet.size(holders) >= slot.cap do
          backoff(put(st, name, x), name)
        else
          try_sources(st, name, x, Enum.shuffle(sources), slot)
        end
    end
  end

  defp try_sources(st, name, x, [], _slot), do: backoff(put(st, name, x), name)

  defp try_sources(st, name, x, [src | rest], slot) do
    x = %{x | c: Map.update!(x.c, :fetches, &(&1 + 1))}
    serving = Map.get(st.serving, src, [])
    s = st.nodes[src]

    if length(serving) >= st.policy.fanout do
      st = put(st, src, %{s | c: Map.update!(s.c, :busy, &(&1 + 1))})
      try_sources(st, name, x, rest, slot)
    else
      {lo, hi} = st.opts[:deploy_ms]
      transfer_end = st.now + st.opts[:transfer_ms]
      finish = transfer_end + lo + :rand.uniform(max(hi - lo, 1))
      st = put(st, src, %{s | c: Map.update!(s.c, :served, &(&1 + 1))})

      st = %{
        st
        | serving: Map.put(st.serving, src, [transfer_end | serving]),
          slots: Map.update(st.slots, slot.key, MapSet.new([name]), &MapSet.put(&1, name))
      }

      st = if st.halted_at, do: %{st | started_after_halt: st.started_after_halt + 1}, else: st
      # under the slot the puller reads every node of its group directly (Spread.fresh_rows/1)
      st = %{st | slot_reads: st.slot_reads + length(slot.nodes)}
      x = %{x | op: %{finish: finish, slot: slot.key}, local: %{x.local | busy: true}}
      # Hotcode.Spread: the pull holds its slot, then says it is upgrading
      publish(put(st, name, x), name, %{x.local | stage: :upgrading})
    end
  end

  # Hotcode.Spread.pulled/2 for a pull that reached no source: counted; at push_after_attempts
  # the node asks to be pushed
  defp failed_pull(st, name) do
    x = st.nodes[name]
    l = x.local

    cond do
      l.next_at == nil ->
        put(st, name, %{x | local: %{l | next_at: st.now + :rand.uniform(st.opts[:jitter_ms])}})

      true ->
        x = %{x | c: Map.update!(x.c, :fetches, &(&1 + 1))}
        fails = l.pull_failures + 1
        at = st.now + st.opts[:backoff_ms] + :rand.uniform(st.opts[:jitter_ms])
        l = %{l | pull_failures: fails, next_at: at}
        st = put(st, name, %{x | local: l})

        if fails >= st.policy.push_after_attempts,
          do: publish(st, name, %{l | wants_push: true, stage: :waiting}),
          else: st
    end
  end

  # the designated pusher: under its own fanout, and the target accepts only if it would pull
  # (Hotcode.Spread.accept_push/3: its group under the cap, not halted); then exactly a pull from
  # the pusher
  defp push(st, name, target, slot) do
    x = st.nodes[name]
    t = st.nodes[target]
    serving = Map.get(st.serving, name, [])
    holders = Map.get(st.slots, slot.key, MapSet.new())
    x = %{x | local: %{x.local | push_next_at: st.now + st.opts[:backoff_ms]}}
    st = put(st, name, x)

    cond do
      length(serving) >= st.policy.fanout ->
        st

      t.op != nil or t.local.halted != nil or t.local.busy ->
        st

      MapSet.size(holders) >= slot.cap ->
        st

      true ->
        x = %{x | c: Map.update!(x.c, :pushes, &(&1 + 1))}
        st = put(st, name, x)
        st = event(st, :pushed, target)
        try_sources(st, target, t, [name], slot)
    end
  end

  defp backoff(st, name) do
    x = st.nodes[name]
    at = st.now + st.opts[:backoff_ms] + :rand.uniform(st.opts[:jitter_ms])
    put(st, name, %{x | local: %{x.local | next_at: at}})
  end

  # pulls whose deploy finished: the health gate, then :upgraded or rollback + :failed
  defp complete_ops(st) do
    serving =
      Map.new(st.serving, fn {src, ends} -> {src, Enum.filter(ends, &(&1 > st.now))} end)

    st = %{st | serving: serving}

    Enum.reduce(st.names, st, fn name, st ->
      x = st.nodes[name]

      case x.op do
        %{finish: f, slot: key} when f <= st.now ->
          st = %{st | slots: Map.update!(st.slots, key, &MapSet.delete(&1, name))}
          l = %{x.local | busy: false}

          if MapSet.member?(st.bad, name) do
            st = event(st, :failed, name)
            x = %{x | op: nil}
            publish(put(st, name, x), name, %{l | role: :failed, stage: :idle})
          else
            x = %{x | op: nil, version: "2", head: %{st.head2 | applied_at: st.now}}
            st = event(st, :infected, name)

            publish(put(st, name, x), name, %{
              l
              | role: :upgraded,
                stage: :live,
                wants_push: false
            })
          end

        _ ->
          st
      end
    end)
  end

  # Members.undo_locked/1 takes the roll lock on every node involved, which a node in the middle
  # of a pull holds: no undo while any pull is in flight
  defp undo(st, name, plan) do
    if Enum.any?(st.nodes, fn {_, x} -> x.op != nil end), do: st, else: do_undo(st, name, plan)
  end

  defp do_undo(st, name, _plan) do
    st = event(st, :undo, name)
    # under the lock the holders are read live (Members.undo_locked/1 with refresh: true)
    holders = for {n, x} <- st.nodes, x.version == "2", do: n

    nodes =
      Enum.reduce(holders, st.nodes, fn n, acc ->
        Map.update!(acc, n, &%{&1 | version: "1", head: %{version: "1", seq: 1, rollout: nil}})
      end)

    x = nodes[name]
    l = %{x.local | undo_attempts: x.local.undo_attempts + 1}

    # Members.undo_locked/1: one :global lock over every reachable node, then one auto_rollback
    # call per holder, `undo_concurrency` (8) at a time
    undo = %{
      lock_participants: map_size(st.nodes),
      holder_calls: length(holders),
      rounds: div(length(holders) + 7, 8)
    }

    %{st | nodes: Map.put(nodes, name, %{x | local: l}), undo: undo}
  end

  # the most nodes of one group ever upgrading at once, from the authoritative slot table and
  # from what the nodes say
  defp track_cap(st) do
    by_region =
      st.nodes
      |> Enum.filter(fn {_, x} -> x.op != nil end)
      |> Enum.frequencies_by(fn {_, x} -> x.region end)

    max =
      Enum.reduce(by_region, st.max_upgrading, fn {r, c}, acc ->
        Map.update(acc, r, c, &max(&1, c))
      end)

    %{st | max_upgrading: max}
  end

  defp finish(st, outcome) do
    counts = Enum.map(st.nodes, fn {_, x} -> x.c end)
    events = Enum.reverse(st.events)
    first_infection = Enum.find_value(events, fn {at, k, _} -> k == :infected && at end)
    promoted_at = Enum.find_value(events, fn {at, k, _} -> k == :promoted && at end)

    %{
      outcome: outcome,
      undo: st.undo,
      # each metadata update is delivered by :syn to every other node
      messages: %{
        metadata: Enum.sum(Enum.map(counts, & &1.publishes)) * (map_size(st.nodes) - 1),
        metadata_per_node_max:
          Enum.max(Enum.map(counts, & &1.publishes)) * (map_size(st.nodes) - 1),
        slot_reads: st.slot_reads
      },
      now: st.now,
      promoted_at: promoted_at,
      first_infection_at: first_infection,
      done_at: st.done_at,
      halted_at: st.halted_at,
      started_after_halt: st.started_after_halt,
      on_v2: Enum.count(st.nodes, fn {_, x} -> x.version == "2" end),
      failed: for({n, x} <- st.nodes, x.local.role == :failed, do: n),
      max_upgrading: st.max_upgrading,
      events: events,
      max: %{
        publishes: Enum.max(Enum.map(counts, & &1.publishes)),
        fetches: Enum.max(Enum.map(counts, & &1.fetches)),
        served: Enum.max(Enum.map(counts, & &1.served)),
        busy: Enum.max(Enum.map(counts, & &1.busy)),
        lock_tries: Enum.max(Enum.map(counts, & &1.lock_tries)),
        pushes: Enum.max(Enum.map(counts, & &1.pushes))
      },
      total: %{
        publishes: Enum.sum(Enum.map(counts, & &1.publishes)),
        fetches: Enum.sum(Enum.map(counts, & &1.fetches)),
        served: Enum.sum(Enum.map(counts, & &1.served)),
        pushes: Enum.sum(Enum.map(counts, & &1.pushes))
      },
      per_node: Map.new(st.nodes, fn {n, x} -> {n, x.c} end),
      regions: Map.new(st.nodes, fn {n, x} -> {n, x.region} end)
    }
  end
end
