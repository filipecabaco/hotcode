defmodule Hotcode.Spread do
  @moduledoc """
  A release that spreads itself: canaries first, then every node pulls it from a node that has
  it, at the pace its signed policy sets. Opt-in, on every node:

      config :hotcode,
        convergence: [mode: :spread],
        metadata: %{"region" => "eu-west-1"},  # free-form, or {Mod, :fun, args}; see metadata/0
        canary: false,                     # true: this node is picked first as a canary
        canary_check: {MyApp.Health, :canary, []},   # default: Hotcode.Health.check/0
        members_backend: :syn,             # optional: the table in a :syn scope (see Members.Backend)
        spread: [sample_ms: 5_000, jitter_ms: 2_000, backoff_ms: 2_000, settle_ms: 0, tick_ms: 500]

  and in the release, signed (`mix hotcode.build --rollout-soak 60s --rollout-success 0.99 ...`,
  see `Hotcode.Spread.Policy`). A release without a rollout policy is never spread.

  There is no coordinator. Every node reads its own table (`Hotcode.Cluster.Members`), decides
  for itself (`Hotcode.Spread.Plan.decide/4`), and tells the others what it is doing through the
  same table (`meta/0`, published with its status):

    * the operator deploys the release to the canaries only (`mix hotcode.push --canary 2`, an
      ordinary signed roll over those nodes);
    * a node that runs the release and has no role becomes `:canary`, samples `canary_check`
      every `sample_ms` for `soak_ms`, and passes when the share of good samples reaches
      `success`. When `min_canaries` have passed (and, with `require_promote`, a signed promote
      arrived, `promote/1`), each passed canary becomes `:spreader`;
    * a node that does not run it (`:pending`) waits for a spreader, for its group's turn (with
      `group_by`) and for a free slot (`max_unavailable_pct`), then pulls the signed envelope
      from a spreader or upgraded node (its own group first), after a random wait of up to `jitter_ms`. A source
      serves at most `fanout` envelopes at once (`serve/1` answers `:busy` beyond). The bytes are
      verified by the pulling node's own loader, which also checks that they are the release it
      expects and that they carry a rollout policy. Then `Hotcode.Health.check/0`: healthy, the
      node is `:upgraded` and serves others; unhealthy, it rolls itself back and is `:failed`;
    * when `halt_failures` nodes failed, or a canary missed its deadline, the release is halted:
      nobody starts a pull any more. If its statement carries `auto_rollback`, the lowest-named
      node running it undoes it at once on every node that runs it, with the deadman's rails
      (majority, roll lock, nothing requires it); `after_ms` is not waited for;
    * a node whose pulls reach no source `push_after_attempts` times (or with
      `spread: [pull: false]`) asks for a push; one source pushes to it, and it accepts
      only what it would pull now (`accept_push/3`);
    * a halted release goes on after a signed resume (`resume/1`), unless its undo started.

  Telemetry `[:hotcode, :spread, event]` with `event` one of `:canary_passed`, `:promoted`,
  `:infected`, `:failed`, `:halted`, `:resumed`, `:done` (metadata `%{version:, seq:, node:, ...}`), and the
  audit events `:spread_*` of the same names. `status/0` is the view of the whole cluster from
  this node. The guide "Rolling out to a large cluster" has the state machine and the rails.
  """

  use GenServer
  require Logger

  alias Hotcode.Cluster.Members
  alias Hotcode.Spread.Plan

  @table __MODULE__
  @defaults [
    sample_ms: 5_000,
    jitter_ms: 2_000,
    backoff_ms: 2_000,
    settle_ms: 0,
    tick_ms: 500,
    pull: true
  ]
  # the audit event of each spread event (a fixed list: no atom is made at run time)
  @audit_events %{
    canary_passed: :spread_canary_passed,
    promoted: :spread_promoted,
    infected: :spread_infected,
    failed: :spread_failed,
    halted: :spread_halted,
    resumed: :spread_resumed,
    done: :spread_done
  }
  # only used to describe a release that is gone (see last_release/1)
  @status_policy Hotcode.Spread.Policy.normalize(%{"soak_ms" => 1_000, "success" => 1})

  def start_link(_), do: GenServer.start_link(__MODULE__, :ok, name: __MODULE__)

  # -- what other modules read ------------------------------------------------------------

  @max_metadata 32
  @max_label 64

  @doc """
  This node's metadata (`config :hotcode, metadata:`, a map or keyword list, or `{m, f, a}`
  returning one): free-form labels the node publishes to the others, such as
  `%{"region" => "eu-west-1", "tier" => "edge"}`. Hotcode gives no key a meaning: a rollout
  policy picks canaries by a `match` on it and groups nodes by one key (`group_by`), see
  `Hotcode.Spread.Policy`. Keys and values are turned into strings; pairs that are not 1 to 64
  bytes each are dropped, and at most 32 are kept. `%{}` when there is none or it cannot be read.
  """
  @spec metadata() :: %{String.t() => String.t()}
  def metadata do
    case Application.get_env(:hotcode, :metadata) do
      {m, f, a} -> m |> call_hook(f, a) |> labels()
      nil -> %{}
      meta -> labels(meta)
    end
  end

  # `Hotcode.Loader.status/0` reads this inside the loader process: user code must not be able to
  # block it. The function runs in its own process and has `@hook_ms` to answer; a crash or a
  # timeout is no metadata.
  @hook_ms 1_000

  defp call_hook(m, f, a) do
    reply = Process.alias()
    {pid, mon} = spawn_monitor(fn -> send(reply, {reply, apply(m, f, a)}) end)

    receive do
      {^reply, value} -> value
      {:DOWN, ^mon, :process, ^pid, _} -> %{}
    after
      @hook_ms -> Process.exit(pid, :kill)
    end
    |> tap(fn _ ->
      Process.unalias(reply)
      Process.demonitor(mon, [:flush])
    end)
  end

  defp labels(meta) when is_map(meta) or is_list(meta) do
    pairs = Enum.flat_map(meta, &label_pair/1)
    kept = pairs |> Enum.sort() |> Enum.take(@max_metadata)
    if length(kept) < Enum.count(meta), do: warn_dropped(Enum.count(meta) - length(kept))
    Map.new(kept)
  end

  defp labels(_other), do: %{}

  defp label_pair({k, v}) do
    key = label(k)
    value = label(v)

    if Hotcode.Spread.Policy.key?(key) and is_binary(value), do: [{key, value}], else: []
  end

  defp label_pair(_other), do: []

  # said once per boot: the table is read every few seconds
  defp warn_dropped(n) do
    unless :persistent_term.get({__MODULE__, :dropped_metadata}, false) do
      :persistent_term.put({__MODULE__, :dropped_metadata}, true)

      Logger.warning(
        "Hotcode: #{n} metadata pair(s) of `config :hotcode, metadata:` are not published " <>
          "(keys and values are 1 to 64 bytes, keys without [ or ], at most #{@max_metadata} pairs)"
      )
    end
  end

  defp label(x) when is_atom(x) and not is_nil(x) and not is_boolean(x),
    do: x |> Atom.to_string() |> label()

  defp label(x) when is_binary(x) and byte_size(x) in 1..@max_label, do: x
  defp label(x) when is_integer(x) or is_boolean(x), do: x |> to_string() |> label()
  defp label(_x), do: nil

  @doc """
  What this node publishes about the spread (`Hotcode.Loader.status/0` carries it, so the table
  of every node has it): `%{canary:, version:, seq:, role:, stage:, health:, reason:,
  updated_at:}`, or `nil` before the process started.
  """
  @spec meta() :: map() | nil
  def meta do
    case lookup(:meta) do
      nil -> nil
      m -> Map.put(m, :canary, Application.get_env(:hotcode, :canary, false) == true)
    end
  end

  @doc false
  # true while a release with a rollout policy is being spread (not done, not halted)
  def active?, do: lookup(:active) == true

  defp lookup(key) do
    case :ets.lookup(@table, key) do
      [{^key, v}] -> v
      [] -> nil
    end
  rescue
    ArgumentError -> nil
  end

  # -- operator API ----------------------------------------------------------------------

  @doc """
  The spread as this node sees the cluster: `%{node:, mode:, phase:, release:, policy:, counts:,
  groups:, versions:, canary:, halted:, failed:, up:, known:, eta_ms:, local:}`.

  `phase` is `:idle` (nothing to spread), `:canary`, `:spreading`, `:done` or `:halted`
  (`undone: true` once the halted release was rolled back everywhere).
  """
  @spec status() :: map()
  def status do
    local =
      try do
        GenServer.call(__MODULE__, :local, 5_000)
      catch
        :exit, _ -> %{}
      end

    view(Members.rows(), local)
  end

  @doc false
  def view(rows, local) do
    live = Plan.release(rows, node())
    rel = live || last_release(rows)
    base = %{node: node(), mode: mode(), up: count_up(rows), known: length(rows), local: local}
    Map.merge(base, release_view(rel, live, rows, local))
  end

  defp release_view(nil, _live, _rows, _local),
    do: %{phase: :idle, release: nil, counts: %{}, groups: %{}, halted: nil}

  defp release_view(rel, live, rows, local) do
    sum = Plan.summary(rows, rel, local[:epoch] || 0)
    counts = count_roles(rows, rel)
    phase = phase(sum, live)

    %{
      phase: phase,
      undone: phase == :halted and sum.holders == [],
      release: %{version: rel.version, seq: rel.seq},
      policy: Map.get(rel, :policy),
      counts: counts.total,
      groups: counts.groups,
      versions:
        rows
        |> Enum.filter(&(elem(&1, 1).status == :up))
        |> Enum.frequencies_by(&elem(&1, 1).version),
      canary: canary_view(rows, rel, sum),
      halted: sum.halted,
      failed: sum.failed,
      eta_ms: eta(rows, rel, sum)
    }
  end

  defp phase(%{halted: halted}, _live) when halted != nil, do: :halted
  defp phase(%{holders: []}, nil), do: :idle
  defp phase(%{done?: true}, _live), do: :done
  defp phase(%{promoted?: true}, _live), do: :spreading
  defp phase(_sum, _live), do: :canary

  # A halted release that no node runs any more (undone) is still described by what the nodes
  # said about it, so `status` and `hotcode wait` can report how it ended. Its policy is gone
  # with the stack entries; the summary only needs one to count failures, and a node already
  # said it is halted.
  defp last_release(rows) do
    said_halted =
      for {_n, r} <- rows,
          %{version: v, seq: s, stage: :halted} when is_binary(v) and is_integer(s) <-
            [Map.get(r, :spread)],
          do: %{version: v, seq: s, auto_rollback: nil, policy: @status_policy}

    Enum.max_by(said_halted, & &1.seq, fn -> nil end)
  end

  defp count_up(rows), do: Enum.count(rows, fn {_n, r} -> r.status == :up end)

  defp count_roles(rows, rel) do
    policy = Map.get(rel, :policy) || @status_policy

    entries =
      for {_n, r} <- rows, r.status == :up, do: {Plan.group_of(r, policy), shown_role(r, rel)}

    %{
      total: Enum.frequencies_by(entries, &elem(&1, 1)),
      groups: groups_view(entries, policy)
    }
  end

  # the roles per group, keyed "key=value" (or "key unset"), when the policy groups the nodes
  defp groups_view(_entries, %{group_by: nil}), do: %{}

  defp groups_view(entries, %{group_by: key}) do
    entries
    |> Enum.group_by(&group_label(key, elem(&1, 0)), &elem(&1, 1))
    |> Map.new(fn {group, roles} -> {group, Enum.frequencies(roles)} end)
  end

  defp group_label(key, nil), do: "#{key} unset"
  defp group_label(key, value), do: "#{key}=#{value}"

  # a node upgrading shows as such, whatever its role; a node that runs it without a role is
  # upgraded
  defp shown_role(r, rel), do: role_shown(Plan.role_of(r, rel), Plan.stage_of(r, rel))

  defp role_shown(_role, :upgrading), do: :upgrading
  defp role_shown(:holder, _stage), do: :upgraded
  defp role_shown(role, _stage), do: role

  defp canary_view(rows, rel, sum) do
    canaries =
      for {n, r} <- rows, Plan.role_of(r, rel) in [:canary, :spreader], into: %{} do
        m = Map.get(r, :spread) || %{}
        {n, %{stage: m[:stage], health: m[:health], role: m[:role]}}
      end

    %{
      nodes: canaries,
      passed: length(sum.passed_canaries),
      needed: get_in(rel, [:policy, :min_canaries])
    }
  end

  # from the times the upgraded nodes said they were done: the rate so far, for what is left
  defp eta(rows, rel, sum) do
    times =
      for {_n, r} <- rows,
          Plan.role_of(r, rel) == :upgraded,
          is_integer(get_in(r, [:spread, :updated_at])),
          do: r.spread.updated_at

    left = length(sum.up) - length(sum.holders) - length(sum.failed)

    cond do
      left <= 0 -> 0
      length(times) < 2 -> nil
      true -> div((Enum.max(times) - Enum.min(times)) * left, length(times) - 1)
    end
  end

  @doc """
  Delivers a signed promote (`Hotcode.Envelope.build_promote/1`) to this node: verified here
  (threshold, audience, expiry), it lets this node's passed canary promote itself, and it is
  forwarded to every node this one sees as a canary of the release, each verifying it itself.
  Returns `{:ok, %{version:, release_seq:, forwarded: [node]}}` or `{:error, reason}`.
  """
  @spec promote(binary()) :: {:ok, map()} | {:error, term()}
  def promote(envelope), do: promote(envelope, true)

  @doc false
  # Like a deploy: refused while the node is locked or locked out, and every refusal is audited
  # (`:rejected`) and counts toward the failure lockout when it could be an attack.
  def promote(envelope, forward?), do: envelope |> do_promote(forward?) |> audited(:promote)

  defp do_promote(envelope, forward?) do
    with :ok <- Hotcode.Guard.check(),
         {:ok, p} <- Hotcode.Trust.verify_promote(envelope),
         :ok <- call_spread({:promote_signed, p.version, p.release_seq}, 5_000) do
      forwarded = forward_promote(envelope, p, forward?)

      Hotcode.Audit.record(:spread_promote_signed, %{
        version: p.version,
        release_seq: p.release_seq,
        signers: p.signers
      })

      {:ok, Map.put(Map.take(p, [:version, :release_seq]), :forwarded, forwarded)}
    end
  end

  defp audited({:error, reason} = error, statement) do
    Hotcode.Guard.reject(reason, %{statement: statement})
    error
  end

  defp audited(result, _statement), do: result

  # the spread process may be down (restarting) or busy: a clean refusal, never an exit in the
  # caller (an HTTP request would answer 500)
  defp call_spread(message, timeout) do
    GenServer.call(__MODULE__, message, timeout)
  catch
    :exit, {:timeout, _} -> {:error, :spread_busy}
    :exit, _ -> {:error, :spread_not_running}
  end

  # to every node this one sees as a canary of the release, each verifying it itself
  defp forward_promote(_envelope, _p, false), do: []

  defp forward_promote(envelope, p, _forward?) do
    rel = %{version: p.version, seq: p.release_seq}

    for {n, r} <- Members.rows(),
        n != node(),
        r.status == :up,
        Plan.role_of(r, rel) == :canary do
      Members.remote(n, __MODULE__, :promote, [envelope, false])
      n
    end
  end

  @doc """
  Delivers a signed resume (`Hotcode.Envelope.build_resume/1`) of a HALTED release, to this node:
  verified here, then, under the roll lock on every reachable node (the lock the undo of a halted
  release takes), delivered to every reachable node, each verifying it itself. Afterwards the
  failures and halts said before it no longer count, every failed node is retried once, and the
  spread goes on.

  Refused: `{:error, :undone}` when no node runs the release any more (the undo ran),
  `{:error, :superseded}` when another release is at the head, `{:error, :not_halted}`,
  `{:error, {:busy, :roll_lock}}` while an undo (or a roll, or a pull) holds the lock: try again,
  and if an undo was under way the answer becomes `:undone`; `{:error, :locked}` or
  `{:error, {:locked_out, ms}}` as for a deploy; `{:error, :spread_not_running}` while the spread
  process restarts. Every refusal is audited (`:rejected`), and one that could be an attack
  counts toward the failure lockout (`Hotcode.Guard`). Returns
  `{:ok, %{version:, release_seq:, resumed: [node], refused: %{node => reason}}}`.
  """
  @spec resume(binary()) :: {:ok, map()} | {:error, term()}
  def resume(envelope), do: envelope |> do_resume() |> audited(:resume)

  defp do_resume(envelope) do
    with {:ok, local} <- call_spread(:local, 5_000) |> wrap_ok(),
         :ok <- Hotcode.Guard.check(),
         {:ok, r} <-
           Hotcode.Trust.verify_resume(envelope, last_seq: resumed_seq(local.epoch, local.rel)),
         true <-
           local.rel == {r.version, r.release_seq} or
             {:error, {:not_current_release, local.rel}} do
      nodes = Enum.uniq([node() | for({n, %{status: :up}} <- Members.rows(), do: n)])
      with_roll_lock(nodes, fn -> resume_locked(envelope, r, nodes, local) end)
    end
  end

  defp wrap_ok({:error, _} = error), do: error
  defp wrap_ok(local), do: {:ok, local}

  # The seq of the last resume this node applied to `rel`: kept outside the process too
  # (`:persistent_term`), so a restart of the spread process does not reopen the replay window
  # of a resume that has not expired yet. A restart of the node clears it, with the retries the
  # loader armed (`Hotcode.Loader.allow_retry/2`).
  defp resumed_seq(epoch, rel), do: max(epoch, stored_epoch(rel))

  defp stored_epoch(nil), do: 0
  defp stored_epoch(rel), do: Map.get(:persistent_term.get({__MODULE__, :epochs}, %{}), rel, 0)

  # the last few releases only: a resume names one release, and old releases are gone
  @kept_epochs 16

  defp store_epoch(rel, seq) do
    epochs =
      {__MODULE__, :epochs}
      |> :persistent_term.get(%{})
      |> Map.update(rel, seq, &max(&1, seq))
      |> Enum.sort_by(&elem(&1, 1), :desc)
      |> Enum.take(@kept_epochs)
      |> Map.new()

    :persistent_term.put({__MODULE__, :epochs}, epochs)
  end

  # the roll lock on every node of `nodes`, without waiting, held while `fun` runs
  defp with_roll_lock(nodes, fun) do
    lock = {Hotcode.Rollout, self()}

    if :global.set_lock(lock, nodes, 0) do
      try do
        fun.()
      after
        :global.del_lock(lock, nodes)
      end
    else
      {:error, {:busy, :roll_lock}}
    end
  end

  defp resume_locked(envelope, r, nodes, local) do
    rows = Members.refresh(nodes)

    with :ok <- resumable(rows, Plan.release(rows, node()), r, local.epoch) do
      results = Map.new(nodes, &{&1, resume_on(&1, envelope)})
      resumed = for {n, {:ok, _}} <- results, do: n
      refused = for {n, other} <- results, not match?({:ok, _}, other), into: %{}, do: {n, other}

      Hotcode.Audit.record(:spread_resume_signed, %{
        version: r.version,
        release_seq: r.release_seq,
        signers: r.signers,
        resumed: resumed
      })

      {:ok, %{version: r.version, release_seq: r.release_seq, resumed: resumed, refused: refused}}
    end
  end

  # read under the lock: the release still runs somewhere, is still the one at the head, and is
  # still halted
  defp resumable(rows, live, r, epoch) do
    cond do
      not Enum.any?(rows, fn {_n, row} -> row.status == :up and row.version == r.version end) ->
        {:error, :undone}

      not same_release?(live, r) ->
        {:error, :superseded}

      Plan.summary(rows, live, epoch).halted == nil ->
        {:error, :not_halted}

      true ->
        :ok
    end
  end

  defp same_release?(nil, _r), do: false
  defp same_release?(live, r), do: {live.version, live.seq} == {r.version, r.release_seq}

  defp resume_on(n, envelope) when n == node(), do: resume_local(envelope)
  defp resume_on(n, envelope), do: Members.remote(n, __MODULE__, :resume_local, [envelope])

  @doc false
  # one node's part of a resume: verified and applied by this node's spread process
  def resume_local(envelope) do
    case call_spread({:resume, envelope}, 10_000) do
      {:error, reason} = error when reason in [:spread_not_running, :spread_busy] ->
        audited(error, :resume)

      result ->
        result
    end
  end

  @doc """
  Called by a spreader on a pending node with `{version, seq}` of the release, the envelopes of
  every release this node lacks up to it, and the pusher's name. The node accepts only when it
  would pull that release itself right now (`Hotcode.Spread.Plan.decide/4` answers a pull: same
  release, not halted, its group's turn, a free slot); then it runs exactly the pull's steps in
  the caller's process (slot, roll lock, its own verification, which requires the policy and that
  `{version, seq}`, the health check, a rollback on failure) and returns the outcome. A refused
  envelope does not make this node `:failed`: `{:skip, {:push_refused, version, reason}}`.
  """
  def accept_push({version, _seq} = rel, pairs, from) when is_list(pairs) do
    well_formed? =
      pairs != [] and Enum.all?(pairs, &match?({v, b} when is_binary(v) and is_binary(b), &1)) and
        elem(List.last(pairs), 0) == version

    with true <- well_formed? or {:error, :bad_push},
         {:ok, release, slot} <- GenServer.call(__MODULE__, {:accept_push, rel, from}, 10_000) do
      pull(Process.whereis(__MODULE__), release, {:pushed, pairs, from}, slot)
    end
  end

  @doc false
  # Runs in its own process on the spreader: reads from its own store every release `target`
  # lacks up to the head and pushes them, counted against its own fanout like a serve.
  def push(rel, target) do
    with %{} = row <- Enum.find_value(Members.rows(), fn {n, r} -> n == target && r end),
         fanout when is_integer(fanout) <- lookup(:fanout) do
      within_fanout(fanout, {:skip, :busy}, fn -> push_envelopes(rel, target, row) end)
    else
      _ -> {:skip, :no_target}
    end
  end

  # one of the `fanout` envelopes this node serves at once (a serve or a push), held while `fun`
  # runs; `busy` when all are taken
  defp within_fanout(fanout, busy, fun) do
    if :ets.update_counter(@table, :serving, {2, 1}, {:serving, 0}) > fanout do
      :ets.update_counter(@table, :serving, {2, -1})
      busy
    else
      try do
        fun.()
      after
        :ets.update_counter(@table, :serving, {2, -1})
      end
    end
  end

  defp push_envelopes(rel, target, row) do
    mine = Enum.reject([row.version | row.releases], &is_nil/1)

    with {:ok, _, versions} <-
           Members.plan([{node(), live_releases(node())}], rel.version, mine, []),
         pairs = for(v <- versions, {:ok, b} <- [Hotcode.Store.envelope(v)], do: {v, b}),
         true <- length(pairs) == length(versions) or {:error, :not_stored} do
      long_call(target, :accept_push, [{rel.version, rel.seq}, pairs, node()])
    else
      {:error, reason, _} -> {:skip, reason}
      {:error, reason} -> {:skip, reason}
    end
  end

  # a push lasts as long as the target's deploy and health check
  defp long_call(node, fun, args) do
    :erpc.call(node, __MODULE__, fun, args, Application.get_env(:hotcode, :node_timeout, 600_000))
  catch
    :error, {:erpc, reason} -> {:error, {:erpc, reason}}
    :error, {:exception, reason, _} -> {:error, {:exception, reason}}
    :exit, reason -> {:error, {:exit, reason}}
  end

  # the pusher's side: audited, whatever happened; the target published its own outcome
  defp pushed(st, result) do
    Hotcode.Audit.record(:spread_pushed, %{
      version: elem(st.rel, 0),
      seq: elem(st.rel, 1),
      result: inspect(result, limit: 8)
    })

    st
  end

  # a verified resume applied here: what was said before it no longer counts toward a halt, a
  # failed node is retried (once per resume), a canary that missed its deadline soaks again
  defp resumed(st, r, now) do
    store_epoch(st.rel, r.seq)

    st = %{
      st
      | epoch: r.seq,
        halted: nil,
        reason: nil,
        undo_attempts: 0,
        pull_failures: 0,
        wants_push: false,
        next_at: nil,
        emitted: st.emitted |> MapSet.delete(:halted) |> MapSet.delete(:done)
    }

    st = resume_role(st, now)
    :ets.insert(@table, {:active, true})
    st = event(st, :resumed, %{epoch: r.seq, signers: r.signers})
    publish(st)
  end

  # refused before loading: retried
  defp resume_role(%{role: :failed, last_error: {:refused, _, _}} = st, _now),
    do: %{st | role: :pending, stage: :idle}

  # loaded it and rolled it back after its own health gate: that statement's seq is used
  # up, so the loader arms ONE retry of exactly that statement (`Hotcode.Loader.allow_retry/2`,
  # only for a rollback this node made itself for that reason); otherwise it stays failed,
  # settled, and its failure no longer counts
  defp resume_role(%{role: :failed} = st, _now) do
    {v, s} = st.rel
    retry_armed(st, Hotcode.Loader.allow_retry(v, s))
  end

  defp resume_role(%{role: :canary, stage: stage} = st, now) when stage in [:halted, :soaking],
    do: %{st | stage: :soaking, soak_from: now, samples: [], last_sample: nil}

  defp resume_role(%{stage: :halted, role: role} = st, _now) when role in [:spreader, :upgraded],
    do: %{st | stage: :live}

  defp resume_role(%{stage: :halted} = st, _now), do: %{st | stage: :idle}
  defp resume_role(st, _now), do: st

  defp retry_armed(st, :ok), do: %{st | role: :pending, stage: :idle, retry: true}
  defp retry_armed(st, _refused), do: %{st | stage: :idle}

  @doc """
  The canaries a canary deploy targets (`Hotcode.Rollout.deploy_cluster/2` with
  `scope: :canary`): the reachable nodes whose metadata matches the selector, if there is one,
  those with `config :hotcode, canary: true` first, then the others by name; `count` of them
  (every matching node when a selector has no count). From `opts` (`:canary` a count,
  `:canary_match` a selector, see `Hotcode.Spread.Policy`) or else the policy's `canary`.
  """
  def pick_canaries(policy, opts) do
    {match, count} = canary_spec(opts, policy && policy.canary)

    for({n, %{status: :up} = r} <- Members.rows(), matching?(match, r), do: {n, flagged?(r)})
    |> Enum.sort_by(fn {n, canary?} -> {not canary?, n} end)
    |> take(count)
    |> Enum.map(&elem(&1, 0))
  end

  defp canary_spec(opts, canary) do
    count = if is_integer(opts[:canary]) and opts[:canary] > 0, do: opts[:canary]

    # a match given for this deploy replaces the policy's: every node matching it unless a count
    # is given too; otherwise the policy's canaries, their count overridden by `opts[:canary]`
    case opts[:canary_match] do
      nil ->
        {match, policy_count} = policy_canary(canary)
        {match, count || policy_count}

      selector ->
        {Hotcode.Spread.Policy.normalize_match(selector), count || :all}
    end
  end

  defp policy_canary({:match, match, count}), do: {match, count}
  defp policy_canary({:count, count}), do: {nil, count}
  defp policy_canary(nil), do: {nil, 1}

  defp matching?(nil, _row), do: true
  defp matching?(match, row), do: Hotcode.Spread.Policy.matches?(match, Plan.metadata_of(row))

  defp flagged?(row), do: get_in(row, [:spread, :canary]) == true

  defp take(list, :all), do: list
  defp take(list, count), do: Enum.take(list, count)

  @doc """
  Serves the stored signed envelope of `version` to a pulling node, at most `fanout` at once
  (the policy of the release this node runs): `{:ok, bytes}`, `{:error, :busy}`, or
  `{:error, :not_serving}` unless this node is a `:spreader` or `:upgraded` node of a release that
  is not halted. The bytes are not trusted by the receiver: it verifies them itself.
  """
  @spec serve(String.t()) :: {:ok, binary()} | {:error, term()}
  def serve(version) when is_binary(version) do
    with %{role: role, stage: stage} when role in [:spreader, :upgraded] and stage != :halted <-
           lookup(:meta),
         fanout when is_integer(fanout) <- lookup(:fanout) do
      within_fanout(fanout, {:error, :busy}, fn -> Hotcode.Store.envelope(version) end)
    else
      _ -> {:error, :not_serving}
    end
  end

  # -- server -----------------------------------------------------------------------------

  @impl true
  def init(:ok) do
    :ets.new(@table, [:named_table, :public, :set, read_concurrency: true])
    :ets.insert(@table, {:serving, 0})
    st = fresh(nil)
    write_meta(st)
    Process.send_after(self(), :tick, setting(:tick_ms))
    {:ok, st}
  end

  defp fresh(rel) do
    %{
      rel: rel,
      release: nil,
      role: nil,
      stage: :idle,
      halted: nil,
      promote_signed: false,
      samples: [],
      soak_from: nil,
      last_sample: nil,
      health: nil,
      busy: false,
      ref: nil,
      pid: nil,
      task: nil,
      next_at: nil,
      attempts: 0,
      last_error: nil,
      undo_attempts: 0,
      # the seq of the last signed resume applied to this release (0: none), kept across a
      # restart of this process
      epoch: stored_epoch(rel),
      failed_epoch: 0,
      pull_failures: 0,
      wants_push: false,
      retry: false,
      push_next_at: nil,
      emitted: MapSet.new(),
      reason: nil,
      waiting: nil,
      updated_at: System.os_time(:millisecond)
    }
  end

  @impl true
  def handle_call(:local, _from, st) do
    {:reply,
     Map.take(st, [
       :rel,
       :role,
       :stage,
       :halted,
       :health,
       :attempts,
       :last_error,
       :waiting,
       :promote_signed,
       :epoch,
       :wants_push,
       :pull_failures
     ]), st}
  end

  # a spreader asks this node to take the release it pushes: accepted only when this node would
  # pull that release right now itself (same release, not halted, its group's turn, a free
  # slot); the caller then runs the pull, with the pushed bytes, in its own process
  def handle_call({:accept_push, rel, _from}, {pid, _}, st) do
    now = System.monotonic_time(:millisecond)
    rows = Members.rows()
    local = %{st | wants_push: false, next_at: nil}

    cond do
      mode() != :spread ->
        {:reply, {:error, :not_spread_mode}, st}

      st.busy ->
        {:reply, {:error, :busy}, st}

      st.rel != rel ->
        {:reply, {:error, {:not_current_release, st.rel}}, st}

      true ->
        node() |> Plan.decide(rows, local, now) |> accept_decision(pid, st)
    end
  end

  # a signed resume of a halted release, verified HERE against this node's own keys, audience,
  # expiry, and its replay counter for the release (the seq of the last resume it applied, kept
  # across a restart of this process); only while this node sees the release halted
  def handle_call({:resume, envelope}, _from, st) do
    with :ok <- Hotcode.Guard.check(),
         {:ok, r} <-
           Hotcode.Trust.verify_resume(envelope, last_seq: resumed_seq(st.epoch, st.rel)),
         true <- st.rel == {r.version, r.release_seq} or {:error, {:not_current_release, st.rel}},
         :ok <- halted_here(st) do
      st = resumed(st, r, System.monotonic_time(:millisecond))
      {:reply, {:ok, %{node: node(), epoch: r.seq}}, st}
    else
      {:error, _} = e -> {:reply, audited(e, :resume), st}
    end
  end

  def handle_call(:halted?, _from, st), do: {:reply, st.halted != nil, st}

  def handle_call({:promote_signed, version, seq}, _from, st) do
    if st.rel == {version, seq},
      do: {:reply, :ok, %{st | promote_signed: true}},
      else: {:reply, {:error, {:not_current_release, st.rel}}, st}
  end

  # halted here, or halted as this node's table shows it (a pull in flight may not have acted
  # on the halt yet)
  defp halted_here(%{halted: halted}) when halted != nil, do: :ok
  defp halted_here(%{release: nil}), do: {:error, :not_halted}

  defp halted_here(st) do
    if Plan.summary(Members.rows(), st.release, st.epoch).halted != nil,
      do: :ok,
      else: {:error, :not_halted}
  end

  # what this node would do now, for a push: only a pull of that release takes it
  defp accept_decision({:pull, _sources, slot}, pid, st) do
    ref = Process.monitor(pid)
    release = st.release |> Map.put(:epoch, st.epoch) |> Map.put(:retry, st.retry)
    {:reply, {:ok, release, slot}, %{st | busy: true, task: :pushed, pid: pid, ref: ref}}
  end

  defp accept_decision({:halt, _}, _pid, st), do: {:reply, {:error, :halted}, st}

  defp accept_decision(:idle, _pid, %{halted: halted} = st) when halted != nil,
    do: {:reply, {:error, :halted}, st}

  defp accept_decision({:wait, why}, _pid, st), do: {:reply, {:error, why}, st}
  defp accept_decision(other, _pid, st), do: {:reply, {:error, {:would_not_pull, other}}, st}

  @impl true
  def handle_info(:tick, st) do
    Process.send_after(self(), :tick, setting(:tick_ms))

    st =
      if mode() == :spread do
        step(st, System.monotonic_time(:millisecond))
      else
        st
      end

    {:noreply, st}
  end

  # a pull says it holds its slot and is about to deploy
  def handle_info({:upgrading, pid}, %{pid: pid} = st) when is_pid(pid) do
    st = publish(%{st | stage: :upgrading})
    send(pid, :published)
    {:noreply, st}
  end

  # a pull's outcome, while it still holds its slot: published, then the pull may end
  def handle_info({:outcome, pid, result}, %{pid: pid, ref: ref, task: task} = st)
      when task in [:pull, :pushed] do
    Process.demonitor(ref, [:flush])
    st = pulled(%{st | ref: nil, pid: nil, busy: false, task: nil}, result)
    send(pid, :published)
    {:noreply, st}
  end

  def handle_info({:DOWN, ref, :process, _pid, reason}, %{ref: ref} = st) do
    st = task_ended(st.task, %{st | ref: nil, pid: nil, busy: false}, task_result(reason))
    {:noreply, %{st | task: nil}}
  end

  def handle_info(_other, st), do: {:noreply, st}

  defp task_result({:spread, result}), do: result
  defp task_result(other), do: {:error, {:crashed, other}}

  defp task_ended(:pull, st, result), do: pulled(st, result)
  # the pusher's call ended (it timed out, or went away) before an outcome: nothing failed here
  defp task_ended(:pushed, st, result), do: pulled(st, {:skip, {:push_ended, result}})
  defp task_ended(:push, st, result), do: pushed(st, result)
  defp task_ended(:undo, st, result), do: undone(st, result)
  defp task_ended(:check, st, result), do: checked(st, result)

  # -- one step of the state machine ----------------------------------------------------------

  defp step(%{busy: true} = st, _now), do: st

  defp step(st, now) do
    rows = Members.rows()
    st = own_release(st, Plan.release(rows, node()))
    node() |> Plan.decide(rows, st, now) |> act(st, now)
  end

  # Once this node runs the release, its policy (and the `fanout` it serves under) is the one of
  # its own stack entry, which its loader verified (`Plan.release/2`), not what the first row said
  # when the release was first seen.
  defp own_release(%{rel: {v, s}, release: old} = st, %{version: v, seq: s} = rel)
       when old != rel do
    :ets.insert(@table, {:fanout, rel.policy.fanout})
    %{st | release: rel}
  end

  defp own_release(st, _rel), do: st

  # carries out what `Plan.decide/4` answered, one clause per answer
  defp act(:none, st, _now) do
    # nothing with a policy at the head (none yet, undone, or superseded by a release without
    # one): Members judges the cluster as usual again
    if active?(), do: :ets.insert(@table, {:active, false})
    st
  end

  defp act({:reset, rel}, _st, _now) do
    :ets.insert(@table, {:active, true})
    :ets.insert(@table, {:fanout, rel.policy.fanout})
    publish(%{fresh({rel.version, rel.seq}) | release: rel, role: :pending})
  end

  defp act({:halt, reason}, st, _now), do: halted(st, reason)

  defp act({:become, :canary}, st, now),
    do: publish(%{st | role: :canary, stage: :soaking, soak_from: now, samples: []})

  # a node that came back with the release (a restart replays its store) checks itself
  defp act({:become, :upgraded}, st, _now),
    do: run(st, :check, fn -> {:spread, health_gate(st.release)} end)

  defp act(:sample, st, now), do: sample(st, now)

  defp act({:canary_passed, ratio}, st, _now) do
    event(st, :canary_passed, %{health: ratio})
    publish(%{st | stage: :passed, health: ratio})
  end

  defp act(:promote, st, _now) do
    event(st, :promoted, %{})
    publish(%{st | role: :spreader, stage: :live})
  end

  defp act({:pull, sources, slot}, st, now) do
    if setting(:pull) == false,
      # this node may not fetch (no route out): it asks to be pushed instead, at once
      do: ask_push(st),
      else: start_pull(st, sources, slot, now)
  end

  defp act({:push, target, _slot}, st, now) do
    st = %{st | push_next_at: now + setting(:backoff_ms)}
    rel = st.release |> Map.put(:epoch, st.epoch) |> Map.put(:retry, st.retry)
    run(st, :push, fn -> {:spread, push(rel, target)} end)
  end

  defp act({:wait, why}, st, _now), do: %{st | waiting: why}

  defp act({:undo, plan}, st, _now) do
    st = %{st | undo_attempts: st.undo_attempts + 1}
    # under the lock the holders are read again (a pull that ended a moment ago is included),
    # and the halt is checked again: a resume takes the same lock, so either it was applied
    # before (nothing is undone) or it is refused after (the release is gone)
    guard = fn -> GenServer.call(__MODULE__, :halted?, 5_000) end
    plan = plan |> Map.put(:refresh, true) |> Map.put(:guard, guard)
    run(st, :undo, fn -> {:spread, Members.undo_locked(plan)} end)
  end

  # every node sees it; none needs to tell the others (that would be N x N messages)
  defp act(:done, st, _now) do
    st = once(st, :done, %{})
    :ets.insert(@table, {:active, false})
    %{st | stage: :done}
  end

  defp act(:idle, st, _now), do: st

  defp ask_push(st) do
    if st.wants_push, do: st, else: publish(%{st | wants_push: true, stage: :waiting})
  end

  defp run(st, task, fun) do
    {_pid, ref} = spawn_monitor(fn -> exit(fun.()) end)
    %{st | ref: ref, busy: true, task: task}
  end

  defp halted(st, reason) do
    Logger.error(
      "hotcode: spread of #{inspect(st.rel)} HALTED (#{inspect(reason)}); no node starts a pull"
    )

    :ets.insert(@table, {:active, false})
    st = once(%{st | halted: reason, reason: reason}, :halted, %{reason: inspect(reason)})
    publish(%{st | stage: :halted})
  end

  # -- canary --------------------------------------------------------------------------------

  defp sample(st, now) do
    if st.last_sample == nil or now - st.last_sample >= setting(:sample_ms) do
      w = canary_sample()
      samples = [{now, w} | st.samples] |> Enum.take(10_000)
      window = for {at, x} <- samples, at >= now - st.release.policy.soak_ms, do: x
      health = Float.round(Enum.sum(window) / length(window), 3)
      st = %{st | samples: samples, last_sample: now, health: health}
      # canaries are few: their health is published at every sample so status can show it
      publish(st)
    else
      st
    end
  end

  @doc false
  # one canary sample: 1.0 good, 0.0 bad, or the ratio a canary_check returned (clamped)
  def canary_sample do
    :hotcode |> Application.get_env(:canary_check) |> run_canary_check() |> sample_weight()
  rescue
    _ -> 0.0
  catch
    _, _ -> 0.0
  end

  defp run_canary_check(nil), do: Hotcode.Health.check()
  defp run_canary_check({m, f, a}), do: apply(m, f, a)
  defp run_canary_check({m, f}), do: apply(m, f, [])

  defp sample_weight(r) when r in [:ok, true], do: 1.0
  defp sample_weight(x) when is_number(x), do: x |> max(0.0) |> min(1.0) |> Kernel.*(1.0)
  defp sample_weight(_other), do: 0.0

  defp checked(st, :ok) do
    st = event(st, :infected, %{via: :restart})
    publish(%{st | role: :upgraded, stage: :live})
  end

  defp checked(st, {:error, reason}) do
    {v, s} = st.rel
    rb = local_rollback(v, s)
    failed(st, {:unhealthy, reason}, rb)
  end

  # -- pulling ---------------------------------------------------------------------------------

  # the first eligible moment waits a random part of jitter_ms: the nodes of a group that
  # become eligible together do not all ask at once
  defp start_pull(%{next_at: nil} = st, _sources, _slot, now),
    do: %{st | next_at: now + :rand.uniform(max(setting(:jitter_ms), 1)), waiting: :jitter}

  defp start_pull(st, sources, slot, _now) do
    parent = self()
    rel = st.release |> Map.put(:epoch, st.epoch) |> Map.put(:retry, st.retry)

    {pid, ref} =
      spawn_monitor(fn ->
        exit({:spread, pull(parent, rel, Enum.shuffle(sources), slot)})
      end)

    %{st | ref: ref, pid: pid, busy: true, task: :pull, waiting: nil}
  end

  @doc false
  # Runs in its own process on the pending node. Takes a slot of the group's cap (a :global lock
  # among the group's nodes, released when this process ends), the roll lock of this node, then
  # fetches and deploys every release of the head's line this node lacks, through its own loader.
  #
  # `sources` is a list of nodes to pull from, or `{:pushed, [{version, bytes}], from}`: the
  # envelopes a spreader pushed (`accept_push/3`), which go through exactly the same steps. A
  # pushed envelope the loader refuses does not make this node `:failed` (unsolicited bytes must
  # cost it nothing); a pushed release that fails its health check does.
  def pull(parent, rel, sources, slot) do
    result =
      with {:ok, mine} <- Members.applied_here(),
           :ok <- take_slot(slot),
           :ok <- roll_lock() do
        try do
          pull_locked(parent, rel, sources, slot, mine)
        after
          :global.del_lock({Hotcode.Rollout, self()}, [node()])
        end
      end

    result = push_outcome(sources, result)

    # the slot (held by this process) is given up only once the outcome is published
    send(parent, {:outcome, self(), result})
    await_published()
    result
  end

  defp pull_locked(parent, rel, sources, slot, mine) do
    # the decision was made on a view that may be a moment old: under the slot, the
    # group's latest word (the node that held the slot before published its outcome
    # before it gave the slot up) decides whether the release is still going
    rows = fresh_rows(slot.nodes)

    if Plan.summary(rows, rel, rel[:epoch] || 0).halted != nil,
      do: {:skip, :halted},
      else: deploy_pulled(parent, rel, sources, mine)
  end

  defp deploy_pulled(parent, rel, sources, mine) do
    # said before the loader gets busy with the deploy (the status read for it goes
    # through the loader)
    send(parent, {:upgrading, self()})
    await_published()

    with {:ok, source, versions, fetch} <- fetch_plan(sources, rel, mine),
         :ok <- deploy_each(source, versions, rel, fetch),
         :ok <- health_verdict(rel) do
      {:ok, %{source: source, versions: versions, via: via(sources)}}
    end
  end

  # healthy, or rolled back here
  defp health_verdict(rel) do
    case health_gate(rel) do
      :ok -> :ok
      {:error, reason} -> {:failed, {:unhealthy, reason}, local_rollback(rel.version, rel.seq)}
    end
  end

  # a pushed envelope the loader refused costs this node nothing
  defp push_outcome({:pushed, _, _}, {:failed, {:refused, v, reason}, nil}),
    do: {:skip, {:push_refused, v, reason}}

  defp push_outcome(_sources, result), do: result

  # The table, with what each node of the group says about the spread read from that node itself
  # (its `meta/0`, an ETS read there), whatever the backend: the node that held this slot before
  # wrote its outcome there before it gave the slot up, so a failure in the group is never missed,
  # however late `:syn` or the announcements bring it.
  defp fresh_rows(group) do
    rows = Members.rows()
    metas = :erpc.multicall(group, __MODULE__, :meta, [], 5_000)

    fresh =
      for {n, {:ok, %{} = m}} <- Enum.zip(group, metas),
          into: %{},
          do: {n, Map.delete(m, :canary)}

    Enum.map(rows, &said_fresh(&1, fresh))
  end

  defp said_fresh({n, r}, fresh) when is_map_key(fresh, n),
    do: {n, %{r | spread: Map.merge(r.spread || %{}, Map.fetch!(fresh, n))}}

  defp said_fresh(row, _fresh), do: row

  defp via({:pushed, _, _}), do: :push
  defp via(_), do: :pull

  defp fetch_plan({:pushed, pairs, from}, _rel, _mine) do
    bytes = Map.new(pairs)
    {:ok, from, Enum.map(pairs, &elem(&1, 0)), fn v -> Map.fetch(bytes, v) end}
  end

  defp fetch_plan(sources, rel, mine) do
    sources = for n <- sources, do: {n, live_releases(n)}

    with {:ok, source, versions} <- plan(sources, rel.version, mine) do
      {:ok, source, versions, fn v -> Members.remote(source, __MODULE__, :serve, [v]) end}
    end
  end

  defp await_published do
    receive do
      :published -> :ok
    after
      15_000 -> :ok
    end
  end

  defp live_releases(n) do
    case Enum.find(Members.rows(), &(elem(&1, 0) == n)) do
      {_, r} -> r.releases
      nil -> []
    end
  end

  defp plan(sources, head, mine) do
    case Members.plan(sources, head, mine, []) do
      {:ok, source, versions} -> {:ok, source, versions}
      {:error, :no_stored_envelope, info} -> {:skip, {:no_stored_envelope, info}}
    end
  end

  defp deploy_each(_source, [], _rel, _fetch), do: :ok

  defp deploy_each(source, [version | rest], rel, fetch) do
    last? = rest == []

    opts =
      [require_rollout: true] ++
        if(last?, do: [expect: {rel.version, rel.seq}], else: []) ++
        if(last? and rel[:retry] == true, do: [retry: {rel.version, rel.seq}], else: [])

    with {:ok, bytes} <- fetched(fetch.(version), source),
         :ok <- deploy_fetched(bytes, version, opts) do
      deploy_each(source, rest, rel, fetch)
    end
  end

  defp fetched({:ok, bytes}, _source) when is_binary(bytes), do: {:ok, bytes}
  defp fetched({:error, :busy}, source), do: {:skip, {:busy, source}}
  defp fetched(other, source), do: {:skip, {:source, source, other}}

  defp deploy_fetched(bytes, version, opts) do
    case Hotcode.Loader.deploy_binary(bytes, opts) do
      {:ok, _} -> :ok
      {:error, reason} -> {:failed, {:refused, version, reason}, nil}
    end
  end

  # the gate after every node: settle, then the same health check a roll uses
  defp health_gate(_rel) do
    settle = setting(:settle_ms)
    if settle > 0, do: Process.sleep(settle)
    Hotcode.Health.check()
  end

  defp local_rollback(version, seq) do
    Hotcode.Loader.rollback(target_version: version, target_seq: seq, retryable: true)
  catch
    _, reason -> {:error, {:rollback_crashed, reason}}
  end

  # a slot of the group's cap: a :global lock on {Hotcode.Spread, key, i} among the group's
  # nodes, for the first free i below the cap. Held by this process: it ends with it.
  defp take_slot(%{key: key, nodes: nodes, cap: cap}) do
    nodes = Enum.filter(nodes, &(&1 == node() or &1 in Node.list()))

    if Enum.any?(0..(cap - 1), &:global.set_lock({{__MODULE__, key, &1}, self()}, nodes, 0)),
      do: :ok,
      else: {:skip, :cap}
  end

  defp roll_lock do
    if :global.set_lock({Hotcode.Rollout, self()}, [node()], 0),
      do: :ok,
      else: {:skip, :roll_in_progress}
  end

  defp pulled(st, {:ok, info}) do
    Logger.info("hotcode: spread: applied #{inspect(info.versions)} pulled from #{info.source}")

    st =
      event(%{st | attempts: st.attempts + 1}, :infected, %{
        source: info.source,
        via: Map.get(info, :via, :pull)
      })

    publish(%{
      st
      | role: :upgraded,
        stage: :live,
        last_error: nil,
        wants_push: false,
        retry: false
    })
  end

  defp pulled(st, {:skip, reason}) do
    Logger.debug("hotcode: spread: not pulling now (#{inspect(reason)})")
    backoff = setting(:backoff_ms)

    # a pull that failed because of the sources (none answered, none had it, all busy) counts
    # toward push_after_attempts; a full cap, a halt or a roll in progress do not
    fails = if source_problem?(reason), do: st.pull_failures + 1, else: st.pull_failures
    wants? = st.wants_push or fails >= st.release.policy.push_after_attempts

    st = %{
      st
      | last_error: reason,
        pull_failures: fails,
        next_at:
          System.monotonic_time(:millisecond) + backoff +
            :rand.uniform(max(setting(:jitter_ms), 1))
    }

    cond do
      wants? and not st.wants_push -> publish(%{st | wants_push: true, stage: :waiting})
      st.stage == :upgrading -> publish(%{st | stage: :waiting})
      true -> st
    end
  end

  defp pulled(st, {:failed, reason, rollback}), do: failed(st, reason, rollback)

  defp pulled(st, {:error, reason}), do: failed(st, reason, nil)

  defp source_problem?({:busy, _}), do: true
  defp source_problem?({:source, _, _}), do: true
  defp source_problem?({:no_stored_envelope, _}), do: true
  defp source_problem?(_), do: false

  defp failed(st, reason, rollback) do
    Logger.error(
      "hotcode: spread: this node could not take #{inspect(st.rel)}: #{inspect(reason, limit: 8)}" <>
        if(rollback, do: "; rolled back: #{inspect(rollback, limit: 6)}", else: "")
    )

    st = %{
      st
      | attempts: st.attempts + 1,
        last_error: reason,
        reason: reason,
        failed_epoch: st.epoch
    }

    st =
      event(st, :failed, %{
        reason: inspect(reason, limit: 8),
        rollback: inspect(rollback, limit: 6)
      })

    publish(%{st | role: :failed, stage: :idle})
  end

  # -- the undo of a halted release ---------------------------------------------------------------

  # not started (the lock is busy, or the release was resumed): not an attempt
  defp undone(st, {:skip, reason}) do
    Logger.debug("hotcode: spread: not undoing now (#{inspect(reason)})")
    %{st | undo_attempts: max(st.undo_attempts - 1, 0)}
  end

  defp undone(st, {_ok_or_error, info}) do
    info = Map.put(info, :via, :spread_halt)
    # the tables of every node record it (and the deadman never acts on it again)
    Members.tell_auto_rolled_back(info, [node() | Node.list()])
    # a failure is not retried: an operator decides
    if info.result == :ok, do: st, else: %{st | undo_attempts: 99}
  end

  # -- publishing --------------------------------------------------------------------------------

  defp publish(st) do
    st = %{st | updated_at: System.os_time(:millisecond)}
    write_meta(st)
    Members.announce_now()
    st
  end

  defp write_meta(st) do
    {v, s} = st.rel || {nil, nil}

    :ets.insert(
      @table,
      {:meta,
       %{
         version: v,
         seq: s,
         role: st.role,
         stage: st.stage,
         health: st.health,
         # text (what another node said is already text: not quoted twice)
         reason: reason_text(st.reason),
         updated_at: st.updated_at,
         epoch: if(st.role == :failed, do: st.failed_epoch, else: st.epoch),
         push: st.wants_push
       }}
    )
  end

  defp reason_text(nil), do: nil
  defp reason_text(reason) when is_binary(reason), do: reason
  defp reason_text(reason), do: inspect(reason, limit: 6)

  defp event(st, name, extra) do
    {v, s} = st.rel
    meta = Map.merge(%{version: v, seq: s, node: node()}, extra)
    :telemetry.execute([:hotcode, :spread, name], %{}, meta)
    Hotcode.Audit.record(Map.fetch!(@audit_events, name), meta)
    st
  end

  # halted and done are seen by every node: each says so once per release
  defp once(st, name, extra) do
    if MapSet.member?(st.emitted, name) do
      st
    else
      event(%{st | emitted: MapSet.put(st.emitted, name)}, name, extra)
    end
  end

  defp mode do
    conf = Application.get_env(:hotcode, :convergence, [])
    if is_list(conf), do: Keyword.get(conf, :mode, :report), else: :report
  end

  defp setting(key) do
    conf = Application.get_env(:hotcode, :spread, [])
    conf = if is_list(conf), do: conf, else: []
    Keyword.get(conf, key, Keyword.fetch!(@defaults, key))
  end
end
