defmodule Hotcode.Cluster.Members do
  @moduledoc """
  Every node keeps a table of every node of the cluster and the release it runs, so a node that
  does not progress is seen by all of them, not only by whoever ran the roll.

  The table (`Hotcode.Cluster.members/0`) is refreshed in three ways: a node that deploys or
  rolls back announces itself to its peers at once, `:net_kernel.monitor_nodes/1` marks a node
  that went away, and every `interval_ms` (default 10 s) each node probes all of them again (the
  anti-entropy that catches anything the announcements missed). That is the built-in backend; with
  `members_backend: :syn` the table is kept in a `:syn` scope instead, see
  `Hotcode.Cluster.Members.Backend`.

  ## Spread mode

      config :hotcode, convergence: [mode: :spread]

  A release whose signed statement carries a rollout policy is spread by the nodes themselves
  (`Hotcode.Spread`, and the guide "Rolling out to a large cluster"): this module only keeps the
  table it is decided from, and does not report the cluster as diverged while it runs. A release
  without a policy converges forward as in `:converge`. The deadman of `:auto` does not run;
  the undo of a halted release follows the same rules.

  ## Convergence, in report mode

      config :hotcode, convergence: [mode: :report, after_ms: 60_000, interval_ms: 10_000]

  A cluster that stays on more than one release for longer than `after_ms` after the last roll
  ended is **diverged**. Nothing is changed: Hotcode logs a warning, records the audit event
  `:cluster_diverged` and emits telemetry `[:hotcode, :cluster, :diverged]` (metadata: the
  version of every node, the one most nodes run, and the nodes off it). When the cluster is on
  one release again it emits `[:hotcode, :cluster, :converged]`. `mode: :off` turns all of it off.

  What is **not** judged:

  * a roll in progress: the coordinator tells every node when a roll starts and ends, and the
    clock starts when it ends;
  * a node that cannot be reached (`:down`, `:unreachable`): it may be dead, slow or cut off, and
    the others cannot tell which. It is reported (`[:hotcode, :cluster, :node_down]`, audit
    `:cluster_node_down`) and left alone: a partition must not make two halves undo each other.

  Which release "most nodes run" breaks a tie by the release that changed most recently.

  ## Converging forward

      config :hotcode,
        convergence: [mode: :converge, after_ms: 60_000, attempts: 3, backoff_ms: 5_000]

  `:converge` does everything `:report` does, and a node that is **behind** catches up by
  itself. Versions are labels, not ordered, so direction comes from history: node X is ahead of
  node Y when Y's release is in X's `releases` (X's hot patches plus the releases its image
  declares). A node pulls only when all of this holds:

  * the reachable (`:up`) nodes form one lineage: exactly one release is ahead of all the
    others and every other node's release is in its history. Two releases that are not in each
    other's history (a fork) are never resolved: `[:hotcode, :cluster, :cannot_converge]` and
    audit `:cluster_cannot_converge`, once, after `after_ms`;
  * this node is behind it, for `after_ms` (the clock restarts when a roll ends);
  * no roll is in progress (the roll lock is taken for the pull), this node is not locked or in
    failure lockout (`Hotcode.Guard`), and its loader answers at once;
  * it is not already pulling (one attempt at a time per node), and the first attempt waits a
    random part of `backoff_ms` so that many lagging nodes do not pull at the same instant.

  What it pulls is the **signed envelope** of every release it lacks, in order, from a random
  node that is ahead and reachable, read from that node's `store_dir` (`Hotcode.Store.stored/0`,
  `Hotcode.Store.envelope/1`). A node without `store_dir` keeps no envelope after a deploy and
  cannot be pulled from. The bytes are not trusted: each one goes through this node's own
  `Hotcode.Loader.deploy_binary/2`, with its threshold, audience, replay counter, base,
  `requires`, policy, analyzer blocks and `before_deploy` hook (no `Hotcode.Health` gate: that
  belongs to a roll, and this is one node deploying for itself).

  An envelope expires (`--ttl-minutes`, 15 by default), which limits how long a signed patch may
  be deployed. A patch that is **live** on the peer it is pulled from was deployed in time, so its
  expiry does not stop a node from catching up with it: the peer's loader must name that exact
  statement (version and `seq`) among its live patches, and one that was rolled back there is not
  pulled. `convergence: [expired: :refuse]` holds a catch-up to the deadline too: an envelope
  pulled after it is refused as `:expired`, at once and for good, and a node that starts later
  than that stays behind.

  A node that joins during a roll waits for it to end: the peer it would pull from is asked first.
  When the process or the node that runs a roll dies in the middle of it, the others notice, record
  `:cluster_roll_interrupted`, and converge as after any roll.

  ## What the image already contains

  When a peer runs a patch this node does not list, the node compares the code: if every module
  the peer's patches touched is the same here, its image was built with them, and they count as
  releases of this node (`Hotcode.Cluster.contained_releases/0`). An image that contains more than
  the patches (newer commits) must still declare them: `config :hotcode, releases: [...]`.

  A node on the head release **without** an earlier patch that the others run (it was away when
  that one rolled, and a later one to other modules still fitted) is in `lineage().partial`. It is
  not ready, and it cannot catch up by itself, because its replay counter is past the missing patch:
  `[:hotcode, :cluster, :release_missing]`, audit `:cluster_release_missing`, once, after
  `after_ms`. `Hotcode.Rollout` refuses a roll over nodes that do not run the same code, so this
  takes a deploy to single nodes.

  At most `attempts` pulls, `backoff_ms` apart and doubling each time; then the node stops and
  alerts: `[:hotcode, :cluster, :converge_failed]`, audit `:cluster_converge_failed` with the
  reason (`:expired`, `{:base_mismatch, _}`, `{:blocked, _}`, `{:requires_not_applied, _}`,
  `{:insufficient_signatures, _}`, `:no_stored_envelope`, ...). Every attempt is audited as
  `:cluster_converge_attempt`. The count resets when the cluster is on one release again or a
  new roll starts. A refused envelope counts toward `Hotcode.Guard`'s failure lockout like any
  other (5 in a minute), which is one reason `attempts` defaults to 3.

  `report/0` shows it as `converge: %{state: :idle | :pulling | :failed | :done | :rolled_back |
  :rollback_failed, attempts:, last_error:, auto_rollback:}`.

  ## Deadman rollback

      config :hotcode, convergence: [mode: :auto, after_ms: 60_000, attempts: 3]

  `:auto` does everything `:converge` does, and undoes a release that the cluster could not
  follow, but ONLY a release whose signed statement carries `"auto_rollback"`
  (`mix hotcode.build --auto-rollback-after 120s`): the signers authorized that undo when they
  signed the deploy. The stack entry of such a release keeps the policy, its `seq` and when it
  was applied on each node (`Hotcode.Loader.status/0`, `head`). Without it nothing is ever undone.

  The coordinator is the lowest node name among the nodes that run the head release; every
  other node only watches. It acts when all of this holds, in this order:

  * the reachable nodes form one line (`lineage/0` is `:behind`), never a fork;
  * the head's entry on this node carries the policy, was applied after the last automatic
    rollback (no cascade) and was not acted on already (`{version, seq}`);
  * the policy's `after_ms` has passed since this node applied it, and every lagging node has
    been on its release at least that long;
  * a strict majority of the nodes in the table (`expected_nodes` included) is `:up`;
  * no unreachable node was last seen running the head, and no node at all runs a patch that
    `requires` it;
  * every lagging node answers that it gave up pulling (`converge.state == :failed`, or the
    policy's `attempts` reached);
  * the roll lock (`{Hotcode.Rollout, _}`, what a roll holds) is free on every node involved,
    taken without waiting, and held for the undo.

  Then `Hotcode.Loader.auto_rollback/2` runs on each node on the head, which checks again,
  locally: mode `:auto`, this exact entry on top, policy present, not required by a newer entry,
  not locked. Afterwards audit `:cluster_auto_rollback` (coordinator, version, seq, nodes,
  laggards, why), telemetry `[:hotcode, :cluster, :auto_rollback]` (metadata `result: :ok |
  :error`), and on every node `report().converge` is `%{state: :rolled_back, auto_rollback:
  info}`. If any node refuses or fails, `:cluster_auto_rollback_failed` and `:rollback_failed`
  instead, and nothing is retried for that release: an operator decides.
  """

  use GenServer
  require Logger

  @table __MODULE__
  @default [
    mode: :report,
    after_ms: 60_000,
    interval_ms: 10_000,
    attempts: 3,
    backoff_ms: 5_000,
    expired: :live
  ]
  # a roll that never says it ended (the coordinator died) stops being a roll after this long
  @roll_max_ms 900_000
  # the clock ticks often and cheaply; a probe of the cluster is only made every `interval_ms`
  # (read each time, so a setting that changes later takes effect)
  @granularity 250
  # a loader that does not answer its status this fast is busy: no pull now
  @loader_busy_ms 1_000
  @peer_timeout 10_000

  def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc "The table as a list of maps, see `Hotcode.Cluster.members/0`."
  def members do
    now = now()

    @table
    |> safe_tab2list()
    |> Enum.map(fn {node, row} ->
      %{
        node: node,
        status: row.status,
        version: row.version,
        releases: row.releases,
        seen_ms_ago: now - row.seen,
        on_version_ms: now - row.since,
        diverged_ms: row.diverged_since && now - row.diverged_since,
        metadata: Map.get(row, :metadata) || %{},
        spread: Map.get(row, :spread)
      }
    end)
    |> Enum.sort_by(& &1.node)
  end

  @doc """
  What the convergence check concluded: `%{mode:, diverged?:, versions:, majority:, rolling?:,
  down:, converge: %{state:, attempts:, last_error:, auto_rollback:}}`.
  """
  def report, do: GenServer.call(__MODULE__, :report)

  @doc """
  How the releases of the reachable nodes relate, from this node's table:

      %{state: :converged | :behind | :forked | :empty,
        head: version | nil,   # the one release ahead of all others (:behind, :converged)
        heads: [version],      # releases nothing is ahead of (more than one: :forked)
        ahead: [node],         # reachable nodes on `head`
        behind: [node],        # reachable nodes behind it
        partial: [node],       # nodes on `head` without an earlier patch that others on it run
        up: n, known: n}       # nodes reachable now / nodes in the table

  `:behind` means a clean chain: every node not on `head` runs a release in `head`'s history.
  """
  def lineage do
    rows = safe_tab2list(@table)
    lin = lineage(rows)
    Map.put(lin, :partial, partial(rows, lin))
  end

  # On the head release by name, but without the code of a patch that another node on it runs: the
  # patch rolled while this node was away, and a later one to other modules still fitted.
  # Every node lists what it runs or was found to contain, so names are enough here.
  defp partial(_rows, %{head: nil}), do: []

  defp partial(rows, %{head: head}) do
    on_head = for {n, %{status: :up, version: ^head} = r} <- rows, do: {n, r}
    hot = on_head |> Enum.flat_map(fn {_, r} -> hot(r) end) |> Enum.uniq()
    for {n, r} <- on_head, hot -- r.releases != [], do: n
  end

  # the patches hot-deployed on a node (`releases` also has those its image contains)
  defp hot(row), do: Map.get(row, :hot) || []

  @doc false
  # the raw rows of the table, `[{node, row}]` (what `Hotcode.Spread` reads its view from)
  def rows, do: safe_tab2list(@table)

  @doc false
  # `lineage/0` of any rows of the same shape (the spread simulation uses it on its own rows)
  def lineage_of(rows), do: lineage(rows)

  @doc false
  # tells the peers' tables about this node's release now
  def announce, do: send(__MODULE__, :announce)

  @doc false
  # the same, and returns once the peers have been told (`Hotcode.Spread`: an outcome must be
  # out before the slot it held is given up)
  def announce_now do
    GenServer.call(__MODULE__, :announce_now, 10_000)
  catch
    :exit, _ -> send(__MODULE__, :announce)
  end

  @doc false
  # probes `nodes` now and returns the whole table (`Hotcode.Spread`, under a slot: the group's
  # latest word before deploying)
  def refresh(nodes) do
    GenServer.call(__MODULE__, {:refresh, nodes}, 10_000)
  catch
    :exit, _ -> rows()
  end

  @doc false
  # `by`: the process that runs the roll (or its node). When it dies the roll is over.
  def rolling(nodes, on?, by \\ node()) do
    for n <- nodes, do: GenServer.cast({__MODULE__, n}, {:rolling, on?, by})
    :ok
  end

  @doc false
  # the telemetry handler: runs inside the loader, so it only sends a message
  def handle_audit(_event, _measurements, %{event: e}, _config)
      when e in [:deployed, :rolled_back],
      do: announce()

  def handle_audit(_, _, _, _), do: :ok

  # -- server ---------------------------------------------------------------------------------

  @impl true
  def init(nil) do
    :ets.new(@table, [:named_table, :protected, :set, read_concurrency: true])
    :net_kernel.monitor_nodes(true)

    :telemetry.attach(
      {__MODULE__, :audit},
      [:hotcode, :audit],
      &__MODULE__.handle_audit/4,
      nil
    )

    :ok = backend().init()
    send(self(), :announce)
    send(self(), :probe)
    Process.send_after(self(), :tick, @granularity)

    {:ok,
     %{
       rolling_until: nil,
       # who runs that roll: {node, monitor | nil}
       roller: nil,
       alerted?: false,
       compare: %{ref: nil, key: nil, next_at: nil},
       partial: %{since: nil, alerted?: false},
       alerted_down: MapSet.new(),
       majority: nil,
       last_probe: now(),
       converge: fresh_converge(),
       deadman: fresh_deadman()
     }}
  end

  # ref: the deadman process in flight; next_at: no new try before; done: {version, seq} already
  # acted on (never twice); disarmed_at: only a head applied after the last auto rollback arms it
  defp fresh_deadman,
    do: %{ref: nil, plan: nil, next_at: nil, done: MapSet.new(), disarmed_at: nil}

  defp fresh_converge,
    do: %{
      state: :idle,
      attempts: 0,
      last_error: nil,
      auto_rollback: nil,
      lag_since: nil,
      next_at: nil,
      ref: nil,
      source: nil,
      fork_since: nil,
      fork_alerted?: false
    }

  @impl true
  def terminate(_reason, _st), do: :telemetry.detach({__MODULE__, :audit})

  @impl true
  def handle_call(:report, _from, st), do: {:reply, report_of(st), st}

  def handle_call(:announce_now, _from, st) do
    {:noreply, st} = handle_info(:announce, st)
    {:reply, :ok, st}
  end

  def handle_call({:refresh, nodes}, _from, st) do
    for {n, r} <- backend().probe(nodes), do: record(n, r)
    {:reply, rows(), st}
  end

  @impl true
  def handle_cast({:rolling, true, by}, st) do
    # a new roll: whatever this node was trying to catch up to is no longer the question
    st = watch_roller(st, by)
    {:noreply, %{st | rolling_until: now() + @roll_max_ms, converge: restart_converge(st)}}
  end

  def handle_cast({:rolling, false, _by}, st), do: {:noreply, roll_ended(st)}

  # the coordinator of an auto rollback tells every node what it did: each one reports it, and
  # none of them acts again on a release applied before it (no cascade down the stack)
  def handle_cast({:auto_rolled_back, info}, st) do
    state = if info.result == :ok, do: :rolled_back, else: :rollback_failed
    dm = st.deadman

    {:noreply,
     %{
       st
       | converge: %{st.converge | state: state, auto_rollback: info},
         deadman: %{
           dm
           | done: MapSet.put(dm.done, {info.version, info.seq}),
             disarmed_at: now()
         }
     }}
  end

  def handle_cast({:announce, node, status}, st) do
    record(node, {:ok, status})
    {:noreply, evaluate(st)}
  end

  @impl true
  def handle_info(:tick, st) do
    # the syn backend's probe reads a local table: every tick, it costs no network
    st =
      if now() - st.last_probe >= setting(:interval_ms) or
           backend() != Hotcode.Cluster.Members.Local,
         do: probe(st),
         else: st

    Process.send_after(self(), :tick, @granularity)
    {:noreply, evaluate(st)}
  end

  # probes now, without moving the periodic tick
  def handle_info(:probe, st), do: {:noreply, st |> probe() |> evaluate()}

  def handle_info(:announce, st) do
    # this node's own release first, then the peers are told
    case local_status() do
      {:ok, status} ->
        record(node(), {:ok, status})
        backend().announce(status)

      # the loader is busy (a deploy): say it once it answers, or a change could go unheard
      # until the next probe (with the syn backend there is no other)
      _ ->
        Process.send_after(self(), :announce, 500)
    end

    {:noreply, evaluate(st)}
  end

  def handle_info({:nodeup, _node}, st) do
    send(self(), :probe)
    {:noreply, st}
  end

  def handle_info({:nodedown, node}, st) do
    case :ets.lookup(@table, node) do
      [{^node, row}] -> put(node, %{row | status: :down})
      [] -> :ok
    end

    st = if match?({^node, _}, st.roller), do: roller_lost(st), else: st
    {:noreply, evaluate(st)}
  end

  # the process that ran the roll ended without saying the roll had
  def handle_info({:DOWN, ref, :process, _pid, _reason}, %{roller: {_node, ref}} = st),
    do: {:noreply, roller_lost(st)}

  # the end of a comparison with the peers' live patches
  def handle_info({:DOWN, ref, :process, _pid, reason}, %{compare: %{ref: ref}} = st),
    do: {:noreply, compared(st, reason)}

  # the end of a pull
  def handle_info({:DOWN, ref, :process, _pid, reason}, %{converge: %{ref: ref}} = st) do
    result =
      case reason do
        {:converge, result} -> result
        other -> {:error, {:crashed, other}, %{}}
      end

    st = %{st | converge: pulled(st.converge, result)}
    # this node's own row, at once (the announcement of a deploy also does it)
    send(self(), :announce)
    {:noreply, st}
  end

  # the end of a deadman run
  def handle_info({:DOWN, ref, :process, _pid, reason}, %{deadman: %{ref: ref}} = st) do
    result =
      case reason do
        {:deadman, result} -> result
        other -> {:error, %{crashed: other}}
      end

    st = deadman_done(st, result)
    send(self(), :probe)
    {:noreply, st}
  end

  def handle_info(_other, st), do: {:noreply, st}

  # -- a roll in progress ---------------------------------------------------------------------

  defp watch_roller(st, by) do
    st = forget_roller(st)

    case by do
      pid when is_pid(pid) -> %{st | roller: {node(pid), Process.monitor(pid)}}
      # a peer on an older Hotcode names its node only
      node when is_atom(node) -> %{st | roller: {node, nil}}
    end
  end

  defp forget_roller(%{roller: {_node, ref}} = st) when is_reference(ref) do
    Process.demonitor(ref, [:flush])
    %{st | roller: nil}
  end

  defp forget_roller(st), do: %{st | roller: nil}

  defp roll_ended(st) do
    # the clock of "diverged for too long" starts when the roll ends
    for {node, row} <- safe_tab2list(@table), do: put(node, %{row | diverged_since: nil})
    send(self(), :probe)
    st = forget_roller(st)
    %{st | rolling_until: nil, converge: restart_converge(st)}
  end

  # Whoever ran the roll is gone in the middle of it: nobody will finish it or undo it, so what
  # this node does about being behind starts now, not when the roll would have timed out.
  defp roller_lost(%{roller: {node, _}} = st) do
    Logger.warning(
      "hotcode: the roll run by #{node} was interrupted: its process or node went away; " <>
        "nodes may be on different releases"
    )

    :telemetry.execute([:hotcode, :cluster, :roll_interrupted], %{}, %{coordinator: node})
    Hotcode.Audit.record(:cluster_roll_interrupted, %{coordinator: node})
    roll_ended(st)
  end

  # -- probing --------------------------------------------------------------------------------

  defp probe(st) do
    expected = Application.get_env(:hotcode, :expected_nodes, [])
    nodes = Enum.uniq([node() | Node.list()] ++ expected)

    # {:ok, status} | :down | :unreachable | :tooling (a node without Hotcode: a shell, the CLI)
    for {n, r} <- backend().probe(nodes), do: record(n, r)
    %{st | last_probe: now()}
  end

  defp backend, do: Hotcode.Cluster.Members.Backend.module()

  defp local_status do
    {:ok, Hotcode.Loader.status()}
  catch
    _, _ -> :error
  end

  defp record(node, {:ok, %{version: version} = status}) do
    releases = Map.get(status, :releases, []) ++ Map.get(status, :history, [])
    now = now()
    # the patch on top there (with its signed deadman policy), and what its stack depends on
    signed = %{
      hot: Map.get(status, :history, []),
      head: Map.get(status, :head),
      required: Map.get(status, :required, []),
      # what the node says about itself (`Hotcode.Spread.Metadata`) and about the spread of a
      # release (`Hotcode.Spread`; nil on older peers)
      metadata: Map.get(status, :metadata) || %{},
      spread: Map.get(status, :spread)
    }

    row =
      case :ets.lookup(@table, node) do
        [{^node, %{version: ^version} = old}] ->
          Map.merge(%{old | status: :up, releases: releases, seen: now}, signed)

        _ ->
          # a new release on this node: the divergence clock starts over
          Map.merge(
            %{
              status: :up,
              version: version,
              releases: releases,
              seen: now,
              since: now,
              diverged_since: nil
            },
            signed
          )
      end

    put(node, row)
  end

  defp record(_node, :tooling), do: :ok

  defp record(node, status) when status in [:down, :unreachable] do
    case :ets.lookup(@table, node) do
      [{^node, row}] ->
        put(node, %{row | status: status})

      [] ->
        put(node, %{
          status: status,
          version: nil,
          releases: [],
          hot: [],
          seen: now(),
          since: now(),
          diverged_since: nil,
          head: nil,
          required: [],
          metadata: %{},
          spread: nil
        })
    end
  end

  # -- convergence ----------------------------------------------------------------------------

  defp evaluate(st) do
    mode = setting(:mode)
    rows = safe_tab2list(@table)
    st = alert_nodes(st, rows, mode)

    cond do
      mode == :off -> %{st | alerted?: false}
      rolling?(st) -> st
      true -> st |> compare(rows) |> alert_partial(rows) |> act(rows, mode)
    end
  end

  defp act(st, rows, :converge), do: st |> judge(rows) |> converge()
  defp act(st, rows, :auto), do: st |> judge(rows) |> converge() |> deadman()

  # a release spreading by its signed policy is diverged on purpose: `Hotcode.Spread` drives it,
  # and reports it; releases without a policy converge forward as in :converge
  defp act(st, rows, :spread) do
    if Hotcode.Spread.active?(), do: converge(st), else: st |> judge(rows) |> converge()
  end

  defp act(st, rows, _alert), do: judge(st, rows)

  defp judge(st, rows) do
    up = for {n, %{status: :up} = r} <- rows, do: {n, r}
    majority = majority(up)
    now = now()

    # a node off the majority starts its clock (and keeps it while it stays off)
    for {n, r} <- up, do: divergence_clock(n, r, majority, now)

    off =
      for {n, r} <- safe_tab2list(@table), r.status == :up, r.diverged_since != nil, do: {n, r}

    late = Enum.filter(off, fn {_n, r} -> now - r.diverged_since >= setting(:after_ms) end)
    alert_divergence(%{st | majority: majority}, rows, off, late)
  end

  defp divergence_clock(n, %{version: v, diverged_since: since} = r, majority, _now)
       when v == majority and since != nil,
       do: put(n, %{r | diverged_since: nil})

  defp divergence_clock(n, %{version: v, diverged_since: nil} = r, majority, now)
       when v != majority,
       do: put(n, %{r | diverged_since: now})

  defp divergence_clock(_n, _r, _majority, _now), do: :ok

  defp alert_divergence(%{alerted?: false} = st, rows, _off, [_ | _] = late) do
    diverged(rows, st.majority, Enum.map(late, &elem(&1, 0)))
    %{st | alerted?: true}
  end

  defp alert_divergence(%{alerted?: true} = st, _rows, [], _late) do
    converged(st.majority)
    %{st | alerted?: false}
  end

  defp alert_divergence(st, _rows, _off, _late), do: st

  defp majority([]), do: nil

  defp majority(up) do
    up
    |> Enum.group_by(fn {_n, r} -> r.version end)
    |> Enum.max_by(fn {_v, rs} ->
      {length(rs), rs |> Enum.map(fn {_n, r} -> r.since end) |> Enum.max()}
    end)
    |> elem(0)
  end

  defp diverged(rows, majority, off) do
    versions = for {n, r} <- rows, r.status == :up, into: %{}, do: {n, r.version}

    Logger.warning(
      "hotcode: the cluster is not on one release (most nodes run #{inspect(majority)}; " <>
        "off it: #{inspect(off)}; every node: #{inspect(versions)})"
    )

    meta = %{versions: versions, majority: majority, off: off}
    :telemetry.execute([:hotcode, :cluster, :diverged], %{nodes: map_size(versions)}, meta)
    Hotcode.Audit.record(:cluster_diverged, meta)
  end

  defp converged(majority) do
    Logger.info("hotcode: the cluster is on one release again (#{inspect(majority)})")
    :telemetry.execute([:hotcode, :cluster, :converged], %{}, %{version: majority})
    Hotcode.Audit.record(:cluster_converged, %{version: majority})
  end

  # a node that went away is reported once, and left alone
  defp alert_nodes(st, rows, mode) do
    down = for {n, %{status: s}} <- rows, s in [:down, :unreachable], do: n
    new = Enum.reject(down, &MapSet.member?(st.alerted_down, &1))

    if mode != :off do
      for n <- new do
        Logger.warning("hotcode: node #{n} is not answering; it is left alone, nothing is undone")
        :telemetry.execute([:hotcode, :cluster, :node_down], %{}, %{node: n})
        Hotcode.Audit.record(:cluster_node_down, %{down: n})
      end
    end

    %{st | alerted_down: MapSet.new(down)}
  end

  # -- what this node's image contains ----------------------------------------------------------

  # A peer runs patches this node does not list. Either it lacks them, or its image was built with
  # their code: told apart once per change by comparing the code (`Hotcode.Live`), which changes
  # nothing on either node. What is found is published with this node's status.
  defp compare(%{compare: c} = st, rows) do
    mine = for {n, r} <- rows, n == node(), v <- hot(r), do: v
    peers = for {n, %{status: :up} = r} <- rows, n != node(), hot(r) != [], do: {hot(r), n}
    stacks = peers |> Enum.map(&elem(&1, 0)) |> Enum.uniq() |> Enum.sort()
    missing = List.flatten(stacks) -- (mine ++ Hotcode.Cluster.declared_releases())
    key = {stacks, mine}

    cond do
      missing == [] or c.ref != nil or key == c.key ->
        st

      c.next_at != nil and now() < c.next_at ->
        st

      true ->
        # one peer per distinct stack is enough
        sources = peers |> Enum.shuffle() |> Enum.uniq_by(&elem(&1, 0)) |> Enum.map(&elem(&1, 1))
        {_pid, ref} = spawn_monitor(fn -> exit({:compared, compare_with(sources)}) end)
        %{st | compare: %{ref: ref, key: key, next_at: nil}}
    end
  end

  # -> {:ok, versions compared, versions this node contains} | {:error, reason}
  defp compare_with(sources) do
    here = Hotcode.Live.here(Hotcode.Loader.tracked())
    mine = Hotcode.Loader.status().history

    Enum.reduce_while(sources, {:ok, [], []}, fn n, {:ok, asked, contained} ->
      case remote(n, Hotcode.Loader, :live, []) do
        entries when is_list(entries) ->
          {:cont,
           {:ok, Enum.map(entries, & &1.version) ++ asked,
            (Hotcode.Live.contained(entries, here) -- mine) ++ contained}}

        other ->
          {:halt, {:error, other}}
      end
    end)
  end

  defp compared(%{compare: c} = st, {:compared, {:ok, asked, contained}}) do
    before = Hotcode.Cluster.verified_releases()
    now = Enum.uniq((before -- asked) ++ contained)
    Hotcode.Cluster.put_verified(now)

    if now -- before != [] do
      Logger.info("hotcode: this node already runs the code of #{inspect(now -- before)}")
      Hotcode.Audit.record(:cluster_code_contained, %{releases: now -- before})
    end

    if now != before, do: send(self(), :announce)
    %{st | compare: %{c | ref: nil}}
  end

  # asked again later: a peer that went away, was busy, or runs an older Hotcode
  defp compared(%{compare: c} = st, reason) do
    Logger.debug("hotcode: could not compare code with a peer (#{inspect(reason, limit: 6)})")
    %{st | compare: %{c | ref: nil, key: nil, next_at: now() + setting(:interval_ms)}}
  end

  # A node on the head release that lacks an earlier one never gets it by itself (its replay
  # counter is past it): said once, after `after_ms`, and again only after it was solved.
  defp alert_partial(%{partial: p} = st, rows) do
    case partial(rows, lineage(rows)) do
      [] ->
        %{st | partial: %{since: nil, alerted?: false}}

      nodes ->
        since = p.since || now()
        late? = now() - since >= setting(:after_ms)
        if late? and not p.alerted?, do: release_missing(rows, nodes)
        %{st | partial: %{since: since, alerted?: p.alerted? or late?}}
    end
  end

  defp release_missing(rows, nodes) do
    all = for {n, r} <- rows, r.status == :up, into: %{}, do: {n, r.releases}
    hot = for {_, r} <- rows, r.status == :up, v <- hot(r), uniq: true, do: v
    missing = Map.new(nodes, &{&1, hot -- all[&1]})

    Logger.error(
      "hotcode: nodes run the latest release without an earlier one (#{inspect(missing)}); " <>
        "they do not catch up by themselves: replace them (without their store_dir), or roll back"
    )

    :telemetry.execute([:hotcode, :cluster, :release_missing], %{nodes: length(nodes)}, %{
      missing: missing
    })

    Hotcode.Audit.record(:cluster_release_missing, %{missing: missing})
  end

  # -- lineage --------------------------------------------------------------------------------

  defp lineage(rows) do
    up = for {n, %{status: :up} = r} <- rows, do: {n, r}
    base = %{head: nil, heads: [], ahead: [], behind: [], up: length(up), known: length(rows)}

    # releases that no reachable node is ahead of. "ahead" depends only on a row's version and
    # history, so it is judged over the distinct pairs (a handful), not node by node: a cluster of
    # hundreds of nodes asks this on every tick of every node
    distinct = distinct(up)

    heads =
      for r <- distinct,
          not Enum.any?(distinct, fn o -> ahead?(o, r) end),
          uniq: true,
          do: r.version

    versions = up |> Enum.map(fn {_n, r} -> r.version end) |> Enum.uniq()

    cond do
      up == [] ->
        Map.put(base, :state, :empty)

      length(versions) == 1 ->
        [v] = versions

        %{base | head: v, heads: [v], ahead: Enum.map(up, &elem(&1, 0))}
        |> Map.put(:state, :converged)

      true ->
        one_line(base, up, heads)
    end
  end

  defp one_line(base, up, [head] = heads) do
    {on_head, others} = Enum.split_with(up, fn {_n, r} -> r.version == head end)

    # a clean chain: every other node runs a release in the history of the head
    head_rows = distinct(on_head)
    clean? = Enum.all?(distinct(others), fn r -> behind_one_of?(r, head_rows) end)

    if clean? do
      %{
        base
        | head: head,
          heads: heads,
          ahead: Enum.map(on_head, &elem(&1, 0)),
          behind: Enum.map(others, &elem(&1, 0))
      }
      |> Map.put(:state, :behind)
    else
      %{base | heads: heads} |> Map.put(:state, :forked)
    end
  end

  defp one_line(base, _up, heads),
    do: %{base | heads: Enum.sort_by(heads, &to_string/1)} |> Map.put(:state, :forked)

  defp behind_one_of?(row, head_rows), do: Enum.any?(head_rows, fn h -> ahead?(h, row) end)

  defp distinct(rows),
    do:
      rows
      |> Enum.map(fn {_n, r} -> %{version: r.version, releases: r.releases} end)
      |> Enum.uniq()

  # x is ahead of y: y's release is in x's history (a node with no hot patch is behind anything)
  defp ahead?(x, y),
    do:
      x.version != nil and x.version != y.version and
        (y.version == nil or y.version in x.releases)

  # -- converging forward ---------------------------------------------------------------------

  defp converge(st) do
    rows = safe_tab2list(@table)
    lin = lineage(rows)
    cv = st.converge
    now = now()

    %{st | converge: converge_lineage(lin, cv, rows, now)}
  end

  defp converge_lineage(%{state: :converged}, cv, _rows, _now) do
    %{cv | attempts: 0, lag_since: nil, next_at: nil, fork_since: nil, fork_alerted?: false}
    |> settle_state()
  end

  defp converge_lineage(%{state: :forked} = lin, cv, rows, now) do
    %{cv | lag_since: nil, next_at: nil, fork_since: cv.fork_since || now}
    |> alert_fork(lin, rows, now)
  end

  defp converge_lineage(%{state: :behind} = lin, cv, rows, now) do
    cv = %{cv | fork_since: nil, fork_alerted?: false}

    cond do
      # in :spread mode a release whose signed statement carries a rollout policy is pulled
      # by `Hotcode.Spread`, at the pace the policy sets, never by the catch-up below
      setting(:mode) == :spread and spread_policy?(rows, lin.head) ->
        %{cv | lag_since: nil, next_at: nil}

      # an image baked from a tree with the head release in it: the node runs that code already
      # (cold), and the envelopes no longer fit it
      lin.head in Hotcode.Cluster.contained_releases() ->
        %{cv | lag_since: nil, next_at: nil}

      node() in lin.behind ->
        maybe_pull(cv, lin, rows, now)

      true ->
        %{cv | lag_since: nil, next_at: nil}
    end
  end

  defp converge_lineage(%{state: :empty}, cv, _rows, _now), do: cv

  # a fork is alerted once, after `after_ms`
  defp alert_fork(%{fork_alerted?: false} = cv, lin, rows, now) do
    if now - cv.fork_since >= setting(:after_ms) do
      cannot_converge(rows, lin)
      %{cv | fork_alerted?: true}
    else
      cv
    end
  end

  defp alert_fork(cv, _lin, _rows, _now), do: cv

  defp spread_policy?(rows, head),
    do:
      Enum.any?(rows, fn {_n, r} ->
        match?(%{version: ^head, rollout: %{}}, Map.get(r, :head))
      end)

  # the cluster is on one release: a pull that got it there stays :done, a failure is over
  defp settle_state(%{ref: ref} = cv) when ref != nil, do: cv
  defp settle_state(%{state: s} = cv) when s in [:done, :rolled_back, :rollback_failed], do: cv
  defp settle_state(cv), do: %{cv | state: :idle}

  # a new roll, or the end of one: the attempts start over (a pull in flight finishes)
  defp restart_converge(%{converge: cv}),
    do: %{
      cv
      | attempts: 0,
        lag_since: nil,
        next_at: nil,
        fork_since: nil,
        fork_alerted?: false,
        state: if(cv.ref, do: :pulling, else: :idle)
    }

  defp maybe_pull(cv, lin, rows, now) do
    cv = %{cv | lag_since: cv.lag_since || now}

    cond do
      # one attempt at a time; and a node that gave up waits for a new roll or for convergence
      cv.ref != nil or cv.state in [:failed, :rolled_back, :rollback_failed] ->
        cv

      now - cv.lag_since < setting(:after_ms) ->
        cv

      # the first attempt waits a random part of the backoff: lagging nodes do not all pull at once
      cv.next_at == nil ->
        %{cv | next_at: now + :rand.uniform(max(div(setting(:backoff_ms), 2), 1))}

      now < cv.next_at ->
        cv

      guard() != :ok ->
        cv

      true ->
        start_pull(cv, lin, rows)
    end
  end

  defp start_pull(cv, lin, rows) do
    sources =
      for n <- Enum.shuffle(lin.ahead),
          {^n, r} <- [List.keyfind(rows, n, 0)],
          do: {n, r.releases}

    head = lin.head
    {_pid, ref} = spawn_monitor(fn -> exit({:converge, pull(sources, head)}) end)
    %{cv | ref: ref, state: :pulling}
  end

  # the kill switch and the failure lockout: this node takes nothing now, pulled or pushed
  defp guard do
    Hotcode.Guard.check()
  catch
    :exit, _ -> {:error, :guard_unavailable}
  end

  @doc false
  # Runs in its own process ON the lagging node: takes the roll lock on this node (a roll that
  # targets it holds the same lock), then fetches and deploys, through this node's own loader, the
  # signed envelopes of every release in `head`'s line that it lacks.
  # -> {:ok, info} | {:skip, reason} | {:error, reason, info}
  def pull(sources, head) do
    with {:ok, mine} <- applied_here(),
         :ok <- roll_lock() do
      try do
        pull_locked(sources, head, mine)
      after
        :global.del_lock({Hotcode.Rollout, self()}, [node()])
      end
    end
  end

  defp pull_locked(sources, head, mine) do
    with {:ok, source, versions} <- plan(sources, head, mine, []),
         :ok <- roll_over(source),
         {:ok, live} <- live_on(source, head),
         do: deploy_all(source, versions, live, [])
  end

  # A node that joined during a roll was not told about it, and the release it sees on a peer may
  # be about to be undone: pulled now, this node would keep it and give it back to the others.
  defp roll_over(source) do
    case remote(source, __MODULE__, :report, []) do
      %{rolling?: true} -> {:skip, {:roll_in_progress, source}}
      _ -> :ok
    end
  end

  # [{version, seq}] the source runs now, asked after its roll ended. A head that is gone from
  # there was undone since the table was read. A peer on an older Hotcode cannot say: nothing it
  # sends may then have expired.
  defp live_on(source, head) do
    case remote(source, Hotcode.Loader, :live, []) do
      entries when is_list(entries) ->
        live = for %{version: v, seq: s} <- entries, do: {v, s}
        if List.keymember?(live, head, 0), do: {:ok, live}, else: {:skip, {:undone, head}}

      _ ->
        {:ok, []}
    end
  end

  @doc false
  def applied_here do
    case GenServer.call(Hotcode.Loader, :status, @loader_busy_ms) do
      %{version: v, history: h} = st -> {:ok, Enum.reject([v | h], &is_nil/1) ++ st.releases}
    end
  catch
    :exit, _ -> {:skip, :loader_busy}
  end

  # the same lock `Hotcode.Rollout` holds on every node it rolls
  defp roll_lock do
    if :global.set_lock({Hotcode.Rollout, self()}, [node()], 0),
      do: :ok,
      else: {:skip, :roll_in_progress}
  end

  # the first source, in random order, whose store holds every release this node lacks up to head
  @doc false
  def plan([], head, _mine, tried),
    do: {:error, :no_stored_envelope, %{head: head, tried: Enum.reverse(tried)}}

  def plan([{source, live} | rest], head, mine, tried) do
    case remote(source, Hotcode.Store, :stored, []) do
      {:ok, stored} ->
        stored
        |> stored_line(live, mine, head)
        |> plan_from(source, {rest, head, mine, tried})

      other ->
        plan(rest, head, mine, [{source, other} | tried])
    end
  end

  # the releases of `stored` this node lacks, up to `head`, or nil when `head` is not stored
  defp stored_line(stored, live, mine, head) do
    stored
    |> Enum.map(& &1.version)
    |> Enum.uniq()
    |> Enum.filter(&(&1 in live and &1 not in mine))
    |> Enum.split_while(&(&1 != head))
    |> up_to_head(head)
  end

  defp up_to_head({_before, []}, _head), do: nil
  defp up_to_head({before, _at}, head), do: before ++ [head]

  defp plan_from(nil, source, {rest, head, mine, tried}),
    do: plan(rest, head, mine, [{source, {:not_stored, head}} | tried])

  defp plan_from(versions, source, _next), do: {:ok, source, versions}

  defp deploy_all(source, [], _live, done),
    do: {:ok, %{source: source, versions: Enum.reverse(done)}}

  defp deploy_all(source, [version | rest], live, done) do
    info = %{source: source, version: version, applied: Enum.reverse(done)}

    with {:ok, envelope} when is_binary(envelope) <-
           remote(source, Hotcode.Store, :envelope, [version]),
         # untrusted bytes: verified here exactly like any deploy that reaches this node
         {:ok, _report} <- Hotcode.Loader.deploy_binary(envelope, live_opt(live, version)) do
      deploy_all(source, rest, live, [version | done])
    else
      {:error, reason} -> {:error, reason, info}
      other -> {:error, {:unexpected, other}, info}
    end
  end

  # The expiry limits how long a signed patch may be deployed. One that a peer runs was deployed
  # in time, so catching up with it is not held to the deadline, unless the operator says so.
  defp live_opt(live, version) do
    case setting(:expired) != :refuse && List.keyfind(live, version, 0) do
      {_, seq} = statement when is_integer(seq) -> [live: statement]
      _ -> []
    end
  end

  @doc false
  def remote(node, mod, fun, args) do
    :erpc.call(node, mod, fun, args, @peer_timeout)
  catch
    :error, {:erpc, reason} -> {:error, {:erpc, reason}}
    :error, {:exception, reason, _} -> {:error, {:exception, reason}}
    :exit, reason -> {:error, {:exit, reason}}
  end

  # what a pull's process said: not counted when it did not start, bounded when it failed
  defp pulled(cv, {:skip, reason}) do
    %{cv | ref: nil, state: :idle, next_at: now() + setting(:backoff_ms), source: nil}
    |> tap(fn _ -> Logger.debug("hotcode: not pulling now (#{inspect(reason)})") end)
  end

  defp pulled(cv, {:ok, %{source: source, versions: versions}}) do
    attempt = cv.attempts + 1

    Logger.info(
      "hotcode: caught up with the cluster: applied #{inspect(versions)} pulled from #{source}"
    )

    Hotcode.Audit.record(:cluster_converge_attempt, %{
      attempt: attempt,
      source: source,
      versions: versions,
      result: :ok
    })

    %{
      cv
      | ref: nil,
        state: :done,
        attempts: attempt,
        last_error: nil,
        lag_since: nil,
        next_at: nil,
        source: source
    }
  end

  defp pulled(cv, {:error, reason, info}) do
    attempt = cv.attempts + 1
    max = setting(:attempts)

    Hotcode.Audit.record(
      :cluster_converge_attempt,
      Map.merge(info, %{attempt: attempt, result: :error, reason: inspect(reason, limit: 8)})
    )

    cv = %{cv | ref: nil, attempts: attempt, last_error: reason, source: info[:source]}

    # refused as expired (`expired: :refuse`): it is expired everywhere, every copy carries the
    # signers' deadline
    if attempt >= max or reason == :expired do
      converge_failed(reason, attempt, info)
      %{cv | state: :failed, next_at: nil}
    else
      backoff = setting(:backoff_ms) * Integer.pow(2, attempt - 1)
      %{cv | state: :idle, next_at: now() + backoff}
    end
  end

  defp converge_failed(reason, attempts, info) do
    Logger.error(
      "hotcode: this node is behind the cluster and could not catch up after #{attempts} " <>
        "attempt(s): #{inspect(reason, limit: 8)}; it stays where it is"
    )

    meta = Map.merge(info, %{reason: reason, attempts: attempts})
    :telemetry.execute([:hotcode, :cluster, :converge_failed], %{attempts: attempts}, meta)

    Hotcode.Audit.record(
      :cluster_converge_failed,
      Map.merge(info, %{reason: inspect(reason, limit: 8), attempts: attempts})
    )
  end

  defp cannot_converge(rows, lin) do
    versions = for {n, r} <- rows, r.status == :up, into: %{}, do: {n, r.version}

    Logger.warning(
      "hotcode: the cluster runs releases that are not in each other's history " <>
        "(#{inspect(lin.heads)}); nothing is pulled, an operator must decide"
    )

    meta = %{heads: lin.heads, versions: versions}
    :telemetry.execute([:hotcode, :cluster, :cannot_converge], %{}, meta)
    Hotcode.Audit.record(:cluster_cannot_converge, meta)
  end

  # -- deadman rollback (mode :auto) ------------------------------------------------------------

  defp deadman(%{deadman: %{ref: ref}} = st) when ref != nil, do: st

  defp deadman(%{deadman: dm} = st) do
    now = now()

    if dm.next_at != nil and now < dm.next_at,
      do: st,
      else: start_deadman(st, deadman_plan(safe_tab2list(@table), dm, now))
  end

  defp start_deadman(%{deadman: dm} = st, {:act, plan}) do
    {_pid, ref} = spawn_monitor(fn -> exit({:deadman, run_deadman(plan)}) end)
    %{st | deadman: %{dm | ref: ref, plan: plan}}
  end

  defp start_deadman(st, {:no, _reason}), do: st

  @doc false
  # Why this node would, or would not, undo the head release now. Every condition is read from this
  # node's own table; what it cannot know from here (did each laggard give up pulling? is a roll
  # holding the lock?) is checked by `run_deadman/1` before anything is touched.
  # -> {:act, plan} | {:no, reason}
  def deadman_plan(rows, dm, now) do
    lin = lineage(rows)
    by_node = Map.new(rows)
    me = by_node[node()]

    with {:lineage, :behind} <- {:lineage, lin.state},
         # only a node that has the head may coordinate; the lowest name among them is the one
         {:ahead, true} <- {:ahead, node() in lin.ahead},
         {:coordinator, true} <- {:coordinator, node() == Enum.min(lin.ahead)},
         # the release on top HERE is the head and its signed statement carries the policy
         {:policy, %{version: v, seq: seq, auto_rollback: %{after_ms: after_ms} = policy} = head}
         when v == lin.head <- {:policy, me && Map.get(me, :head)},
         {:policy, true} <- {:policy, is_integer(head.applied_at)},
         # a release applied before the last auto rollback never arms it again (no cascade)
         {:disarmed, false} <-
           {:disarmed, dm.disarmed_at != nil and head.applied_at <= dm.disarmed_at},
         {:done, false} <- {:done, MapSet.member?(dm.done, {v, seq})},
         elapsed = now - head.applied_at,
         {:deadline, true} <- {:deadline, elapsed >= after_ms},
         # a strict majority of every node this one knows of (expected_nodes included) is visible
         {:quorum, true} <- {:quorum, lin.up * 2 > lin.known},
         # a node last seen running the head that cannot be reached now could not be undone: the
         # cluster would be left split the other way (and a stale view must not elect a second
         # coordinator)
         {:holder_unreachable, []} <-
           {:holder_unreachable, for({n, r} <- rows, r.status != :up, r.version == v, do: n)},
         # every laggard is reachable (lineage counts :up nodes only) and has stood still that long
         {:progressing, []} <-
           {:progressing, for(n <- lin.behind, now - by_node[n].since < after_ms, do: n)},
         # nothing anywhere (a node we cannot see included) depends on the head
         {:required_by, []} <-
           {:required_by, for({n, r} <- rows, v in Map.get(r, :required, []), do: n)} do
      {:act,
       %{
         version: v,
         seq: seq,
         policy: policy,
         ahead: lin.ahead,
         behind: lin.behind,
         up: lin.up,
         known: lin.known,
         elapsed_ms: elapsed
       }}
    else
      {reason, _} -> {:no, reason}
    end
  end

  @doc false
  # Runs in its own process on the coordinator. -> {:skip, reason} | {:ok, info} | {:error, info}
  def run_deadman(plan) do
    with :ok <- laggards_gave_up(plan) do
      undo_locked(plan)
    end
  catch
    :exit, _ -> {:skip, :loader_busy}
  end

  @doc false
  # The undo itself, under the roll lock on every node involved, if the head here is still the
  # plan's. Shared by the deadman and by a halted spread (`Hotcode.Spread`).
  # -> {:skip, reason} | {:ok, info} | {:error, info}
  def undo_locked(plan) do
    lock = {Hotcode.Rollout, self()}
    lock_nodes = Enum.uniq([node() | plan.ahead ++ plan.behind])

    # the same lock a roll holds: never during a roll, and no roll starts during this
    if :global.set_lock(lock, lock_nodes, 0) do
      try do
        # under the lock: still the head here? (another coordinator may just have undone it) and,
        # for a halted spread, still halted? (a resume takes this same lock)
        undo_unless_resumed(plan, Map.get(plan, :guard))
      after
        :global.del_lock(lock, lock_nodes)
      end
    else
      {:skip, :roll_in_progress}
    end
  catch
    :exit, _ -> {:skip, :loader_busy}
  end

  defp undo_unless_resumed(plan, nil), do: undo_if_head(plan)

  defp undo_unless_resumed(plan, guard),
    do: if(guard.() == true, do: undo_if_head(plan), else: {:skip, :resumed})

  defp undo_if_head(plan) do
    case GenServer.call(Hotcode.Loader, :status, @loader_busy_ms) do
      %{head: %{version: v, seq: s}} when v == plan.version and s == plan.seq ->
        plan |> refresh_holders() |> undo_everywhere()

      _ ->
        {:skip, :head_moved}
    end
  catch
    :exit, _ -> {:skip, :loader_busy}
  end

  # `refresh: true` (a halted spread): under the lock nothing can deploy, so the nodes running the
  # release are read again, live, and every one of them is undone, not only those the plan saw
  defp refresh_holders(%{refresh: true} = plan) do
    nodes = Enum.uniq(plan.ahead ++ plan.behind)
    results = :erpc.multicall(nodes, Hotcode.Loader, :status, [], @peer_timeout)

    holders =
      for {n, {:ok, %{version: v}}} <- Enum.zip(nodes, results), v == plan.version, do: n

    %{plan | ahead: Enum.uniq(plan.ahead ++ holders)}
  end

  defp refresh_holders(plan), do: plan

  # the pull forward was tried and has ended on every lagging node: its converge state is :failed,
  # or it made the number of attempts the policy names
  defp laggards_gave_up(plan) do
    Enum.reduce_while(plan.behind, :ok, fn n, :ok ->
      gave_up(n, remote(n, __MODULE__, :report, []), plan)
    end)
  end

  defp gave_up(_n, %{converge: %{state: :failed}}, _plan), do: {:cont, :ok}

  defp gave_up(_n, %{converge: %{attempts: a}}, plan)
       when is_integer(plan.policy.attempts) and a >= plan.policy.attempts,
       do: {:cont, :ok}

  defp gave_up(n, %{converge: _}, _plan), do: {:halt, {:skip, {:still_converging, n}}}
  defp gave_up(n, other, _plan), do: {:halt, {:skip, {:no_answer, n, other}}}

  # only the head release, only on the nodes that have it, each through its own loader's check
  # The deadman calls the holders one after the other, as it always did. A halted spread's undo
  # (`refresh: true`, a large cluster) calls them `undo_concurrency` at a time (default 8): holders
  # / 8 rounds of one rollback each, not holders rounds.
  defp undo_everywhere(plan) do
    undo = fn n -> {n, remote(n, Hotcode.Loader, :auto_rollback, [plan.version, plan.seq])} end

    results =
      if Map.get(plan, :refresh) == true do
        plan.ahead
        |> Task.async_stream(undo,
          max_concurrency: Application.get_env(:hotcode, :undo_concurrency, 8),
          timeout: :infinity,
          ordered: false
        )
        |> Map.new(fn {:ok, pair} -> pair end)
      else
        Map.new(plan.ahead, undo)
      end

    failed = for {n, r} <- results, not match?({:ok, _}, r), do: n

    info = %{
      coordinator: node(),
      version: plan.version,
      seq: plan.seq,
      nodes: plan.ahead,
      laggards: plan.behind,
      why: %{
        after_ms: plan.policy.after_ms,
        elapsed_ms: plan.elapsed_ms,
        up: plan.up,
        known: plan.known,
        laggards: plan.behind
      },
      results: results,
      failed: failed
    }

    if failed == [],
      do: {:ok, Map.put(info, :result, :ok)},
      else: {:error, Map.put(info, :result, :error)}
  end

  defp deadman_done(%{deadman: dm} = st, {:skip, reason}) do
    Logger.debug("hotcode: deadman not acting now (#{inspect(reason)})")
    %{st | deadman: %{dm | ref: nil, plan: nil, next_at: now() + setting(:interval_ms)}}
  end

  defp deadman_done(%{deadman: dm} = st, {_ok_or_error, info}) do
    info =
      if is_map_key(info, :version),
        do: info,
        else: Map.merge(%{version: dm.plan.version, seq: dm.plan.seq, result: :error}, info)

    tell_auto_rolled_back(info, Node.list())
    # this node marks it at once, before its next tick
    {:noreply, st} = handle_cast({:auto_rolled_back, info}, st)
    %{st | deadman: %{st.deadman | ref: nil, plan: nil, next_at: nil}}
  end

  @doc false
  # Alerts an automatic undo (audit, telemetry, log) and tells the tables of `nodes`: reported,
  # and never repeated (a failure is alerted and NOT retried: an operator decides).
  def tell_auto_rolled_back(info, nodes) do
    auto_rolled_back(info)
    for n <- nodes, do: GenServer.cast({__MODULE__, n}, {:auto_rolled_back, info})
    :ok
  end

  defp auto_rolled_back(info) do
    meta = Map.drop(info, [:results])

    if info.result == :ok do
      Logger.warning(
        "hotcode: deadman: release #{inspect(info.version)} undone on #{inspect(info.nodes)}: " <>
          "#{inspect(info[:laggards])} did not progress for #{info[:why][:elapsed_ms]} ms"
      )
    else
      Logger.error(
        "hotcode: deadman: undoing release #{inspect(info.version)} FAILED " <>
          "(#{inspect(info[:results] || info, limit: 12)}); not retried, an operator must decide"
      )
    end

    :telemetry.execute(
      [:hotcode, :cluster, :auto_rollback],
      %{nodes: length(Map.get(info, :nodes, []))},
      info
    )

    Hotcode.Audit.record(
      if(info.result == :ok, do: :cluster_auto_rollback, else: :cluster_auto_rollback_failed),
      Map.merge(meta, %{
        results: for({n, r} <- Map.get(info, :results, %{}), into: %{}, do: {n, inspect(r)})
      })
    )
  end

  defp report_of(st) do
    rows = safe_tab2list(@table)
    up = for {n, %{status: :up} = r} <- rows, into: %{}, do: {n, r.version}

    %{
      mode: setting(:mode),
      diverged?: st.alerted?,
      versions: up,
      majority: st.majority,
      rolling?: rolling?(st),
      down: for({n, %{status: s}} <- rows, s in [:down, :unreachable], do: n),
      converge: Map.take(st.converge, [:state, :attempts, :last_error, :auto_rollback])
    }
  end

  defp rolling?(%{rolling_until: nil}), do: false
  defp rolling?(%{rolling_until: until}), do: until > now()

  defp setting(key) do
    conf = Application.get_env(:hotcode, :convergence, [])
    conf = if is_list(conf), do: conf, else: []
    Keyword.get(conf, key, Keyword.fetch!(@default, key))
  end

  defp put(node, row), do: :ets.insert(@table, {node, row})
  defp now, do: System.monotonic_time(:millisecond)

  defp safe_tab2list(tab) do
    :ets.tab2list(tab)
  rescue
    ArgumentError -> []
  end
end
