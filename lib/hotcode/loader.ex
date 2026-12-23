defmodule Hotcode.Loader do
  @moduledoc """
  Applies a `Hotcode.Bundle` to the running node without restarting anything.
  All deploys on a node are serialized through this GenServer.

  Sequence:

    1. **plan**: diff by beam MD5, run `Hotcode.Analyzer`; `:block` findings abort
       (unless `force: true`), then `c:Hotcode.Hook.before_deploy/1` may veto
    2. snapshot the binaries being replaced (rollback needs them)
    3. `soft_purge` the old-code slot of every touched module. Processes still on
       two-versions-ago code get a GC first (they often only hold stale
       references); if any remain we ABORT instead of letting a hard purge kill them
    4. find the processes that must change with the code: gen_server/gen_statem/
       supervisor processes whose callback module changed, plus processes of
       configured `:carriers`, plus processes of configured `:hosts` (GenStage, gen_event, ...)
       whose hosted user module changed, plus (when a struct changes) processes running code under
       `allowed_prefixes` that answer `:sys` and whose state holds it, plus processes whose initial call is in a
       changed module (a Phoenix channel or LiveView runs its module inside Phoenix's
       server), and `:sys.suspend` them. Messages queue, sockets stay open
    5. check on copies, before loading: the new modules are loaded under other names
       (a shadow: no process can reach it) and run on copies of the rows of every
       `Hotcode.Table` they own (before step 4's suspension) and of the state of every
       suspended `Hotcode.Versioned` process (after it): upgrade chain, then downgrade chain.
       A failure refuses the release with nothing loaded (`loaded: false` in the error)
    6. `:code.prepare_loading` + `:code.finish_loading`: every module switches at once
    7. per process, in pid order: auto-migrate changed structs in its state
       (`Hotcode.StructMigrator`), then `:sys.change_code` (your `code_change/3`
       or `Hotcode.Versioned`)
    8. any failure: reverse the processes already migrated (with the NEW code still
       loaded, which is the only code able to downgrade its own state), then load
       the old binaries back (`loaded: true` in the error). A process whose downgrade
       fails is killed so its supervisor restarts it clean
    9. resume everything, soft-purge, persist the patch (`Hotcode.Store`), notify
       hooks and telemetry

  Which refusals come before loading and which only after is listed in the "How it works"
  guide, under "Refused before or after loading".

  Telemetry: `[:hotcode, :deploy]` and `[:hotcode, :rollback]` with
  `%{duration_ms: ms}` and `%{version:, result: :ok | :error}`.
  """

  use GenServer
  require Logger

  alias Hotcode.{
    Analyzer,
    AppSwap,
    Audit,
    Bundle,
    Guard,
    Hook,
    NewApps,
    RemovedApps,
    Store,
    StructMigrator,
    Supervision,
    Trust
  }

  def start_link(_), do: GenServer.start_link(__MODULE__, :ok, name: __MODULE__)

  @doc """
  Deploys an unpacked bundle. Options: `:force` (ignore `:block` findings),
  `:suspend_timeout` (ms, default 5000), `:store` (default true).
  """
  def deploy(%Bundle{} = bundle, opts \\ []),
    do: GenServer.call(__MODULE__, {:deploy, bundle, opts}, :infinity)

  @doc """
  The entry point for anything that arrives from outside: takes a signed
  `Hotcode.Envelope`, verifies it (`Hotcode.Trust`), and only then deploys. Nothing
  else in the library accepts remote code.
  """
  def deploy_binary(envelope, opts \\ []),
    do: GenServer.call(__MODULE__, {:deploy_signed, envelope, opts}, :infinity)

  @doc "Dry run: what would change, how many processes are involved, what the analyzer says."
  @spec plan(Bundle.t()) :: {:ok, map()}
  def plan(%Bundle{} = bundle), do: GenServer.call(__MODULE__, {:plan, bundle}, :infinity)

  @doc """
  Dry run of a SIGNED envelope: verifies it (one trusted signer is enough for a plan) and
  returns what would change without changing anything. Below the threshold of signers, a plan
  whose beams would create too many new atoms is refused (`{:too_many_atoms, count, limit}`,
  `config :hotcode, plan_new_atoms:`).

  The plan is `%{version:, changed:, new:, removed:, restart:, processes:, findings:}`;
  each finding is `%{severity: :block | :warn | :info, module:, code:, message:}`.
  """
  @spec plan_binary(binary()) :: {:ok, map()} | {:error, term()}
  def plan_binary(envelope), do: GenServer.call(__MODULE__, {:plan_signed, envelope}, :infinity)

  @doc """
  Would a deploy of this envelope be accepted RIGHT NOW? Runs every check a deploy runs
  (threshold signatures, audience, expiry, replay, base, requirements, policy, analyzer blocks)
  and changes nothing. `Hotcode.Rollout` asks every node this before touching any of them.
  """
  @spec preflight_binary(binary()) :: {:ok, map()} | {:error, term()}
  def preflight_binary(envelope),
    do: GenServer.call(__MODULE__, {:preflight_signed, envelope}, :infinity)

  @doc false
  # module => owning application, for modules a patch shipped (not in any .app file)
  def owners, do: GenServer.call(__MODULE__, :owners)

  @doc false
  # application versions a deploy has shipped (the `.app` file of a running app cannot change)
  def versions, do: GenServer.call(__MODULE__, :versions)

  @doc false
  # the live patches and the code each left, oldest first (`Hotcode.Live.entries/2`): what a peer
  # reads to tell whether it runs that code already, and that a release is live here
  def live, do: GenServer.call(__MODULE__, :live)

  @doc false
  # %{app_name => why} of the dependencies the last deploy was asked to remove and did not
  def kept, do: GenServer.call(__MODULE__, :kept)

  @doc false
  def tracked, do: GenServer.call(__MODULE__, :tracked)

  @doc """
  The modules of the application `app` on this node: those of its `.app` file, plus those hot
  deploys added to it, minus those they removed.

  `Application.spec(app, :modules)` and `:application.get_key(app, :modules)` read the `.app`
  file loaded at boot; a hot deploy does not change it, so a module a patch adds is missing
  there. A registry built from that list ("every module implementing `MyApp.Connector`")
  should be rebuilt from this function in `c:Hotcode.Hook.after_deploy/1` (the report lists
  the `new` and `removed` modules) and `c:Hotcode.Hook.after_rollback/1` (`unloaded`).

  A module is attributed to `app` when the patch said so (`mix hotcode.build` records each
  module's application). A rollback forgets what the undone patch added.
  """
  @spec modules(atom()) :: [module()]
  def modules(app) when is_atom(app) do
    # read from a copy the loader publishes, not by a call: hooks run inside the loader
    known = :persistent_term.get({__MODULE__, :modules}, %{owners: %{}, removed: []})
    name = Atom.to_string(app)
    listed = Application.spec(app, :modules) || []
    added = for {mod, ^name} <- known.owners, do: mod
    removed = Enum.filter(known.removed, &(:code.is_loaded(&1) == false))

    (listed -- removed) |> Enum.concat(added) |> Enum.uniq() |> Enum.sort()
  end

  @doc "Remote rollback: a signed rollback envelope (see `Hotcode.Envelope.build_rollback/1`)."
  def rollback_signed(envelope),
    do: GenServer.call(__MODULE__, {:rollback_signed, envelope}, :infinity)

  @doc """
  Reverts the most recent deploy (downgrade state, restore old code). In-VM use only: remote
  callers go through `rollback_signed/1`.

  `target_version: v` (and optionally `target_seq: seq`, the `seq` of the signed statement that
  applied it) makes the undo conditional: if the patch on top of this node's stack is not that
  one, nothing is undone and the answer is `{:error, {:not_top, v, top_version}}`.
  `Hotcode.Rollout` uses it so a failed roll can only undo the patch IT applied.
  """
  def rollback(opts \\ []), do: GenServer.call(__MODULE__, {:rollback, opts}, :infinity)

  @doc """
  The deadman's undo (`Hotcode.Cluster.Members`, `convergence: [mode: :auto]`): rolls back the
  release `version` applied by the signed statement `seq`, only if all of this holds on this
  node, and otherwise changes nothing:

    * this node's own `convergence` mode is `:auto`, or `:spread` for the undo of a halted spread
      (else `{:error, :auto_rollback_disabled}`);
    * no newer entry on the stack `requires` it (else `{:error, {:required_by, versions}}`);
    * it is on top of the stack (else `{:error, {:not_top, version, top}}`);
    * its stack entry carries the `auto_rollback` policy of its signed statement
      (else `{:error, :no_auto_rollback_policy}`);
    * in `:spread` mode, it also carries a rollout policy: only such a release spreads, and the
      deadman does not run in that mode (else `{:error, :no_rollout_policy}`);
    * the node is not locked (`{:error, :locked}`).

  A node where that release is not on the stack at all (already undone) answers
  `{:ok, :not_applied}`: the call is idempotent. No signature is asked for: the statement that
  deployed the release authorized its undo, and inside the cluster the cookie is the trust
  boundary, as for `Hotcode.Rollout`.
  """
  def auto_rollback(version, seq),
    do: GenServer.call(__MODULE__, {:auto_rollback, version, seq}, :infinity)

  @doc """
  Arms one retry of the statement `seq` that deployed `version` on this node, for
  `Hotcode.Spread` after a signed resume (verified by the caller): only if THIS node rolled that
  exact statement back itself after it failed its health gate in a spread
  (`rollback(target_version:, target_seq:, retryable: true)`), not by any other undo (a signed
  rollback, the deadman's or a halted spread's undo, a roll's). The next
  `deploy_binary(envelope, retry: {version, seq})` of that very statement then passes the replay
  check once; the replay counter is not lowered. `{:error, :not_rolled_back_here}` otherwise.
  Kept in memory: a restart forgets it.
  """
  def allow_retry(version, seq),
    do: GenServer.call(__MODULE__, {:allow_retry, version, seq})

  @doc """
  What this node has deployed: `%{node:, version:, history:, releases:, modules:, persisted:,
  last_seq:, accepting:, head:, required:, metadata:, spread:}`.
  `accepting` is false while the node is unconfigured,
  locked or locked out. `releases` is what this node's image already contains: the releases
  `config :hotcode, releases: [...]` declares, and those it found by comparing its code with its
  peers' (`Hotcode.Cluster.contained_releases/0`).

  `head` is the patch on top of the stack, or `nil`:

      %{version:, seq:,          # seq of the signed statement (nil: an unsigned in-VM deploy)
        requires: [version],     # signed: releases it needs live
        auto_rollback: nil | %{after_ms:, attempts:},   # the signed deadman policy
        rollout: nil | map,      # the signed rollout policy (Hotcode.Spread.Policy)
        applied_at:,             # when THIS node applied it, System.monotonic_time(:millisecond)
        applied_at_wall:}        # the same, System.os_time(:millisecond)

  `applied_at` is only comparable on this node. `required` lists every release that a patch on
  the stack `requires`. `metadata` is `Hotcode.Spread.metadata/0`, `spread` is
  `Hotcode.Spread.meta/0`.
  """
  @spec status() :: map()
  def status, do: GenServer.call(__MODULE__, :status)

  @doc """
  Forgets everything this loader knows: the stack of deploys (so nothing can be rolled back
  any more), the modules it tracks, and the replay window of signed statements. The code that
  is loaded stays loaded.

  **For tests only.** Each test that deploys starts from a loader that has deployed nothing;
  `use Hotcode.Test` calls it before and after every test. On a node that serves deploys it
  would reopen the replay window of the statements it has already applied.
  """
  @spec reset() :: :ok
  def reset, do: GenServer.call(__MODULE__, :reset)

  @doc """
  The processes still running the OLD code of `module` (the version a deploy displaced), without
  purging anything.

  A process in this list after a deploy is one the next deploy of `module` has to kill or refuse:
  a plain process that loops through a local call, or one inside a long call of the old code.
  `Hotcode.Loader` refuses (`{:error, {:lingering_old_code, %{module => pids}}}`) rather than
  kill it, and names the processes found here.
  """
  @spec pids_on_old_code(module()) :: [pid()]
  def pids_on_old_code(module),
    do:
      for(
        pid <- Process.list(),
        :erlang.check_process_code(pid, module, allow_gc: false) == true,
        do: pid
      )

  # -- server ---------------------------------------------------------------

  @impl true
  def init(:ok) do
    # kept outside the process too, so even a crashed-and-restarted loader cannot
    # reopen the replay window when there is no store directory
    seq = max(Store.read_seq(), :persistent_term.get({__MODULE__, :seq}, 0))
    {:ok, %{current: %{}, stack: [], version: nil, last_seq: seq, owners: %{}, versions: %{}}}
  end

  @impl true
  def handle_call({:plan, bundle}, _from, st), do: {:reply, {:ok, build_plan(bundle, st)}, st}

  def handle_call({:deploy, bundle, opts}, _from, st) do
    # a deadman or rollout policy only ever comes from a verified statement (a signed deploy, or
    # a stored one re-verified at boot): an unsigned in-VM bundle cannot carry one
    opts =
      if match?(%Bundle{trust: :verified}, bundle),
        do: opts,
        else: Keyword.drop(opts, [:auto_rollback, :rollout, :remove_apps])

    case trusted?(bundle) do
      true -> run_deploy(bundle, st, opts, %{})
      false -> {:reply, {:error, :unsigned_patch_rejected}, st}
    end
  end

  def handle_call({:deploy_signed, envelope, opts}, _from, st) do
    # a retry armed by a verified resume (`allow_retry/2`): the replay check lets THAT seq, and
    # only that one, through once more; everything else is checked as for any deploy
    {vst, retry} = armed_retry(opts[:retry], st)

    with :ok <- Guard.check(),
         {:ok, bundle, ctx} <- verify(envelope, vst, deploy_mode(opts[:live])),
         :ok <- check_live(opts[:live], ctx),
         :ok <- check_retry(retry, ctx),
         :ok <- check_spread(ctx, opts),
         :ok <- check_base(ctx.statement, bundle),
         :ok <- check_requires(ctx.requires, st) do
      # whether to override analyzer blocks is the SIGNERS' decision, never the caller's
      opts =
        Keyword.merge(opts,
          force: ctx.force,
          envelope: envelope,
          seq: ctx.seq,
          restart_apps: apps(ctx.restart_apps),
          accept_major: ctx.accept_major,
          remove_apps: ctx.remove_apps,
          # kept in the stack entry: what this release depends on, and the deadman policy the
          # same signatures authorized
          requires: ctx.requires,
          auto_rollback: ctx.auto_rollback,
          rollout: ctx.rollout
        )
        |> Keyword.drop([:expect, :require_rollout, :retry, :live])

      {:reply, reply, st} = run_deploy(bundle, st, opts, ctx)
      st = if match?({:ok, _}, reply), do: bump_seq(st, ctx.seq), else: st
      st = if match?({:ok, _}, reply) and retry, do: retried(st, retry), else: st
      {:reply, reply, st}
    else
      {:error, reason} = error ->
        reject(reason)
        {:reply, error, st}
    end
  end

  def handle_call({:preflight_signed, envelope}, _from, st) do
    # the steps after verification run the analyzer and the operator's hooks: guarded like a
    # deploy, so nothing they raise, throw or exit with can take the loader (and its history) down
    with :ok <- Guard.check(),
         {:ok, bundle, ctx} <- verify(envelope, st, :preflight),
         {:ok, plan} <- guarded(fn -> preflight_checks(bundle, ctx, st) end) do
      {:reply, {:ok, plan}, st}
    else
      {:error, reason} = error ->
        reject(reason)
        {:reply, error, st}
    end
  end

  def handle_call({:plan_signed, envelope}, _from, st) do
    with :ok <- Guard.check(),
         {:ok, bundle, ctx} <- verify(envelope, st, :plan),
         :ok <- plan_atom_gate(bundle, ctx),
         {:ok, plan} <- guarded(fn -> plan_checks(bundle, ctx, st) end) do
      {:reply, {:ok, plan}, st}
    else
      {:error, reason} = error ->
        reject(reason)
        {:reply, error, st}
    end
  end

  def handle_call(:tracked, _from, st), do: {:reply, st.current, st}
  def handle_call(:owners, _from, st), do: {:reply, st.owners, st}

  def handle_call(:live, _from, st),
    do: {:reply, Hotcode.Live.entries(st.stack, &Hotcode.Live.running(&1, st.current)), st}

  def handle_call(:versions, _from, st), do: {:reply, st.versions, st}
  def handle_call(:kept, _from, st), do: {:reply, Map.get(st, :kept, %{}), st}

  # Remote rollbacks are authorized exactly like deploys: a signed statement naming
  # the version it undoes, signed by `threshold` trusted keys. (A manual lock still
  # applies; the failure lockout deliberately does not, so an incident can be undone
  # while someone is flooding the node.)
  def handle_call({:rollback_signed, envelope}, _from, st) do
    with :ok <- not_locked(),
         {:ok, ctx} <- safe(fn -> Trust.verify_rollback(envelope, last_seq: st.last_seq) end),
         :ok <- check_target(ctx.target_version, st) do
      {:reply, reply, st} = rollback_now(st, [], ctx)
      st = if match?({:ok, _}, reply), do: bump_seq(st, ctx.seq), else: st
      {:reply, reply, st}
    else
      {:error, reason} = error ->
        reject(reason)
        {:reply, error, st}
    end
  end

  # The deadman (`Hotcode.Cluster.Members`, mode :auto) undoing a release whose SIGNED statement
  # carried `auto_rollback`. No new signature: the deploy's own signers authorized this undo, and
  # the cookie is the trust boundary inside the cluster as for a roll. What is checked is that
  # this node opted in, and that the entry is the one named, on top, and carries the policy.
  def handle_call({:auto_rollback, version, seq}, _from, st) do
    above = Enum.take_while(st.stack, &(not same_entry?(&1, version, seq)))
    required_by = for e <- above, version in Map.get(e, :requires, []), do: e.version

    cond do
      auto_mode() not in [:auto, :spread] ->
        {:reply, {:error, :auto_rollback_disabled}, st}

      not Enum.any?(st.stack, &same_entry?(&1, version, seq)) ->
        # already undone here (or never applied): nothing to do, and that is not a failure
        {:reply, {:ok, :not_applied}, st}

      # never undo a release that a newer applied release depends on
      required_by != [] ->
        {:reply, {:error, {:required_by, required_by}}, st}

      above != [] ->
        {:reply, {:error, {:not_top, version, hd(st.stack).version}}, st}

      entry_refusal(hd(st.stack)) != nil ->
        {:reply, {:error, entry_refusal(hd(st.stack))}, st}

      not_locked() != :ok ->
        {:reply, {:error, :locked}, st}

      true ->
        rollback_now(st, [], %{signers: [], via: :auto_rollback})
    end
  end

  def handle_call({:rollback, opts}, _from, st) do
    case check_top(opts[:target_version], opts[:target_seq], st) do
      :ok -> rollback_top(st, opts)
      error -> {:reply, error, st}
    end
  end

  def handle_call({:allow_retry, version, seq}, _from, st) do
    r = {version, seq}

    if MapSet.member?(Map.get(st, :retryable, MapSet.new()), r),
      do:
        {:reply, :ok,
         st
         |> Map.update!(:retryable, &MapSet.delete(&1, r))
         |> Map.update(:armed, MapSet.new([r]), &MapSet.put(&1, r))},
      else: {:reply, {:error, :not_rolled_back_here}, st}
  end

  def handle_call(:status, _from, st) do
    {:reply,
     %{
       node: node(),
       version: st.version,
       history: Enum.map(st.stack, & &1.version),
       releases: Hotcode.Cluster.contained_releases(),
       modules: st.current |> Map.keys() |> Enum.sort(),
       dependencies: dependencies(st),
       persisted: Store.enabled?(),
       last_seq: st.last_seq,
       accepting: Trust.configured?() and Guard.check() == :ok,
       head: head_of(st.stack),
       required: st.stack |> Enum.flat_map(&Map.get(&1, :requires, [])) |> Enum.uniq(),
       # what this node tells its peers about the spread of a release (`Hotcode.Spread`)
       metadata: Hotcode.Spread.metadata(),
       spread: Hotcode.Spread.meta()
     }, st}
  end

  def handle_call(:reset, _from, _st) do
    :persistent_term.erase({__MODULE__, :seq})
    :persistent_term.erase({__MODULE__, :plan_atoms})
    Hotcode.Cluster.put_verified([])

    st = %{current: %{}, stack: [], version: nil, last_seq: 0, owners: %{}, versions: %{}}
    {:reply, :ok, publish_modules(st)}
  end

  # what patches did to the applications of this node
  defp dependencies(st) do
    gone = for %{removed_apps: removed} <- st.stack, %{app: app} <- removed, do: app
    added = for %{new_apps: new} <- st.stack, %{app: app} <- new, do: app

    loaded =
      for {app, _, _} <- Application.loaded_applications(), not RemovedApps.removed?(app), do: app

    %{
      added: Enum.sort(for app <- Enum.uniq(added), app in loaded, do: app),
      removed: Enum.sort(Enum.uniq(gone) -- loaded),
      kept: Map.get(st, :kept, %{})
    }
  end

  defp head_of([]), do: nil

  defp head_of([top | _]) do
    %{
      version: top.version,
      seq: top.seq,
      requires: Map.get(top, :requires, []),
      auto_rollback: Map.get(top, :auto_rollback),
      rollout: Map.get(top, :rollout),
      applied_at: Map.get(top, :applied_at),
      applied_at_wall: Map.get(top, :applied_at_wall)
    }
  end

  # the retry a signed deploy names, if `allow_retry/2` armed it: the replay check is lowered for
  # that seq alone, on a copy of the state used for verification only (`check_retry/2` then
  # requires that exact statement); the stored counter is not touched
  defp armed_retry({_v, s} = r, st) when is_integer(s) do
    if MapSet.member?(Map.get(st, :armed, MapSet.new()), r),
      do: {%{st | last_seq: min(st.last_seq, s - 1)}, r},
      else: {st, nil}
  end

  defp armed_retry(_retry, st), do: {st, nil}

  defp rollback_top(st, opts) do
    {:reply, reply, st} =
      rollback_now(st, Keyword.drop(opts, [:target_version, :target_seq, :retryable]), %{})

    {:reply, reply, remember_retryable(st, reply, opts)}
  end

  # `Hotcode.Spread` undoing what failed its own health gate: remembered, so a signed resume
  # may let this exact statement through once more (`allow_retry/2`)
  defp remember_retryable(st, {:ok, _}, opts) do
    r = {opts[:target_version], opts[:target_seq]}

    if opts[:retryable] == true and is_integer(opts[:target_seq]),
      do: Map.update(st, :retryable, MapSet.new([r]), &MapSet.put(&1, r)),
      else: st
  end

  defp remember_retryable(st, _reply, _opts), do: st

  # `live: {version, seq}` (`Hotcode.Cluster.Members`, a node catching up): a connected peer's
  # loader says that very statement is live there, so this node may apply it after its expiry.
  # Everything else is checked as for any deploy, the replay counter included.
  defp deploy_mode(nil), do: :deploy
  defp deploy_mode({_version, _seq}), do: :catch_up

  defp check_live(live, ctx), do: check_retry(live, ctx)

  # an armed retry is for exactly that statement
  defp check_retry(nil, _ctx), do: :ok

  defp check_retry({v, s}, ctx) do
    if {ctx.statement["version"], ctx.seq} == {v, s},
      do: :ok,
      else:
        {:error, {:not_expected, %{expected: {v, s}, got: {ctx.statement["version"], ctx.seq}}}}
  end

  # used once: disarmed, and the stored copy may replay at boot again
  defp retried(st, {_v, s} = r) do
    Store.unrevoke(s)
    Map.update(st, :armed, MapSet.new(), &MapSet.delete(&1, r))
  end

  # A node pulling a release from a peer (`Hotcode.Spread`) names what it expects: the bytes came
  # from another node, so after verifying them it checks they are THAT release, and that its
  # signers put a rollout policy in it (nodes only spread what the signers let them spread).
  defp check_spread(ctx, opts) do
    cond do
      opts[:require_rollout] && ctx.rollout == nil ->
        {:error, :no_rollout_policy}

      (expect = opts[:expect]) && expect != {ctx.statement["version"], ctx.seq} ->
        {:error, {:not_expected, %{expected: expect, got: {ctx.statement["version"], ctx.seq}}}}

      true ->
        :ok
    end
  end

  # what the entry on top must carry for an automatic undo: the signed `auto_rollback` policy, and
  # in spread mode a rollout policy too (the only automatic undo there is that of a halted spread,
  # only a release with a rollout policy spreads, and the deadman does not run in that mode)
  defp entry_refusal(top) do
    cond do
      Map.get(top, :auto_rollback) == nil -> :no_auto_rollback_policy
      auto_mode() == :spread and Map.get(top, :rollout) == nil -> :no_rollout_policy
      true -> nil
    end
  end

  defp same_entry?(entry, version, seq),
    do: entry.version == version and (is_nil(seq) or entry.seq == seq)

  defp auto_mode do
    conf = Application.get_env(:hotcode, :convergence, [])
    if is_list(conf), do: Keyword.get(conf, :mode, :report), else: :report
  end

  defp not_locked do
    case Guard.check() do
      {:error, :locked} = e -> e
      _ -> :ok
    end
  end

  defp check_target(version, %{version: version}), do: :ok

  defp check_target(version, st),
    do: {:error, {:rollback_target_mismatch, %{asked: version, running: st.version}}}

  defp rollback_now(%{stack: []} = st, _opts, _ctx),
    do: {:reply, {:error, :nothing_to_roll_back}, st}

  defp rollback_now(%{stack: [entry | rest]} = st, opts, ctx) do
    t0 = System.monotonic_time(:millisecond)
    # the old code calls them
    gone = Map.get(entry, :removed_apps, [])
    not_started = RemovedApps.restore(gone)
    {st, entry} = put_apps_back(st, entry)

    case guarded(fn -> do_rollback(entry, opts) end) do
      {:ok, report} ->
        Audit.record(
          :rolled_back,
          Map.merge(
            %{
              version: entry.version,
              to: entry.previous_version,
              signers: Map.get(ctx, :signers, [])
            },
            Map.take(ctx, [:via])
          )
        )

        # the old code is back, so nothing calls the added applications any more
        added = Map.get(entry, :new_apps, [])
        NewApps.uninstall(added)

        current =
          Enum.reduce(entry.previous, Map.drop(st.current, Enum.flat_map(added, & &1.modules)), fn
            {m, nil}, acc -> Map.delete(acc, m)
            {m, bin}, acc -> Map.put(acc, m, bin)
          end)

        Store.drop(entry[:stored], entry.seq)
        # a rolled-back patch must not come back from the store at the next boot
        if entry.seq, do: Store.revoke(entry.seq)

        # for hooks that keep registries of modules: what the undo touched, and the modules
        # it unloaded (those the undone patch had added)
        report =
          Map.merge(report, %{
            removed_apps: Enum.map(added, & &1.app),
            restored_apps: Enum.map(gone, & &1.app),
            not_started_apps: not_started,
            modules: Enum.sort(entry.mods),
            unloaded:
              entry.previous
              |> Enum.filter(&(elem(&1, 1) == nil))
              |> Enum.map(&elem(&1, 0))
              |> Enum.sort()
          })

        st =
          publish_modules(%{
            st
            | stack: rest,
              current: current,
              version: entry.previous_version,
              owners: Map.get(entry, :owners_before, st.owners),
              versions: Map.get(entry, :versions_before, st.versions)
          })

        Hook.notify(:after_rollback, report)
        telemetry(:rollback, t0, entry.version, :ok)
        {:reply, {:ok, report}, st}

      {:error, _} = error ->
        telemetry(:rollback, t0, entry.version, :error)
        {:reply, error, st}
    end
  end

  # The applications this entry removed are running again, whether or not its code can be undone.
  defp put_apps_back(st, entry) do
    removed = Map.get(entry, :removed_apps, [])
    names = for %{app: app} <- removed, do: Atom.to_string(app)
    modules = for %{modules: code} <- removed, {mod, _, _} <- code, do: mod
    entry = Map.put(entry, :removed_apps, [])

    st = %{
      st
      | current: Map.merge(st.current, Map.get(entry, :removed_code, %{})),
        owners: Map.merge(st.owners, Map.take(entry.owners_before, modules)),
        versions: Map.merge(st.versions, Map.take(entry.versions_before, names)),
        stack: [entry | tl(st.stack)]
    }

    {Map.put(st, :kept, %{}), entry}
  end

  # -- trust ----------------------------------------------------------------

  # In-VM callers (tests, boot replay) hand over bundles that were verified, or
  # explicitly opt out with config :hotcode, unsafe_allow_unsigned: true.
  defp trusted?(%Bundle{trust: :verified}), do: true

  defp trusted?(%Bundle{trust: nil}),
    do: Application.get_env(:hotcode, :unsafe_allow_unsigned, false)

  # Verification handles untrusted input, so it must never be able to take the loader
  # down: a crash here would drop all rollback history and the replay counter.
  defp verify(envelope, st, mode),
    do: safe(fn -> Trust.verify(envelope, last_seq: st.last_seq, mode: mode) end)

  defp safe(fun) do
    fun.()
  rescue
    _ -> {:error, :malformed_envelope}
  catch
    _, _ -> {:error, :malformed_envelope}
  end

  # A patch is only valid on top of the exact code it was built against.
  # The statement must name the current code of EVERY module the patch touches, so a
  # signature can never apply on top of code its signers did not look at.
  defp check_base(statement, bundle) do
    base = statement["base"] || %{}
    touched = Enum.map(Map.keys(bundle.modules) ++ bundle.removed, &Atom.to_string/1)

    case Enum.reject(touched, &Map.has_key?(base, &1)) do
      [] -> check_base_md5s(base)
      unbound -> {:error, {:unbound_modules, Enum.sort(unbound)}}
    end
  end

  defp check_base_md5s(base) do
    case for({name, md5} <- base, current(existing_module(name)) != md5, do: name) do
      [] -> :ok
      mismatched -> {:error, {:base_mismatch, Enum.sort(mismatched)}}
    end
  end

  defp check_not_blocked(_plan, true), do: :ok

  defp check_not_blocked(plan, _force) do
    case Analyzer.blocking(plan.findings) do
      [] -> :ok
      blockers -> {:error, {:blocked, blockers}}
    end
  end

  # A release can depend on an earlier one being live (a wire format every node must read before
  # any node writes it). The node checks its own stack; `Hotcode.Rollout` asks every node first.
  defp check_requires([], _st), do: :ok

  defp check_requires(requires, st) do
    # live: every hot patch on the stack (a rolled-back one is no longer on it), plus the releases
    # this node's image contains, declared or verified (a release folded into a cold deploy)
    applied =
      [st.version | Enum.map(st.stack, & &1.version)] ++ Hotcode.Cluster.contained_releases()

    case Enum.reject(requires, &(&1 in applied)) do
      [] -> :ok
      missing -> {:error, {:requires_not_applied, missing}}
    end
  end

  # A conditional undo (the roll that applied a patch undoing it) must hit that patch and no
  # other: another operator's patch may have landed on top in the meantime.
  defp check_top(nil, _seq, _st), do: :ok

  defp check_top(version, seq, %{stack: [%{version: version} = top | _]})
       when is_nil(seq) or seq == top.seq,
       do: :ok

  defp check_top(version, _seq, %{stack: [top | _]}),
    do: {:error, {:not_top, version, top.version}}

  defp check_top(version, _seq, %{stack: []}), do: {:error, {:not_top, version, nil}}

  # a name that was never an atom here cannot be a loaded module
  defp existing_module(name) do
    String.to_existing_atom(name)
  rescue
    ArgumentError -> nil
  end

  defp current(nil), do: nil

  # What this node runs for `mod`: the loaded beam, or, on a node that loads lazily and
  # has not touched it yet, the beam the code server would load on first use.
  defp current(mod) do
    case :code.is_loaded(mod) do
      false -> object_code_md5(object_code(mod))
      _ -> Base.encode16(mod.module_info(:md5))
    end
  end

  defp object_code_md5(nil), do: nil

  defp object_code_md5(bin) do
    {:ok, {_, md5}} = :beam_lib.md5(bin)
    Base.encode16(md5)
  end

  # only rejections that could be an attack feed the lockout (`Hotcode.Guard.reject/2`);
  # operational refusals (locked, base mismatch) do not
  defp reject(reason), do: Guard.reject(reason)

  # Nothing that goes wrong while deploying may take the loader down with it: a crash
  # forgets the rollback history of everything already deployed.
  defp guarded(fun) do
    fun.()
  rescue
    e ->
      Logger.error(
        "hotcode: deploy step crashed: " <> Exception.format(:error, e, __STACKTRACE__)
      )

      {:error, {:crashed, Exception.message(e)}}
  catch
    kind, reason ->
      Logger.error("hotcode: deploy step crashed: #{inspect({kind, reason})}")
      {:error, {:crashed, {kind, reason}}}
  end

  # The replay counter only ever goes up. An armed retry (`allow_retry/2`) re-applies a statement
  # whose seq is below the counter; it must not pull the counter down to that seq, or every
  # statement accepted since (a signed rollback among them) would become replayable.
  defp bump_seq(st, seq) do
    seq = max(st.last_seq, seq)
    Store.write_seq(seq)

    :persistent_term.put(
      {__MODULE__, :seq},
      max(seq, :persistent_term.get({__MODULE__, :seq}, 0))
    )

    %{st | last_seq: seq}
  end

  defp run_deploy(bundle, st, opts, ctx) do
    t0 = System.monotonic_time(:millisecond)

    case guarded(fn -> deploy_and_remove(bundle, st, opts, t0) end) do
      {:ok, report, st} ->
        telemetry(:deploy, t0, bundle.version, :ok)

        Audit.record(:deployed, %{
          version: bundle.version,
          signers: Map.get(ctx, :signers, []),
          changed: length(report.changed),
          removed: length(report.removed)
        })

        {:reply, {:ok, report}, st}

      {:error, reason} = error ->
        telemetry(:deploy, t0, bundle.version, :error)
        Audit.record(:failed, %{version: bundle.version, reason: inspect(reason, limit: 8)})
        {:reply, error, st}
    end
  end

  # The dependencies the project no longer has go once the new code is live. That never fails the
  # deploy: one that may still be needed is kept, and the report says why.
  defp deploy_and_remove(bundle, st, opts, t0) do
    wanted = opts[:remove_apps] || %{}

    case deploy_with_apps(bundle, st, opts, t0) do
      {:ok, report, st2} when map_size(wanted) > 0 ->
        {removed, kept} =
          RemovedApps.remove(wanted, %{
            current: st2.current,
            owners: st2.owners,
            versions: Hotcode.Manifest.app_versions(st2.versions),
            boot: Keyword.get(opts, :boot, false)
          })

        for {app, why} <- kept, do: Logger.warning("hotcode: kept application #{app}: #{why}")
        st3 = record_removed(st, st2, {removed, kept}, bundle, opts)

        {:ok,
         Map.merge(report, %{
           removed_apps: Enum.map(removed, & &1.app),
           kept_apps: kept,
           persisted: hd(st3.stack)[:stored] != nil
         }), st3}

      other ->
        other
    end
  end

  defp record_removed(before, after_deploy, {removed, kept}, bundle, opts) do
    names = for %{app: app} <- removed, do: Atom.to_string(app)
    modules = for %{modules: code} <- removed, {mod, _, _} <- code, do: mod
    {entry, rest} = own_entry(before, after_deploy, bundle, opts)

    entry =
      Map.merge(entry, %{
        removed_apps: removed,
        removed_code: Map.take(after_deploy.current, modules)
      })

    %{
      after_deploy
      | current: Map.drop(after_deploy.current, modules),
        owners: Map.drop(after_deploy.owners, modules),
        versions: Map.drop(after_deploy.versions, names),
        stack: [entry | rest],
        version: bundle.version
    }
    |> Map.put(:kept, kept)
    |> publish_modules()
  end

  # The stack entry of this deploy. One that changed no existing code gets an entry of its own.
  defp own_entry(before, after_deploy, bundle, opts) do
    if after_deploy.stack == before.stack do
      stored = persist(bundle, %{}, opts)
      {Map.put(empty_entry(bundle, before, opts), :stored, stored), before.stack}
    else
      {hd(after_deploy.stack), tl(after_deploy.stack)}
    end
  end

  # New applications are loaded and started before anything existing is touched (nothing calls
  # them yet), then the rest of the patch deploys as usual. Whatever stops that removes them.
  defp deploy_with_apps(bundle, st, opts, t0) do
    case NewApps.split(bundle) do
      {[], _} ->
        do_deploy(bundle, st, opts, t0)

      {_pending, rest} ->
        with {:ok, added} <- NewApps.install(bundle) do
          try do
            do_deploy(rest, st, opts, t0)
          catch
            kind, reason ->
              NewApps.uninstall(added)
              :erlang.raise(kind, reason, __STACKTRACE__)
          else
            {:ok, report, st2} ->
              {:ok, Map.put(report, :new_apps, Enum.map(added, & &1.app)),
               record_apps(st, st2, added, bundle, opts)}

            error ->
              NewApps.uninstall(added)
              error
          end
        end
    end
  end

  # The added applications join the stack entry of this deploy, so that its rollback stops them.
  defp record_apps(before, after_deploy, added, bundle, opts) do
    modules = Enum.flat_map(added, & &1.modules)

    {entry, rest} = own_entry(before, after_deploy, bundle, opts)

    st = %{
      after_deploy
      | current:
          Map.merge(after_deploy.current, Map.new(modules, &{&1, bundle.modules[&1].binary})),
        owners: Map.merge(after_deploy.owners, Map.take(bundle.apps, modules)),
        versions: Map.merge(after_deploy.versions, bundle.versions),
        stack: [Map.put(entry, :new_apps, added) | rest],
        version: bundle.version
    }

    publish_modules(st)
  end

  defp empty_entry(bundle, st, opts) do
    %{
      version: bundle.version,
      previous_version: st.version,
      mods: [],
      changed: [],
      seq: opts[:seq],
      requires: Keyword.get(opts, :requires, []),
      auto_rollback: opts[:auto_rollback],
      rollout: opts[:rollout],
      applied_at: System.monotonic_time(:millisecond),
      applied_at_wall: System.os_time(:millisecond),
      owners_before: st.owners,
      versions_before: st.versions,
      restart: [],
      previous: %{},
      vsns: %{},
      down: %{},
      tables: []
    }
  end

  # -- plan -----------------------------------------------------------------

  # A module that exists on the code path but has not been touched yet IS what this
  # node runs: the code server would load it on first use (dev nodes, and a node that
  # is replaying stored patches at boot, before anything has called it). Load it now
  # so it is snapshotted as the previous version instead of looking like a new module.
  # This only runs after the patch has been verified.
  defp load_existing(bundle) do
    for mod <- Map.keys(bundle.modules) ++ bundle.removed,
        :code.is_loaded(mod) == false,
        is_list(:code.which(mod)) do
      Code.ensure_loaded(mod)
    end

    :ok
  end

  @restartable [:application_callback, :nif, :on_load]

  # names that were never atoms here are not running applications
  defp apps(names) do
    Enum.flat_map(names, fn name ->
      try do
        [String.to_existing_atom(name)]
      rescue
        ArgumentError -> []
      end
    end)
  end

  # A blocking finding about an Application callback, a NIF or an @on_load module is
  # lifted to a warning when the module's application may be restarted in place:
  # the signers asked for it AND the node's operator allowed it (Hotcode.AppSwap).
  defp lift_restartable(findings, requested, boot?, owners) do
    # At boot the application is not running yet: nothing uses the old code, so there
    # is nothing to restart and the new code can simply be loaded (still only if the
    # operator allowed that app to be restarted at all).
    ok =
      for app <- requested,
          AppSwap.check(app) == :ok or (boot? and AppSwap.permitted?(app) and not running?(app)),
          do: app

    {lifted, apps} =
      Enum.map_reduce(findings, [], fn
        %{severity: :block, code: code, module: _} = f, acc when code in @restartable ->
          lift_finding(f, acc, ok, owners)

        f, acc ->
          {f, acc}
      end)

    {lifted, apps |> Enum.uniq() |> Enum.filter(&running?/1) |> Enum.sort()}
  end

  defp lift_finding(%{module: mod} = f, acc, ok, owners) do
    # a module an earlier patch added is in no .app file: the patch named its app
    app = AppSwap.owner(mod) || hot_owner(owners, mod)

    if app in ok do
      {%{
         f
         | severity: :warn,
           message: f.message <> "; application #{app} will be restarted in place"
       }, [app | acc]}
    else
      {f, acc}
    end
  end

  defp running?(app), do: List.keymember?(Application.started_applications(), app, 0)

  defp hot_owner(owners, mod) do
    case owners do
      %{^mod => name} when is_binary(name) -> loaded_app_named(name)
      _ -> nil
    end
  end

  defp loaded_app_named(name) do
    Enum.find_value(Application.loaded_applications(), fn {app, _, _} ->
      if Atom.to_string(app) == name, do: app
    end)
  end

  defp build_plan(bundle, st, restart_apps \\ [], boot? \\ false, accept_major \\ []) do
    load_existing(bundle)
    changed = for {mod, %{md5: md5}} <- bundle.modules, changed?(mod, md5), do: mod
    removed = Enum.filter(bundle.removed, &(:code.is_loaded(&1) != false))

    no_rollback =
      for {mod, :unavailable} <- snapshot(changed ++ removed, st) do
        Analyzer.finding(
          :block,
          mod,
          :no_rollback_binary,
          "the beam on disk for #{inspect(mod)} differs from the one loaded, so this deploy could not be rolled back"
        )
      end

    {findings, restart} =
      lift_restartable(
        Analyzer.run(bundle, changed, removed,
          versions: Hotcode.Manifest.app_versions(st.versions),
          accept_major: accept_major
        ) ++ no_rollback,
        restart_apps,
        boot?,
        st.owners
      )

    findings =
      findings ++
        Hotcode.CrossNode.findings(bundle, changed, fn -> caller_binaries(changed, st) end)

    scan = scan(changed, %{closures: changed ++ removed, limit?: true})

    %{
      version: bundle.version,
      changed: Enum.sort(changed),
      new: changed |> Enum.filter(&(:code.is_loaded(&1) == false)) |> Enum.sort(),
      removed: Enum.sort(removed),
      restart: restart,
      processes: length(scan.pids),
      findings: findings ++ scan_findings(scan)
    }
  end

  # The code the node runs now, for `Hotcode.CrossNode`: the loaded modules under
  # `allowed_prefixes` or under the top-level namespace of a changed module, as loaded (a
  # patched module's binary is the one this loader holds, not the release's file on disk).
  defp caller_binaries(changed, st) do
    tops = for m <- changed, do: m |> inspect() |> String.split(".") |> hd()
    prefixes = Enum.uniq(Application.get_env(:hotcode, :allowed_prefixes, []) ++ tops)

    for {mod, file} <- :code.all_loaded(),
        file != :preloaded,
        Trust.prefix_allowed?(mod, prefixes),
        bin = st.current[mod] || object_code(mod),
        bin != nil,
        do: {mod, bin}
  end

  defp object_code(mod) do
    case :code.get_object_code(mod) do
      {^mod, bin, _file} -> bin
      :error -> nil
    end
  end

  # What reading the states before the deploy found: closures that point at code this deploy
  # displaces (`Hotcode.Closures`), and a struct scan too large to run (`struct_scan:`).
  defp scan_findings(scan) do
    severity =
      if Application.get_env(:hotcode, :block_on_closure_in_state, false),
        do: :block,
        else: :warn

    closures =
      scan.closures
      |> Enum.flat_map(fn {pid, mod, hits} -> for hit <- hits, do: {pid, mod, hit} end)
      |> Enum.group_by(fn {_pid, mod, hit} -> {mod, hit.module, hit.path} end)
      |> Enum.sort()
      |> Enum.map(fn {{mod, defined_in, path}, [{pid, _, _} | _] = all} ->
        closure_finding(severity, mod, defined_in, path, pid, length(all))
      end)

    closures ++
      limit_findings(scan.limit) ++ sampled_findings(scan.sampled) ++ silent_findings(scan.silent)
  end

  # processes the struct scan would have looked at, but that do not answer `:sys`
  defp silent_findings([]), do: []

  defp silent_findings([{pid, mod} | _] = silent) do
    [
      Analyzer.finding(
        :warn,
        mod,
        :state_not_read,
        "#{length(silent)} process(es) running code under allowed_prefixes do not answer :sys " <>
          "(a Task, an Agent started with a fun, a spawned loop; one is #{inspect(pid)}, " <>
          "#{inspect(mod)}): their state is not read and they are not suspended. One that holds " <>
          "a struct this deploy changes keeps the old shape"
      )
      |> Map.put(:processes, length(silent))
    ]
  end

  defp limit_findings(nil), do: []

  defp limit_findings({count, max}) do
    [
      Analyzer.finding(
        :block,
        nil,
        :struct_scan_limit,
        "a struct changes, and #{count} processes would have their state read to find its holders, " <>
          "more than struct_scan: [max_processes: #{max}]. Narrow the candidates with " <>
          "struct_scan: [only: [...]], raise max_processes, or ship the struct change with a restart"
      )
    ]
  end

  defp sampled_findings({read, total}) when read < total do
    [
      Analyzer.finding(
        :info,
        nil,
        :closure_scan_sampled,
        "closures were looked for in #{read} of the #{total} processes this deploy touches (struct_scan: [max_processes: #{read}])"
      )
    ]
  end

  defp sampled_findings(_sampled), do: []

  defp closure_finding(severity, mod, defined_in, path, pid, count) do
    name =
      case Process.info(pid, :registered_name) do
        {:registered_name, name} when is_atom(name) and name != [] -> inspect(name)
        _ -> inspect(pid)
      end

    who =
      if count == 1,
        do: "process #{name} (#{inspect(mod)})",
        else: "#{count} processes of #{inspect(mod)} (one is #{name})"

    Analyzer.finding(
      severity,
      mod,
      :closure_in_state,
      "#{who} keeps a closure defined in #{inspect(defined_in)} at #{path}. It runs code this deploy " <>
        "displaces: after the next deploy of #{inspect(defined_in)} (or this one, if the closure " <>
        "was made before an earlier deploy of it) calling it raises :badfun. Keep &Mod.fun/n or {M, F, A} instead"
    )
    |> Map.merge(%{process: name, processes: count, path: path, closure_module: defined_in})
  end

  # -- deploy ---------------------------------------------------------------

  defp do_deploy(bundle, st, opts, t0) do
    plan =
      build_plan(
        bundle,
        st,
        Keyword.get(opts, :restart_apps, []),
        Keyword.get(opts, :boot, false),
        Keyword.get(opts, :accept_major, [])
      )

    blockers = Analyzer.blocking(plan.findings)

    cond do
      plan.changed == [] and plan.removed == [] ->
        {:ok, report(plan, 0, %{}, t0, false), st}

      blockers != [] and not Keyword.get(opts, :force, false) ->
        {:error, {:blocked, blockers}}

      true ->
        deploy_changes(bundle, plan, st, opts, t0)
    end
  end

  defp deploy_changes(bundle, plan, st, opts, t0) do
    mods = plan.changed ++ plan.removed

    previous = snapshot(mods, st)

    with :ok <- before_deploy_hook(plan, opts),
         :ok <- preflight_purge(mods),
         # tables are checked on a copy, by the new code loaded under another name, before
         # the new code is loaded for real (see precheck_tables/2)
         :ok <- precheck_tables(bundle, plan),
         # applications that must restart are stopped first, so that no process
         # of theirs still runs the code about to be replaced
         {:ok, stashes} <- stash_apps(plan.restart),
         pids = affected(plan.changed),
         sups = snapshot_supervisors(pids),
         {:ok, suspended} <- suspend_or_recover(pids, stashes, opts) do
      result =
        while_suspended(suspended, previous, fn ->
          check_and_apply(bundle, plan, previous, pids, st, opts, t0)
        end)

      # Supervisors must be running again before children can be started or
      # stopped under them, so this happens after resume.
      result
      |> finish_apps(stashes, previous, st)
      |> after_deploy(sups)
    end
  end

  # Runs `fun` (the switch) while the processes are suspended, and resumes them whatever
  # happens: a crash puts the old code back (`crashed_deploy/2`).
  defp while_suspended(suspended, previous, fun) do
    fun.()
  rescue
    e -> crashed_deploy(Exception.format(:error, e, __STACKTRACE__), previous)
  catch
    kind, reason -> crashed_deploy(inspect({kind, reason}), previous)
  after
    resume(suspended)
  end

  # the suspended processes' states are checked the same way, still on the old code
  defp check_and_apply(bundle, plan, previous, pids, st, opts, t0) do
    with :ok <- precheck_states(bundle, plan, previous, pids),
         do: apply_up(bundle, plan, previous, pids, st, opts, t0)
  end

  defp after_deploy({:ok, report, st2}, sups) do
    report = Map.put(report, :supervision, reconcile_supervisors(sups))
    Hook.notify(:after_deploy, report)
    {:ok, report, st2}
  end

  defp after_deploy(error, _sups), do: error

  defp apply_up(bundle, plan, previous, pids, st, opts, t0) do
    new_bins =
      plan.changed
      |> Map.new(&{&1, bundle.modules[&1].binary})
      |> Map.merge(Map.new(plan.removed, &{&1, nil}))

    vsns = Map.new(plan.changed, fn m -> {m, {vsn_of(previous[m]), vsn_of(new_bins[m])}} end)
    from = loaded_md5s(plan.changed ++ plan.removed)
    struct_old = struct_defaults(plan.changed)

    with :ok <- swap_code(new_bins),
         {:ok, tables} <- migrate_tables(plan.changed, previous) do
      struct_new = struct_defaults(Map.keys(struct_old))

      up =
        for {m, new} <- struct_new,
            Map.keys(new) != Map.keys(struct_old[m]),
            into: %{},
            do: {m, new}

      down = Map.new(up, fn {m, _} -> {m, struct_old[m]} end)

      switch = %{
        bundle: bundle,
        plan: plan,
        previous: previous,
        pids: pids,
        new_bins: new_bins,
        vsns: vsns,
        from: from,
        down: down,
        tables: tables
      }

      case migrate_up(pids, vsns, up) do
        {:ok, migrated} ->
          commit_deploy(switch, migrated, st, opts, t0)

        {:error, failed, reason, done, partial} ->
          revert_migration(switch, {failed, reason}, done, partial)
      end
    end
  end

  # Every process migrated: the deploy is recorded (stack entry, store, tracked modules).
  defp commit_deploy(switch, migrated, st, opts, t0) do
    %{bundle: bundle, plan: plan, previous: previous, pids: pids, new_bins: new_bins} = switch
    lingering = purge_report(plan.changed ++ plan.removed)

    entry = %{
      version: bundle.version,
      previous_version: st.version,
      mods: plan.changed ++ plan.removed,
      changed: plan.changed,
      seq: opts[:seq],
      # signed: what this release depends on, and its deadman policy (nil: none)
      requires: Keyword.get(opts, :requires, []),
      auto_rollback: opts[:auto_rollback],
      rollout: opts[:rollout],
      # when it was applied on THIS node: monotonic for the deadman's clock, wall for people
      applied_at: System.monotonic_time(:millisecond),
      applied_at_wall: System.os_time(:millisecond),
      owners_before: st.owners,
      versions_before: st.versions,
      restart: plan.restart,
      previous: previous,
      vsns: switch.vsns,
      down: switch.down,
      tables: Hotcode.Table.describe(switch.tables)
    }

    stored = persist(bundle, switch.from, opts)
    entry = Map.put(entry, :stored, stored)
    loaded = for {m, b} <- new_bins, b != nil, into: %{}, do: {m, b}

    st = %{
      st
      | current: st.current |> Map.merge(loaded) |> Map.drop(plan.removed),
        owners:
          st.owners
          |> Map.merge(Map.take(bundle.apps, plan.changed))
          |> Map.drop(plan.removed),
        versions: Map.merge(st.versions, bundle.versions),
        stack: [entry | st.stack],
        version: bundle.version
    }

    publish_modules(st)

    Logger.info(
      "hotcode: deployed #{bundle.version}: #{length(plan.changed)} changed, #{length(plan.removed)} removed, #{migrated}/#{length(pids)} processes migrated"
    )

    {:ok, report(plan, migrated, lingering, t0, stored != nil), st}
  end

  # A process could not be migrated, with the new code loaded.
  defp revert_migration(switch, failure, done, partial) do
    # the tables go back to the shape the old code reads
    Hotcode.Table.revert(switch.tables)

    if preflight_purge(Map.keys(restorable(switch.previous))) == :ok,
      do: restore_old_code(switch, failure, done, partial),
      else: recycle_unmigrated(switch, failure, done)
  end

  defp restore_old_code(switch, {failed, reason}, done, partial) do
    killed = migrate_down(done, switch.vsns, switch.down)
    killed = killed ++ revert_structs(partial, switch.down)
    restored = swap_code(restorable(switch.previous))
    if restored == :ok, do: supervisors_down(done, switch.vsns)

    {:error,
     {:migration_failed,
      %{
        failed: failed,
        reason: reason,
        message: describe_failure(failed, reason),
        reverted: length(done) - length(killed),
        killed: killed,
        code_restored: restored == :ok,
        loaded: true
      }}}
  end

  # The old code cannot be put back (a process still runs a displaced
  # version). Processes not migrated yet hold old-shape state under new code
  # and would crash on their next message, so recycle exactly those; the
  # rest keep the new code consistently.
  defp recycle_unmigrated(switch, {failed, reason}, done) do
    done_pids = MapSet.new(done, &elem(&1, 0))
    stale = for {pid, _, _} <- switch.pids, not MapSet.member?(done_pids, pid), do: pid
    Enum.each(stale, &Process.exit(&1, :kill))

    {:error,
     {:migration_failed,
      %{
        failed: failed,
        reason: reason,
        message: describe_failure(failed, reason),
        reverted: 0,
        killed: stale,
        code_restored: false,
        loaded: true
      }}}
  end

  # The hooks are the operator's: at boot (re-applying stored patches) the application they talk
  # to has not started, so they are not asked.
  defp before_deploy_hook(plan, opts) do
    if Keyword.get(opts, :boot, false), do: :ok, else: Hook.before_deploy(plan)
  end

  # Rows of versioned tables (`Hotcode.Table`) are rewritten for the new code. A table that
  # cannot be migrated aborts the deploy with the old code put back.
  defp migrate_tables(changed, previous) do
    case Hotcode.Table.migrate_changed(changed) do
      {:ok, tables} ->
        {:ok, tables}

      {:error, name, reason, done} ->
        Hotcode.Table.revert(done)
        restored = swap_code(restorable(previous))
        if restored != :ok, do: node_unsafe(:table_migration_without_restore, %{table: name})

        {:error,
         {:table_migration_failed,
          %{
            table: name,
            reason: reason,
            message: Hotcode.Table.describe_failure(name, reason),
            code_restored: restored == :ok,
            loaded: true
          }}}
    end
  end

  # -- checks before loading (Hotcode.Shadow) ----------------------------------------------

  # A release the node refuses must not have been live, not even for the moment between loading
  # it and finding out. Everything that can be checked on a COPY is checked here, by the new
  # modules loaded under other names (`Hotcode.Shadow`), while every process still runs the old
  # code. The real migration after loading runs the same checks again and keeps its undo, for
  # what only the loaded code can show.

  # Every registered table of a changed module: the whole upgrade chain on a copy of its rows,
  # and a sample back down the downgrade chain.
  defp precheck_tables(bundle, plan) do
    mods =
      for {_name, mod, _vsn, _tid} <- Hotcode.Table.Keeper.all(), mod in plan.changed, do: mod

    Hotcode.Shadow.with_shadows(bundle, mods, fn shadows ->
      case Hotcode.Table.check_changed(plan.changed, shadows) do
        :ok ->
          :ok

        {:error, name, reason} ->
          {:error,
           {:table_migration_failed,
            %{
              table: name,
              reason: reason,
              message: Hotcode.Table.describe_failure(name, reason),
              code_restored: true,
              loaded: false
            }}}
      end
    end)
  end

  # Every suspended `Hotcode.Versioned` process (its callback module, or the user module of a
  # host): its structs reshaped as the new code will reshape them, then the upgrade chain and the
  # downgrade chain, all on a copy of its state. The processes are suspended, so the state
  # checked is the state that will be migrated.
  defp precheck_states(bundle, plan, previous, pids) do
    candidates =
      for {pid, mod, kind} <- pids,
          kind in [:callback, :hosted],
          mod in plan.changed,
          versioned_binary?(bundle.modules[mod].binary),
          do: {pid, mod, kind}

    if candidates == [],
      do: :ok,
      else: precheck_candidates(bundle, plan, previous, candidates)
  end

  defp precheck_candidates(bundle, plan, previous, candidates) do
    structs = for m <- plan.changed, exports_struct?(bundle.modules[m].binary), do: m
    owners = candidates |> Enum.map(&elem(&1, 1)) |> Enum.uniq()

    Hotcode.Shadow.with_shadows(bundle, owners ++ structs, fn shadows ->
      up = shadow_struct_targets(structs, shadows)
      vsns = Map.new(owners, &{&1, {vsn_of(previous[&1]), vsn_of(bundle.modules[&1].binary)}})

      Enum.reduce_while(candidates, :ok, &precheck_candidate(&1, &2, shadows, vsns, up))
    end)
  end

  defp precheck_candidate({pid, mod, kind}, :ok, shadows, vsns, up) do
    case precheck_state(pid, mod, kind, shadows[mod], vsns[mod], up) do
      :ok ->
        {:cont, :ok}

      {:error, reason} ->
        {:halt,
         {:error,
          {:migration_failed,
           %{
             failed: {pid, mod},
             reason: reason,
             message: describe_failure({pid, mod}, reason),
             reverted: 0,
             killed: [],
             code_restored: true,
             loaded: false
           }}}}
    end
  end

  # no shadow (an @on_load module, say): the check after loading covers it
  defp precheck_state(_pid, _mod, _kind, nil, _vsns, _up), do: :ok

  defp precheck_state(pid, mod, kind, shadow, {old, new}, up) do
    task = Task.async(fn -> check_state_copy(pid, mod, kind, shadow, {old, new}, up) end)

    case Task.yield(task, 5_000) || Task.shutdown(task, :brutal_kill) do
      {:ok, {:error, reason}} ->
        shadow_refusal(Hotcode.Shadow.from_shadow(reason, shadow), shadow)

      # passed, or the check itself timed out: the migration after loading decides
      _ ->
        :ok
    end
  end

  defp check_state_copy(pid, mod, kind, shadow, {old, new}, up) do
    case rollback_state(pid, mod, kind) do
      {:ok, state} -> check_copy(state, shadow, old, new, up)
      :unknown -> :ok
    end
  catch
    :exit, {:noproc, _} -> :ok
    # a state that cannot be read now, or a check that crashed: the migration decides
    _, _ -> :ok
  end

  defp shadow_refusal(reason, shadow) do
    if shadow.raises_trusted or not raised?(reason), do: {:error, reason}, else: :ok
  end

  # What the loaded code will do to the state: structs first, then `code_change`, which for a
  # `Hotcode.Versioned` module is the upgrade chain; then the downgrade chain a rollback runs.
  defp check_copy(state, shadow, old, new, up) do
    state = state |> StructMigrator.migrate(up) |> Hotcode.Shadow.to_shadow(shadow)

    with {:ok, migrated} <- Hotcode.Versioned.code_change(shadow.mod, new, old, state, []) do
      check_copy_down(shadow, old, new, migrated)
    end
  end

  defp check_copy_down(shadow, old, new, migrated)
       when is_integer(old) and is_integer(new) and old < new do
    case Hotcode.Versioned.code_change(shadow.mod, new, {:down, old}, migrated, []) do
      {:ok, _} -> :ok
      {:error, reason} -> {:error, {:cannot_roll_back, reason}}
    end
  end

  defp check_copy_down(_shadow, _old, _new, _migrated), do: :ok

  defp raised?({:step_failed, _, _, _}), do: true
  defp raised?({:cannot_roll_back, reason}), do: raised?(reason)
  defp raised?(_), do: false

  # the new defaults of every struct whose fields change, from the shadows
  defp shadow_struct_targets(structs, shadows) do
    for m <- structs,
        :code.is_loaded(m) != false,
        function_exported?(m, :__struct__, 0),
        %{} = shadow <- [shadows[m]],
        new = Hotcode.Shadow.from_shadow(shadow.mod.__struct__(), shadow),
        Map.keys(new) != Map.keys(m.__struct__()),
        into: %{},
        do: {m, new}
  end

  defp versioned_binary?(bin) do
    case :beam_lib.chunks(bin, [:attributes]) do
      {:ok, {_, [attributes: attrs]}} ->
        Hotcode.Versioned in (attrs |> Keyword.get_values(:behaviour) |> List.flatten())

      _ ->
        false
    end
  end

  defp exports_struct?(bin) do
    case :beam_lib.chunks(bin, [:exports]) do
      {:ok, {_, [exports: exports]}} -> {:__struct__, 0} in exports
      _ -> false
    end
  end

  defp do_rollback(entry, opts) do
    with :ok <- rollback_possible(entry),
         # find out BEFORE touching any state whether the old code can be put back
         :ok <- preflight_purge(Map.keys(entry.previous)),
         {:ok, stashes} <- stash_apps(entry.restart),
         pids = affected(entry.changed),
         sups = snapshot_supervisors(pids),
         {:ok, suspended} <- suspend_or_recover(pids, stashes, opts) do
      result = rollback_suspended(entry, pids, suspended)

      # restarted applications come back on the old code with their state reshaped back
      # reshaped back only if the old code really is loaded again
      targets = if match?({:ok, _}, result), do: entry.down, else: %{}

      app_report =
        Enum.map(stashes, &app_restart_report(&1, AppSwap.start_and_restore(&1, targets)))

      rollback_report(result, sups, app_report)
    end
  end

  # Runs while the processes are suspended, and resumes them whatever happens.
  defp rollback_suspended(entry, pids, suspended) do
    tables = Map.get(entry, :tables, [])

    # the rows are reshaped by the NEW module, which is still the one loaded
    case Hotcode.Table.downgrade(tables) do
      :ok -> rollback_processes_and_code(entry, pids, tables)
      {:error, name, reason} -> {:error, {:table_downgrade_failed, name, reason}}
    end
  after
    resume(suspended)
  end

  defp rollback_processes_and_code(entry, pids, tables) do
    killed = migrate_down(pids, entry.vsns, entry.down)

    case swap_code(entry.previous) do
      :ok ->
        supervisors_down(pids, entry.vsns)
        {:ok, %{rolled_back: entry.version, to: entry.previous_version, killed: killed}}

      {:error, _} = error ->
        # lost a race: the new code stays, so the state must match it again
        Hotcode.Table.upgrade(tables)
        migrate_up(pids, entry.vsns, new_struct_targets(%{stack: [entry]}))
        error
    end
  end

  defp rollback_report({:ok, report}, sups, app_report) do
    {:ok,
     report
     |> Map.put(:supervision, reconcile_supervisors(sups))
     |> Map.put(:app_restart, app_report)}
  end

  defp rollback_report(error, _sups, _app_report), do: error

  # what an application restart reports, per application
  defp app_restart_report(stash, result) do
    case result do
      {:ok, rep} -> rep
      {:error, reason} -> %{app: stash.app, error: reason}
    end
  end

  # -- application restarts (Hotcode.AppSwap) ---------------------------------

  defp stash_apps(apps) do
    case Enum.reduce_while(apps, {:ok, []}, &stash_app/2) do
      {:ok, stashes} -> {:ok, Enum.reverse(stashes)}
      error -> error
    end
  end

  defp stash_app(app, {:ok, done}) do
    case AppSwap.stash_and_stop(app) do
      {:ok, stash} ->
        {:cont, {:ok, [stash | done]}}

      {:error, reason} ->
        # undo the apps already stopped, on the code that is still loaded
        for stash <- done, do: AppSwap.start_and_restore(stash, %{})
        {:halt, {:error, {:app_restart_refused, app, reason}}}
    end
  end

  defp suspend_or_recover(pids, stashes, opts) do
    case suspend(pids, opts) do
      {:ok, _} = ok ->
        ok

      error ->
        for stash <- stashes, do: AppSwap.start_and_restore(stash, %{})
        error
    end
  end

  # After the code is final (new on success, old on failure) bring the applications
  # back up on it. If the NEW code cannot start an application, the deploy is undone:
  # old code back, application started on it, state restored, nothing committed.
  defp finish_apps(result, [], _previous, _st), do: result

  defp finish_apps({:ok, report, st2}, stashes, previous, st) do
    _ = {previous, st}
    entry = hd(st2.stack)

    # Phase 1: start EVERY application on the new code, restoring nothing yet. If one
    # fails, the ones that did start are stopped again and nothing has been consumed
    # from the holder, so the undo below can still give everybody their state back.
    case start_all(stashes) do
      {:ok, _} ->
        targets = new_struct_targets(st2)

        reports =
          for stash <- stashes,
              do: app_restart_report(stash, AppSwap.restore_stash(stash, targets))

        {:ok, Map.put(report, :app_restart, reports), st2}

      {:error, app, reason, started} ->
        undo_failed_start(entry, stashes, {app, reason}, started, report.persisted)
    end
  end

  defp finish_apps(error, stashes, _previous, _st) do
    for stash <- stashes, do: AppSwap.start_and_restore(stash, %{})
    error
  end

  # An application did not start on the new code: the committed deploy is undone.
  defp undo_failed_start(entry, stashes, {app, reason}, started, persisted) do
    Logger.error(
      "hotcode: #{app} did not start on the new code (#{inspect(reason)}); undoing the deploy"
    )

    Enum.each(started, &Application.stop(&1.app))

    # not when this patch was never stored (a replay at boot, a full disk): the last file on disk is
    # another release's
    if persisted, do: Store.drop(entry[:stored], entry.seq)

    case undo_deploy(entry, stashes) do
      :ok ->
        {:error, {:app_restart_failed, app, reason}}

      {:error, why} ->
        node_unsafe(:undo_incomplete, %{app: app, why: why})
        {:error, {:app_restart_failed, app, reason, :undo_incomplete, why}}
    end
  end

  defp start_all(stashes) do
    Enum.reduce_while(stashes, {:ok, []}, fn stash, {:ok, started} ->
      case AppSwap.start(stash) do
        :ok -> {:cont, {:ok, [stash | started]}}
        {:error, reason} -> {:halt, {:error, stash.app, reason, started}}
      end
    end)
  end

  # The node may be in a state nobody can describe (code and state out of step, an
  # application down). Refuse every further deploy until an operator has looked.
  defp node_unsafe(reason, meta) do
    Guard.lock()
    Audit.record(:node_locked, Map.put(meta, :reason, reason))
    Logger.error("hotcode: node LOCKED (#{reason}); inspect it, then Hotcode.unlock()")
  end

  # An exception after the code was (maybe) swapped. The loader survives it, but the
  # node must not be left half-deployed: try to put the old code back, and if even that
  # cannot be confirmed, lock the node.
  defp crashed_deploy(description, previous) do
    Logger.error("hotcode: deploy crashed after starting: #{description}")
    restored = swap_code(restorable(previous))
    Audit.record(:deploy_crashed, %{code_restored: restored == :ok})
    if restored != :ok, do: node_unsafe(:crash_without_restore, %{})
    {:error, {:crashed, %{code_restored: restored == :ok}}}
  end

  # Puts back what a committed deploy changed, completely: processes outside the
  # restarted apps go back through `code_change`/struct downgrade, the old code is
  # reloaded, and the applications start again on it. Every result is checked.
  defp undo_deploy(entry, stashes) do
    pids = affected(entry.changed)

    code =
      case suspend(pids, []) do
        {:ok, suspended} -> undo_suspended(entry, pids, suspended)
        error -> error
      end

    apps =
      for stash <- stashes,
          {:error, reason} <- [AppSwap.start_and_restore(stash, %{})],
          do: {stash.app, reason}

    if code == :ok and apps == [], do: :ok, else: {:error, %{code: code, apps_down: apps}}
  end

  defp undo_suspended(entry, pids, suspended) do
    _ = Hotcode.Table.downgrade(Map.get(entry, :tables, []))
    migrate_down(pids, entry.vsns, entry.down)

    with :ok <- swap_code(restorable(entry.previous)),
         do: supervisors_down(pids, entry.vsns)
  after
    resume(suspended)
  end

  # defaults of the structs that changed shape in the deploy just committed
  defp new_struct_targets(%{stack: [%{down: down} | _]}) do
    for {m, _} <- down, :code.is_loaded(m) != false, into: %{}, do: {m, m.__struct__()}
  end

  defp new_struct_targets(_), do: %{}

  defp snapshot_supervisors(pids),
    do: for({pid, _mod, :supervisor} <- pids, into: %{}, do: {pid, Supervision.snapshot(pid)})

  defp reconcile_supervisors(sups) do
    for {pid, before} <- sups, Process.alive?(pid), into: %{} do
      try do
        {pid, Supervision.reconcile(pid, before)}
      catch
        kind, reason -> {pid, %{applied: false, errors: [{:reconcile_crashed, {kind, reason}}]}}
      end
    end
  end

  # -- steps ----------------------------------------------------------------

  defp changed?(mod, md5) do
    case :code.is_loaded(mod) do
      false -> true
      _ -> Base.encode16(mod.module_info(:md5)) != md5
    end
  end

  defp struct_defaults(mods) do
    for m <- mods,
        :code.is_loaded(m) != false,
        function_exported?(m, :__struct__, 0),
        into: %{},
        do: {m, m.__struct__()}
  end

  # What each touched module is right now, so it can be put back:
  #   binary       exactly what is loaded (tracked from earlier deploys, or a
  #                disk copy whose MD5 matches the loaded module)
  #   nil          the module is new (rollback unloads it)
  #   :unavailable loaded, but we cannot prove we hold its binary. The BEAM keeps
  #                no copy, and the beam on disk may be a newer build than the one
  #                running, so rolling back to it would be wrong.
  defp snapshot(mods, st) do
    Map.new(mods, fn mod ->
      cond do
        :code.is_loaded(mod) == false ->
          {mod, nil}

        bin = st.current[mod] ->
          {mod, bin}

        true ->
          {mod, verified_disk_binary(mod) || :unavailable}
      end
    end)
  end

  defp verified_disk_binary(mod) do
    bin =
      case :code.get_object_code(mod) do
        {^mod, bin, _} -> bin
        :error -> beam_file(mod)
      end

    with true <- is_binary(bin),
         {:ok, {_, md5}} <- :beam_lib.md5(bin),
         true <- md5 == mod.module_info(:md5) do
      bin
    else
      _ -> nil
    end
  end

  # The path is the code server's own (`:code.which/1` of a module already loaded), never
  # anything a caller or a bundle supplies; the binary read is only used if its MD5 matches
  # the loaded module.
  # sobelow_skip ["Traversal.FileModule"]
  defp beam_file(mod) do
    with path when is_list(path) <- :code.which(mod),
         {:ok, bin} <- File.read(path),
         do: bin,
         else: (_ -> nil)
  end

  # What a real deploy would still refuse after the signatures and the analysis: the operator's
  # `before_deploy` veto, and old code that processes still run (`:lingering_old_code`). A deploy
  # that changes nothing consults neither.
  # what a preflight checks once the envelope is verified: everything a deploy would refuse
  defp preflight_checks(bundle, ctx, st) do
    with {:ok, plan} <- plan_checks(bundle, ctx, st),
         :ok <- check_not_blocked(plan, ctx.force),
         :ok <- check_hooks_and_purge(plan),
         do: {:ok, plan}
  end

  # A plan needs one signature, not the threshold. Analyzing it reads the beams with `:beam_lib`,
  # which creates every atom of their atom tables, and atoms are never freed: below the threshold
  # a plan may create at most `plan_new_atoms: [per_plan:]` new atoms (default 20_000), and all
  # such plans together at most `[per_boot:]` (default 100_000) until the node restarts. The
  # count is read from the atom tables without creating any (`Hotcode.Trust.new_atoms/1`); over
  # either limit the plan is refused, `{:too_many_atoms, count, limit}`, which counts toward the
  # failure lockout. Atoms that already exist cost nothing, so planning the same patch again is
  # free.
  defp plan_atom_gate(bundle, ctx) do
    if length(ctx.signers) >= Trust.threshold(),
      do: :ok,
      else: below_threshold_atoms(bundle)
  end

  @plan_atoms_per_plan 20_000
  @plan_atoms_per_boot 100_000

  defp below_threshold_atoms(bundle) do
    cfg = Application.get_env(:hotcode, :plan_new_atoms, [])
    per_plan = Keyword.get(cfg, :per_plan, @plan_atoms_per_plan)
    per_boot = Keyword.get(cfg, :per_boot, @plan_atoms_per_boot)
    used = :persistent_term.get({__MODULE__, :plan_atoms}, 0)

    with {:ok, new} <- Trust.new_atoms(bundle),
         :ok <- within(new, per_plan),
         :ok <- within(used + new, per_boot) do
      # an integer: putting it again does not make the VM copy anything
      :persistent_term.put({__MODULE__, :plan_atoms}, used + new)
    end
  end

  defp within(count, limit) when count <= limit, do: :ok
  defp within(count, limit), do: {:error, {:too_many_atoms, count, limit}}

  defp plan_checks(bundle, ctx, st) do
    with :ok <- check_base(ctx.statement, bundle),
         :ok <- check_requires(ctx.requires, st),
         :ok <- NewApps.check(bundle) do
      {pending, rest} = NewApps.split(bundle)
      plan = build_plan(rest, st, apps(ctx.restart_apps), false, ctx.accept_major)

      {:ok,
       Map.merge(plan, %{
         new_apps: Enum.map(pending, &elem(&1, 0)),
         remove_apps: ctx.remove_apps |> Map.keys() |> Enum.sort()
       })}
    end
  end

  defp check_hooks_and_purge(%{changed: [], removed: []}), do: :ok

  defp check_hooks_and_purge(plan) do
    with :ok <- Hook.before_deploy(plan), do: preflight_purge(plan.changed ++ plan.removed)
  end

  # soft_purge drops the old-code slot only if no process still runs it. A process
  # that merely holds stale references (garbage, an old closure it already dropped)
  # releases them on GC, so collect those once before giving up.
  defp preflight_purge(mods) do
    case lingering(mods) do
      l when map_size(l) == 0 ->
        :ok

      l ->
        l |> Map.values() |> List.flatten() |> Enum.each(&:erlang.garbage_collect/1)
        purge_after_gc(mods)
    end
  end

  defp purge_after_gc(mods) do
    case lingering(mods) do
      l when map_size(l) == 0 -> :ok
      l -> {:error, {:lingering_old_code, l}}
    end
  end

  defp lingering(mods),
    do: for(mod <- mods, not :code.soft_purge(mod), into: %{}, do: {mod, pids_on_old_code(mod)})

  # What still RUNS the displaced code, without purging it: the old version stays loaded until
  # the next deploy (whose preflight purges it), so a fun made by it works for one more deploy.
  defp purge_report(mods) do
    for mod <- mods,
        :erlang.check_old_code(mod),
        pids = pids_on_old_code(mod),
        pids != [],
        into: %{},
        do: {mod, pids}
  end

  # Processes whose state must follow the code: callback module changed, or a
  # configured "carrier" (code outside allowed_prefixes, e.g. Bandit.DelegatingHandler)
  # that keeps user structs in its state. Plain spawn/Task processes are invisible here; they only show up as
  # "lingering" when they hold old code.
  defp affected(changed), do: scan(changed, %{closures: nil, limit?: false}).pids

  # The processes a deploy of `changed` touches (`pids`), and what reading their states found.
  # `opts.closures`: the modules whose closures to look for in the states (nil: do not look);
  # `opts.limit?`: whether `struct_scan: [max_processes: n]` applies (the plan; a deploy that
  # got past the plan, or was forced, scans whatever it has to).
  defp scan(changed, opts) do
    cfg = struct_scan_config()
    set = MapSet.new(changed)
    carriers = MapSet.new(Application.get_env(:hotcode, :carriers, []))

    candidates =
      for pid <- Process.list(),
          pid != self(),
          {:dictionary, dict} <- [Process.info(pid, :dictionary)],
          # Hotcode's own HTTP endpoint is a Bandit server too. The process serving the
          # request that triggered this very deploy is blocked waiting for us; suspending it
          # would deadlock, and it is never application state anyway.
          not hotcode_own?(dict),
          {mod, role} <- [callback_module(dict[:"$initial_call"])],
          do: {pid, mod, role}

    chosen =
      for {pid, mod, role} <- candidates,
          kind = kind(mod, role, set, carriers),
          do: {pid, mod, kind}

    # a behaviour hosted by a library (config :hotcode, :hosts): its user module is only
    # visible in the host's state, see Hotcode.Hosted
    chosen = Hotcode.Hosted.merge(chosen, changed, &hotcode_own?/1)

    {holders, holder_hits, limit, silent} = struct_holders(changed, chosen, opts, cfg)
    {chosen_hits, sampled} = sample_closures(chosen, opts.closures, cfg)

    %{
      pids: Enum.sort(chosen ++ holders),
      closures: chosen_hits ++ holder_hits,
      limit: limit,
      sampled: sampled,
      silent: silent
    }
  end

  # the default of `struct_scan: [max_processes: n]` (documented in the operations guide)
  @default_max_processes 50_000

  # config :hotcode, struct_scan: [concurrency: 16, suspend_concurrency: 1, timeout_ms: 300,
  #                               max_processes: n, only: [...]]
  defp struct_scan_config do
    cfg = Application.get_env(:hotcode, :struct_scan, [])

    only =
      case Keyword.get(cfg, :only) do
        nil -> nil
        list -> Enum.map(list, &prefix_name/1)
      end

    %{
      concurrency: Keyword.get(cfg, :concurrency, 16),
      suspend_concurrency: Keyword.get(cfg, :suspend_concurrency, 1),
      timeout: Keyword.get(cfg, :timeout_ms, 300),
      max: Keyword.get(cfg, :max_processes, @default_max_processes),
      only: only
    }
  end

  defp prefix_name(mod) when is_atom(mod), do: inspect(mod)
  defp prefix_name(prefix) when is_binary(prefix), do: prefix

  # Reads `items` ({pid, mod}) states with bounded concurrency and calls `fun.(item, state)`
  # (`state` is `:busy` when the process did not answer in time, `:gone` when it is dead).
  # Returns [{item, result}].
  defp read_states(items, cfg, fun) do
    items
    |> Task.async_stream(
      fn {pid, _mod} = item ->
        state =
          try do
            :sys.get_state(pid, cfg.timeout)
          catch
            :exit, {:timeout, _} -> :busy
            _, _ -> :gone
          end

        {item, fun.(item, state)}
      end,
      max_concurrency: cfg.concurrency,
      timeout: cfg.timeout + 700,
      on_timeout: :kill_task,
      zip_input_on_exit: true
    )
    |> Enum.map(fn
      {:ok, result} -> result
      # the read itself ran out of time
      {:exit, {item, :timeout}} -> {item, fun.(item, :busy)}
      {:exit, {item, _}} -> {item, fun.(item, :gone)}
    end)
  end

  defp closures_in(_state, nil), do: []
  defp closures_in(state, _mods) when state in [:busy, :gone], do: []

  defp closures_in(state, mods) do
    {hits, _complete} = Hotcode.Closures.find(state, mods)
    hits
  end

  # The processes chosen by their callback module (and hosts, carriers) are suspended by the
  # deploy anyway; before that, the plan reads their states once to look for closures. At most
  # `max_processes` of them are read: the rest is reported as not looked at.
  defp sample_closures(_chosen, nil, _cfg), do: {[], nil}
  defp sample_closures([], _mods, _cfg), do: {[], nil}

  defp sample_closures(chosen, mods, cfg) do
    sample = if cfg.max == :infinity, do: chosen, else: Enum.take(chosen, cfg.max)
    items = for {pid, mod, _kind} <- sample, do: {pid, mod}

    hits =
      for {{pid, mod}, hits} <-
            read_states(items, cfg, fn _, state -> closures_in(state, mods) end),
          hits != [],
          do: {pid, mod, hits}

    {hits, {length(sample), length(chosen)}}
  end

  # A struct is changing (possibly one that belongs to a dependency). A process running the
  # operator's own code (`allowed_prefixes`) may hold one in its state although its module is
  # not part of the patch: it must be reached too, or it would keep the old shape. They are
  # found by LOOKING at their state (a plain `:sys.get_state`, nothing is suspended), so
  # processes that do not hold the struct are never touched. Suspending all of them blindly
  # could deadlock two processes that call each other.
  #
  # Any `proc_lib` process whose initial call is in the operator's code qualifies, not only
  # `{Mod, :init, 1}`: a LiveView, for one, runs inside `Phoenix.LiveView.Channel` but reports
  # `{MyAppWeb.PageLive, :mount, 3}`, and a channel runs inside `Phoenix.Channel.Server` but
  # reports `{MyAppWeb.RoomChannel, :join, 3}`.
  #
  # Such a process whose initial call is in a CHANGED module is reached too, struct or not: it
  # runs that module's code, so it must be suspended across the switch, or a request it is
  # handling at that moment runs half on the old code and half on the new.
  #
  # Only a process that speaks the `:sys` protocol (a gen_server, gen_statem or gen_event loop:
  # what a LiveView or a channel runs in) is read or suspended. A `Task`, an `Agent` started
  # through a fun or a plain spawned loop under `allowed_prefixes` also carries an
  # `$initial_call` in the operator's code, but a `:sys` request would wait for a reply that never
  # comes, and the deploy would then wait for it and fail. Such a process is not sent anything:
  # the plan names it in a `:state_not_read` warning (see `sys_speaker/1`).
  #
  # `struct_scan: [only: [...]]` narrows the processes looked at for a changed struct to those
  # whose initial-call module matches (modules or prefixes, as in `allowed_prefixes`), before
  # any state is read. `max_processes` refuses, in the plan, a scan that would read more states.
  #
  # Returns `{holders, closure_hits, limit, silent}`; the same read serves the closure check.
  defp struct_holders(changed, chosen, opts, cfg) do
    structs = Enum.filter(changed, &function_exported?(&1, :__struct__, 0))
    changed_set = MapSet.new(changed)
    prefixes = Application.get_env(:hotcode, :allowed_prefixes, [])
    taken = MapSet.new(chosen, &elem(&1, 0))
    found = holder_candidates(prefixes, taken, {structs, changed_set}, cfg)
    {silent, candidates} = Enum.split_with(found, &(sys_speaker(elem(&1, 0)) == :no))
    count = length(candidates)

    if opts.limit? and cfg.max != :infinity and count > cfg.max do
      {[], [], {count, cfg.max}, silent}
    else
      {holders, hits} = read_holders(candidates, {structs, changed_set}, opts, cfg)
      {holders, hits, nil, silent}
    end
  end

  # Whether `pid` answers `:sys` messages: `:yes` when a frame of its stack is a gen_server,
  # gen_statem or gen_event server loop (or `:sys`'s own handling), `:no` when its whole stack is
  # visible and holds none, `:unknown` when part of it may not be visible (as many frames as the
  # default backtrace depth, 8: the rest is cut off; or a hibernating process, which has none).
  # `:unknown` is read like `:yes`: a process that does not answer in time is then
  # treated as a holder.
  defp sys_speaker(pid) do
    case Process.info(pid, :current_stacktrace) do
      {:current_stacktrace, frames} -> sys_frames(frames)
      nil -> :unknown
    end
  end

  defp sys_frames([]), do: :unknown

  defp sys_frames(frames) do
    cond do
      Enum.any?(frames, &sys_frame?/1) -> :yes
      length(frames) >= 8 -> :unknown
      true -> :no
    end
  end

  # the server side of the OTP behaviours, never the caller side (`:gen_server.call/3` runs in
  # whoever calls, a Task included)
  @server_frames %{
    gen_server: ~w(loop handle_msg try_dispatch try_handle_call try_handle_continue decode_msg
                   wake_hib handle_common_reply init_it enter_loop)a,
    gen_statem: ~w(loop loop_receive loop_hibernate loop_event loop_state_callback
                   loop_state_callback_result loop_actions loop_done loop_next_events
                   loop_timeouts loop_receive_result wakeup_from_hibernate init_it enter)a,
    gen_event: ~w(fetch_msg handle_msg server_update server_notify server_call init_it
                  enter_loop wake_hib)a,
    gen: ~w(init_it init_it2)a,
    sys: ~w(handle_system_msg do_cmd)a
  }

  defp sys_frame?({mod, fun, _arity, _location}),
    do: fun in Map.get(@server_frames, mod, [])

  defp sys_frame?(_frame), do: false

  defp holder_candidates([], _taken, _changes, _cfg), do: []

  defp holder_candidates(prefixes, taken, {structs, changed_set}, cfg) do
    allowed? = Hotcode.Trust.module_allowed_fun(prefixes)

    for pid <- Process.list(),
        pid != self(),
        pid not in taken,
        {:dictionary, dict} <- [Process.info(pid, :dictionary)],
        not hotcode_own?(dict),
        {mod, _fun, _arity} <- [dict[:"$initial_call"]],
        is_atom(mod),
        reach?(mod, structs, changed_set, cfg.only),
        allowed?.(mod),
        do: {pid, mod}
  end

  defp read_holders(candidates, {structs, changed_set}, opts, cfg) do
    results =
      read_states(candidates, cfg, fn {_pid, mod}, state ->
        {holds?(state, mod, changed_set, structs), closures_in(state, opts.closures)}
      end)

    holders = for {{pid, mod}, {true, _}} <- results, do: {pid, mod, :carrier}
    hits = for {{pid, mod}, {_, hits}} <- results, hits != [], do: {pid, mod, hits}
    {holders, hits}
  end

  # busy inside a long call: it may well hold the struct, and skipping it would
  # leave an old-shape struct under new code. Treat it as a holder: it is then
  # suspended (waiting for it, and failing the deploy if it never answers)
  defp holds?(:busy, _mod, _changed_set, _structs), do: true
  defp holds?(:gone, _mod, _changed_set, _structs), do: false

  defp holds?(state, mod, changed_set, structs),
    do: MapSet.member?(changed_set, mod) or StructMigrator.holds?(state, structs)

  # a process running a changed module is always reached; one that may only hold a changed
  # struct is reached when `struct_scan: [only: ...]` (if set) lists its initial-call module
  defp reach?(mod, structs, changed_set, only) do
    cond do
      MapSet.member?(changed_set, mod) -> true
      structs == [] -> false
      only == nil -> true
      true -> Hotcode.Trust.prefix_allowed?(mod, only)
    end
  end

  defp hotcode_own?(dict) do
    ancestors = dict[:"$ancestors"] || []
    Hotcode.Supervisor in ancestors or Process.whereis(Hotcode.Supervisor) in ancestors
  end

  # Only the two shapes OTP behaviours really produce. Agent and Task overwrite
  # $initial_call with the user's fun ({Mod, :"-init/1-fun-0-", 0}); treating those
  # as Mod's processes would call the wrong code_change on them.
  defp callback_module({:supervisor, mod, 1}), do: {mod, :supervisor}
  defp callback_module({mod, :init, 1}), do: {mod, :callback}
  defp callback_module(_), do: {nil, nil}

  defp kind(mod, role, set, carriers) do
    cond do
      mod in set -> role
      mod in carriers -> :carrier
      true -> nil
    end
  end

  defp suspend(pids, opts) do
    timeout = Keyword.get(opts, :suspend_timeout, 5_000)

    case struct_scan_config().suspend_concurrency do
      n when n > 1 -> suspend_parallel(pids, timeout, n)
      _ -> suspend_serial(pids, timeout)
    end
  end

  # `struct_scan: [suspend_concurrency: n]`: n suspensions in flight at a time. Same outcome as
  # one at a time: all suspended, or none (every process this call suspended is resumed).
  defp suspend_parallel(pids, timeout, n) do
    results =
      pids
      |> Task.async_stream(
        fn {pid, _, _} ->
          try do
            :sys.suspend(pid, timeout)
            {:ok, pid}
          catch
            :exit, {:noproc, _} -> :gone
            :exit, reason -> {:error, pid, reason}
          end
        end,
        max_concurrency: n,
        # :sys.suspend/2 has its own timeout
        timeout: :infinity
      )
      |> Enum.map(fn {:ok, result} -> result end)

    suspended = for {:ok, pid} <- results, do: pid

    case for({:error, pid, reason} <- results, do: {pid, reason}) do
      [] ->
        {:ok, Enum.reverse(suspended)}

      [{pid, reason} | _] = failed ->
        # a suspension that timed out may still land later: resume those processes too
        resume(suspended ++ Enum.map(failed, &elem(&1, 0)))
        {:error, {:suspend_failed, pid, reason}}
    end
  end

  defp suspend_serial(pids, timeout) do
    Enum.reduce_while(pids, {:ok, []}, fn {pid, _, _}, {:ok, acc} ->
      try do
        :sys.suspend(pid, timeout)
        {:cont, {:ok, [pid | acc]}}
      catch
        :exit, {:noproc, _} ->
          {:cont, {:ok, acc}}

        :exit, reason ->
          resume(acc)
          {:halt, {:error, {:suspend_failed, pid, reason}}}
      end
    end)
  end

  defp resume(pids) do
    for pid <- pids do
      try do
        :sys.resume(pid)
      catch
        :exit, _ -> :ok
      end
    end

    :ok
  end

  # All-or-nothing code switch. `nil` binary = unload (module is new/removed).
  defp swap_code(mod_bins) do
    with :ok <- preflight_purge(Map.keys(mod_bins)),
         {loads, unloads} = Enum.split_with(mod_bins, fn {_, bin} -> bin != nil end),
         :ok <- load_all(for {m, bin} <- loads, do: {m, ~c"hotcode://#{m}", bin}) do
      unload(for {m, nil} <- unloads, do: m)
    end
  end

  defp unload(mods) do
    for m <- mods do
      :code.delete(m)
      :code.soft_purge(m)
    end

    :ok
  end

  defp load_all(entries) do
    case :code.prepare_loading(entries) do
      {:ok, prepared} -> finish(prepared)
      {:error, errors} -> load_on_load_apart(entries, errors)
    end
  end

  # @on_load modules cannot join an atomic load: they are loaded one by one.
  defp load_on_load_apart(entries, errors) do
    on_load = for {m, :on_load_not_allowed} <- errors, do: m

    if on_load != [] and length(on_load) == length(errors),
      do: load_with_hooks(entries, on_load),
      else: {:error, {:load_failed, errors}}
  end

  defp load_with_hooks(entries, on_load) do
    {with_hook, rest} = Enum.split_with(entries, fn {m, _, _} -> m in on_load end)

    # NEW on_load modules (a Rustler NIF version, say) go FIRST: the atomic batch may
    # contain a facade that calls them, and it must never be live before they are.
    # Modules that REPLACE a loaded on_load module go last.
    {fresh, replacing} =
      Enum.split_with(with_hook, fn {m, _, _} -> :code.is_loaded(m) == false end)

    with :ok <- load_each(fresh),
         {:ok, prepared} <- prepare(rest),
         :ok <- finish_or_unload(prepared, fresh) do
      load_each(replacing)
    end
  end

  defp load_each(entries) do
    Enum.reduce_while(entries, :ok, fn {m, file, bin}, :ok ->
      case :code.load_binary(m, file, bin) do
        {:module, _} -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, {:load_failed, [{m, reason}]}}}
      end
    end)
  end

  defp prepare(entries) do
    case :code.prepare_loading(entries) do
      {:ok, prepared} -> {:ok, prepared}
      {:error, errors} -> {:error, {:load_failed, errors}}
    end
  end

  # if the atomic batch fails, the new modules loaded ahead of it must not be left behind
  defp finish_or_unload(prepared, fresh) do
    case finish(prepared) do
      :ok ->
        :ok

      error ->
        unload(for {m, _, _} <- fresh, do: m)
        error
    end
  end

  defp finish(prepared) do
    case :code.finish_loading(prepared) do
      :ok -> :ok
      {:error, reason} -> {:error, {:load_failed, reason}}
    end
  end

  # Returns {:ok, migrated_count} | {:error, failed, reason, done, partial}
  # where `partial` is the failing process if its structs were already migrated.
  defp migrate_up(pids, vsns, up) do
    case Enum.reduce_while(pids, {:ok, 0, []}, &migrate_up_one(&1, &2, vsns, up)) do
      {:ok, n, _} -> {:ok, n}
      error -> error
    end
  end

  defp migrate_up_one({pid, mod, _kind} = proc, {:ok, n, done}, vsns, up) do
    case migrate_structs(pid, up) do
      :gone -> {:cont, {:ok, n, done}}
      {:error, reason} -> {:halt, {:error, {pid, mod}, {:struct_migration, reason}, done, nil}}
      :ok -> change_code_up(proc, n, done, vsns)
    end
  end

  # the structs of `proc` are already in their new shape: a failure from here on reverts them
  defp change_code_up({pid, mod, kind} = proc, n, done, vsns) do
    with :ok <- check_rollback(pid, mod, kind, vsns),
         :ok <- code_change_up(pid, mod, kind, vsns) do
      {:cont, {:ok, n + 1, [proc | done]}}
    else
      :gone -> {:cont, {:ok, n, done}}
      {:error, reason} -> {:halt, {:error, {pid, mod}, reason, done, pid}}
    end
  end

  # A deploy that could not be rolled back is refused BEFORE the process is migrated: the
  # upgrade chain and then the downgrade chain run on a copy of its state (structs already in
  # their new shape, exactly what a rollback would see). Otherwise a missing `downgrade/2`
  # clause would only show up at rollback time, when it is needed, and the process holding
  # that state would have to be killed.
  defp check_rollback(pid, mod, kind, vsns) when kind in [:callback, :hosted] do
    with {old, new} when is_integer(old) and is_integer(new) and old < new <- vsns[mod],
         true <- versioned?(mod) do
      task = Task.async(fn -> check_downgrade_copy(pid, mod, kind, {old, new}) end)

      case Task.yield(task, 5_000) || Task.shutdown(task, :brutal_kill) do
        {:ok, :ok} -> :ok
        {:ok, {:error, reason}} -> {:error, {:cannot_roll_back, reason}}
        _ -> {:error, {:cannot_roll_back, :timeout}}
      end
    else
      _ -> :ok
    end
  end

  defp check_rollback(_pid, _mod, _kind, _vsns), do: :ok

  defp check_downgrade_copy(pid, mod, kind, {old, new}) do
    case rollback_state(pid, mod, kind) do
      {:ok, state} -> Hotcode.Versioned.check_downgrade(mod, new, old, state)
      # a host whose user state cannot be read (see Hotcode.Hosted): not checked
      :unknown -> :ok
    end
  catch
    :exit, {:noproc, _} -> :ok
    class, reason -> {:error, {:step_failed, :downgrade, old + 1, inspect({class, reason})}}
  end

  defp rollback_state(pid, _mod, :callback), do: {:ok, :sys.get_state(pid, 5_000)}
  defp rollback_state(pid, mod, :hosted), do: Hotcode.Hosted.user_state(pid, mod)

  defp versioned?(mod) do
    behaviours = mod.module_info(:attributes) |> Keyword.get_values(:behaviour) |> List.flatten()
    Hotcode.Versioned in behaviours
  rescue
    _ -> false
  end

  # one sentence an operator can act on, next to the raw reason
  defp describe_failure({_pid, mod}, {:cannot_roll_back, :timeout}),
    do: "#{inspect(mod)}: checking that this release can be rolled back timed out"

  defp describe_failure({_pid, mod}, {:cannot_roll_back, reason}),
    do: "refused, it could not be rolled back: " <> Hotcode.Versioned.describe(mod, reason)

  defp describe_failure({_pid, mod}, {:struct_migration, reason}),
    do: "a struct held by a #{inspect(mod)} process could not be migrated: #{inspect(reason)}"

  defp describe_failure({_pid, mod}, reason)
       when is_tuple(reason) and
              elem(reason, 0) in [:no_step, :step_failed, :unsupported_transition],
       do: Hotcode.Versioned.describe(mod, reason)

  defp describe_failure({_pid, mod}, reason),
    do: "#{inspect(mod)}: state migration failed: #{inspect(reason)}"

  defp code_change_up(_pid, _mod, :carrier, _vsns), do: :ok

  # :hosted: `mod` is the USER module. A gen_server-based host ignores the module argument of
  # :sys.change_code and runs its own code_change/3 (GenStage's calls the user's); gen_event
  # runs the code_change/3 of the handler whose module it is.
  defp code_change_up(pid, mod, kind, vsns) when kind in [:callback, :supervisor, :hosted] do
    {old, _new} = vsns[mod]
    change_code(pid, mod, old)
  end

  # Runs while the NEW code is still loaded: only it can reshape its own state back.
  defp migrate_down(done, vsns, down) do
    Enum.flat_map(done, fn {pid, mod, kind} ->
      with :ok <- code_change_down(pid, mod, kind, vsns),
           :ok <- migrate_structs(pid, down) do
        []
      else
        :gone ->
          []

        {:error, reason} ->
          Logger.error(
            "hotcode: downgrade of #{inspect(pid)} failed (#{inspect(reason)}), killing it"
          )

          Process.exit(pid, :kill)
          [pid]
      end
    end)
  end

  defp code_change_down(_pid, _mod, :carrier, _vsns), do: :ok
  # see supervisors_down/2
  defp code_change_down(_pid, _mod, :supervisor, _vsns), do: :ok

  defp code_change_down(pid, mod, kind, vsns) when kind in [:callback, :hosted] do
    {old, _new} = vsns[mod]
    change_code(pid, mod, {:down, old})
  end

  # A supervisor's code_change calls init/1 again and keeps the child specs it returns, so it
  # must run once the OLD code is loaded again (unlike a callback process, which only its new
  # code can reshape). Run earlier, it re-read the new init/1 and the supervisor kept the new
  # child specs after a rollback.
  defp supervisors_down(procs, vsns) do
    for {pid, mod, :supervisor} <- procs do
      {old, _new} = vsns[mod]

      with {:error, reason} <- change_code(pid, mod, {:down, old}) do
        Logger.error(
          "hotcode: supervisor #{inspect(pid)} could not re-read its old child specs: #{inspect(reason)}"
        )
      end
    end

    :ok
  end

  defp revert_structs(nil, _down), do: []

  defp revert_structs(pid, down) do
    case migrate_structs(pid, down) do
      r when r in [:ok, :gone] ->
        []

      {:error, _} ->
        Process.exit(pid, :kill)
        [pid]
    end
  end

  defp migrate_structs(_pid, targets) when map_size(targets) == 0, do: :ok

  defp migrate_structs(pid, targets) do
    :sys.replace_state(pid, &StructMigrator.migrate(&1, targets), 5_000)
    :ok
  catch
    :exit, {:noproc, _} -> :gone
    kind, reason -> {:error, {kind, reason}}
  end

  defp change_code(pid, mod, old_vsn) do
    case :sys.change_code(pid, mod, old_vsn, [], 5_000) do
      :ok -> :ok
      # gen_server hands back code_change's `{:error, reason}` as the reason itself
      {:error, {:error, reason}} -> {:error, reason}
      {:error, reason} -> {:error, reason}
    end
  catch
    :exit, {:noproc, _} -> :gone
    :exit, reason -> {:error, {:exit, reason}}
  end

  defp vsn_of(nil), do: nil
  defp vsn_of(:unavailable), do: nil

  # Releases may strip beams of their Attr chunk; a missing version is just unknown
  # (code_change then gets `nil` as the old version), never a crash mid-deploy.
  defp vsn_of(binary) do
    case :beam_lib.chunks(binary, [:attributes]) do
      {:ok, {_mod, [attributes: attrs]}} -> unwrap_vsn(attrs[:vsn])
      _ -> nil
    end
  catch
    _, _ -> nil
  end

  defp unwrap_vsn([vsn]), do: vsn
  defp unwrap_vsn(other), do: other

  defp persist(bundle, from, opts) do
    if Keyword.get(opts, :store, true), do: save_patch(bundle, from, opts)
  end

  defp save_patch(bundle, from, opts) do
    case Store.save(bundle, from, opts[:envelope]) do
      {:ok, file} ->
        file

      :disabled ->
        Logger.warning("hotcode: no :store_dir configured, this patch will be lost on restart")
        nil
    end
  rescue
    e ->
      # the code is already live: failing to record it must not turn the deploy
      # into an error, or leave the node deployed but unrecorded
      Logger.error("hotcode: could not persist the patch: #{Exception.message(e)}")
      Audit.record(:persist_failed, %{reason: Exception.message(e)})
      nil
  end

  # MD5 of what is loaded right now (nil if not loaded): the "from" side of a
  # stored patch.
  defp loaded_md5s(mods) do
    Map.new(mods, fn m ->
      case :code.is_loaded(m) do
        false -> {m, nil}
        _ -> {m, Base.encode16(m.module_info(:md5))}
      end
    end)
  end

  defp restorable(previous), do: Map.reject(previous, fn {_, v} -> v == :unavailable end)

  defp rollback_possible(entry) do
    case for({m, :unavailable} <- entry.previous, do: m) do
      [] -> :ok
      mods -> {:error, {:rollback_unavailable, mods}}
    end
  end

  # what modules/1 reads: the modules patches attributed to an app, and those they removed
  defp publish_modules(st) do
    removed = for entry <- st.stack, mod <- entry.mods -- entry.changed, do: mod
    :persistent_term.put({__MODULE__, :modules}, %{owners: st.owners, removed: removed})
    st
  end

  defp report(plan, migrated, lingering, t0, persisted) do
    %{
      version: plan.version,
      changed: plan.changed,
      new: plan.new,
      removed: plan.removed,
      processes: plan.processes,
      migrated: migrated,
      lingering: lingering,
      warnings: Enum.reject(plan.findings, &(&1.severity == :info)),
      persisted: persisted,
      ms: System.monotonic_time(:millisecond) - t0
    }
  end

  defp telemetry(event, t0, version, result) do
    :telemetry.execute(
      [:hotcode, event],
      %{duration_ms: System.monotonic_time(:millisecond) - t0},
      %{version: version, result: result}
    )
  end
end
