defmodule Hotcode.Rollout do
  @moduledoc """
  Rolls a patch across nodes one at a time, gating each step on a health check
  (`Hotcode.Health`), and undoing the nodes already done if a later one fails.

  Distribution (`:erpc`) is the transport between nodes, so the Erlang cookie is
  the trust boundary inside the cluster. Authenticity of an upload is checked at
  the edge (`Hotcode.Server`).

  Every node is asked for a preflight (`Hotcode.Loader.preflight_binary/1`: the signature
  threshold, audience, expiry, replay counter, base code, `requires`, module policy, analyzer
  blocks, the `before_deploy` veto and lingering old code) before any node is touched, so a patch
  that one node would refuse never runs on the others, not even briefly. Only a failure the
  preflight cannot predict (a health check, a crash while loading) rolls nodes back.

  **One roll at a time.** A roll holds a cluster-wide lock (`:global.set_lock/3` on the
  coordinator and every connected target) from its preflight to its last health check or undo.
  A second roll started meanwhile, from any node that shares a target, tries for a moment
  (a tie between rolls that start together is settled by a random pause) and then does not wait: it
  returns `{:error, %{stage: :plan, reason: :roll_in_progress, node: coordinator, rolled_back: []}}`
  before touching anything (its preflight would be stale by the time the first one finished).
  The lock is released when the roll returns, or when the coordinating process dies. Signed
  rollbacks (`rollback_cluster/2`) do not take it: undoing an incident must never wait for a roll.

  **The undo targets this roll's patch.** When a roll fails, each node it changed is rolled back
  with `Hotcode.Loader.rollback(target_version: v, target_seq: seq)`. If something else is on top
  of that node's stack by then (a patch deployed there by another path), nothing is undone on that
  node: it is listed under `needs_attention`, and its entry in `rolled_back` is
  `{:error, {:not_top, v, top}}`.

  A node that does not answer in time is not skipped: it stays a target and its silence is a
  refusal. A node that answers but slowly (its loader busy) is the same: the target probe does not
  go through the loader, and the preflight call times out at `node_timeout`, failing the roll at
  `:plan`. (Whether `force` applies is the signers' decision, in the signed statement.)

  Options: `:scope` (`:cluster` default, or
  `:local`), `:health` (`fn node -> :ok | {:error, term}`), `:settle` (ms to wait
  before the health check, default `config :hotcode, settle: 0`), `:wait_for_old_code` (ms,
  default `config :hotcode, wait_for_old_code: 0`, at most 10 minutes): before the preflight,
  every target verifies the envelope and then waits up to that long for the processes that still
  run the old version of a module the patch replaces to end (`Hotcode.Drain`); whatever still
  lingers after it is refused by the preflight as `:lingering_old_code`, as without the option.
  The wait comes before the roll lock is taken: an envelope that does not verify makes no node
  wait, and a wait does not hold the lock.
  """

  # a deploy that restarts applications can take minutes; configurable per fleet
  defp call_timeout, do: Application.get_env(:hotcode, :node_timeout, 600_000)

  @probe_timeout 5_000

  @doc """
  Entry point used by the HTTP endpoint and the CLI: rolls across this node and its peers.

  `scope: :canary` rolls over the canaries of a release that spreads itself (`Hotcode.Spread`)
  and nothing else: `canary: n` and `canary_match: %{key => value}` pick them (`Hotcode.Spread.pick_canaries/2`;
  default: the signed policy's `canary`). The envelope must carry a rollout policy, else
  `{:error, %{stage: :plan, reason: :no_rollout_policy}}` before anything is touched; a
  `canary_match` that is not a valid selector is `:bad_canary_match`, and one no reachable node
  matches is `:no_canary_found`, both before anything is touched.
  """
  def deploy_cluster(binary, opts \\ []) do
    if Keyword.get(opts, :scope) == :canary,
      do: deploy_canaries(binary, opts),
      else: roll(binary, nodes(opts), opts)
  end

  # The canaries get an ordinary roll (preflight, health, undo on failure). Which nodes they are
  # is read from the statement here only to pick them; every node verifies it itself.
  defp deploy_canaries(binary, opts) do
    with {:policy, policy} when policy != nil <- {:policy, rollout_policy(binary)},
         {:match, true} <- {:match, canary_match?(opts[:canary_match])},
         {:targets, [_ | _] = targets} <-
           {:targets, Hotcode.Spread.pick_canaries(policy, opts)} do
      roll(binary, targets, opts)
    else
      {:policy, _} ->
        {:error, %{node: node(), stage: :plan, reason: :no_rollout_policy, rolled_back: []}}

      {:match, _} ->
        {:error, %{node: node(), stage: :plan, reason: :bad_canary_match, rolled_back: []}}

      {:targets, _} ->
        {:error, %{node: node(), stage: :plan, reason: :no_canary_found, rolled_back: []}}
    end
  end

  # absent, or a selector (`Hotcode.Spread.Policy.selector?/1`): never silently ignored, since
  # the policy's own canaries would then be deployed to instead
  defp canary_match?(nil), do: true
  defp canary_match?(match), do: Hotcode.Spread.Policy.selector?(match)

  defp rollout_policy(binary) do
    with {:ok, %{statement: st}} <- Hotcode.Envelope.unpack(binary),
         {:ok, %{"rollout" => p}} <- safe_decode(st),
         true <- Hotcode.Spread.Policy.valid?(p) do
      Hotcode.Spread.Policy.normalize(p)
    else
      _ -> nil
    end
  end

  @doc "Rolls back on every node. Each node verifies the signed rollback itself."
  def rollback_cluster(envelope, opts \\ []),
    do:
      Map.new(nodes(opts), fn n -> {n, call(n, Hotcode.Loader, :rollback_signed, [envelope])} end)

  # what a node tells its peers about a spread (`metadata`, `spread`) is not part of the history an
  # operator reads here: `hotcode status --spread` shows it
  def status_cluster(opts \\ []),
    do:
      Map.new(nodes(opts), fn n ->
        case call(n, Hotcode.Loader, :status, []) do
          %{} = st -> {n, Map.drop(st, [:metadata, :spread])}
          other -> {n, other}
        end
      end)

  def nodes(opts) do
    case Keyword.get(opts, :scope, :cluster) do
      :local -> [node()]
      _ -> [node() | runs_loader(Node.list())]
    end
  end

  # Tooling nodes (the mix task's own node, remote shells, observers) join the
  # cluster too and must not be treated as deploy targets.
  #
  # Only a node that ANSWERS that it has no Loader is left out. One that does not answer in
  # time is still a node of the cluster: it stays a target, and the roll (or the gate) treats
  # its silence as a refusal instead of quietly counting a node that may be on old code as absent.
  # All peers are probed at once, so a slow peer costs one probe timeout, not one per peer.
  defp runs_loader(peers) do
    results = :erpc.multicall(peers, Process, :whereis, [Hotcode.Loader], @probe_timeout)

    for {node, result} <- Enum.zip(peers, results), runs_loader?(result), do: node
  end

  @doc false
  def runs_loader?({:ok, nil}), do: false
  def runs_loader?(_answered_with_a_pid_or_did_not_answer), do: true

  def roll(binary, nodes, opts \\ []) do
    # The wait for old code comes first and does not hold the roll lock: each node verifies the
    # envelope before it waits (`Hotcode.Drain.await_envelope/2`), and a wait that is not over
    # does not keep any other roll, a spread's pull or an undo from running meanwhile. The
    # preflight under the lock then sees what still lingers.
    drain(nodes, binary, opts)
    with_roll_lock(nodes, fn -> do_roll_locked(binary, nodes, opts) end)
  end

  defp do_roll_locked(binary, nodes, opts) do
    health = Keyword.get(opts, :health, &default_health/1)
    settle = Keyword.get(opts, :settle, Application.get_env(:hotcode, :settle, 0))
    deploy_opts = Keyword.take(opts, [:force])
    target = target(binary)

    # Nothing is touched until EVERY node has said it would accept the patch. Otherwise the
    # nodes before a refusing one would run the new code for a while and then be put back.
    case preflight(nodes, binary) do
      :ok -> do_roll(nodes, [], binary, {deploy_opts, health, settle, target})
      {:error, failure} -> {:error, failure}
    end
  end

  # The lock covers the coordinator and every connected target, so two coordinators collide as
  # soon as they share one node. A target that is not connected cannot take part in the lock (and
  # fails the preflight anyway).
  defp with_roll_lock(nodes, fun) do
    lock = {__MODULE__, self()}
    lock_nodes = Enum.uniq([node() | Enum.filter(nodes, &(&1 in Node.list()))])

    if acquire(lock, lock_nodes, 5) do
      # every node's member table is told, so none of them reads the roll as a stall
      Hotcode.Cluster.Members.rolling(lock_nodes, true)

      try do
        fun.()
      after
        :global.del_lock(lock, lock_nodes)
        Hotcode.Cluster.Members.rolling(lock_nodes, false)
      end
    else
      {:error, %{node: node(), stage: :plan, reason: :roll_in_progress, rolled_back: []}}
    end
  end

  # Two rolls that start at the same moment on different nodes can each take part of the lock
  # set and both fail; a short random pause lets one of them through. A roll that is really
  # running holds the lock for seconds, far longer than these few tries, so it is still refused.
  defp acquire(lock, nodes, tries) do
    cond do
      :global.set_lock(lock, nodes, 0) ->
        true

      tries <= 1 ->
        false

      true ->
        Process.sleep(20 + :rand.uniform(100))
        acquire(lock, nodes, tries - 1)
    end
  end

  # What this roll applies, so that its undo can refuse to touch anything else. The node checked
  # the signature when it deployed, so the stack entry it compares against carries the signed seq.
  defp target(binary) do
    with {:ok, %{statement: st}} <- Hotcode.Envelope.unpack(binary),
         {:ok, %{"version" => v} = map} <- safe_decode(st) do
      [target_version: v, target_seq: map["seq"]]
    else
      _ -> []
    end
  end

  defp safe_decode(json) do
    {:ok, Hotcode.JSON.decode!(json)}
  rescue
    _ -> :error
  end

  # Waits on every node at once, each after verifying the envelope itself; the result is not
  # used: the preflight that follows refuses what still lingers, or what does not verify, with
  # the same reason as without a wait. A peer on an older Hotcode has no `Hotcode.Drain` and does
  # not wait.
  defp drain(nodes, binary, opts) do
    ms = Keyword.get_lazy(opts, :wait_for_old_code, &default_wait/0)

    if is_integer(ms) and ms > 0 do
      ms = min(ms, Hotcode.Drain.max_wait_ms())
      :erpc.multicall(nodes, Hotcode.Drain, :await_envelope, [binary, ms], ms + 5_000)
    end

    :ok
  end

  defp default_wait do
    case Application.get_env(:hotcode, :wait_for_old_code, 0) do
      ms when is_integer(ms) and ms >= 0 -> ms
      _ -> 0
    end
  end

  # A dry run on each node: it verifies the signatures, base, requirements and policy exactly
  # as the real deploy will, changes nothing, and consumes nothing.
  defp preflight(nodes, binary) do
    Enum.find_value(nodes, :ok, fn node ->
      case call(node, Hotcode.Loader, :preflight_binary, [binary]) do
        {:ok, _plan} -> nil
        {:error, reason} -> {:error, %{node: node, stage: :plan, reason: reason, rolled_back: []}}
      end
    end)
  end

  defp do_roll([], done, _, _), do: {:ok, Enum.reverse(done)}

  defp do_roll([node | rest], done, binary, {deploy_opts, health, settle, target} = ctx) do
    case call(node, Hotcode.Loader, :deploy_binary, [binary, deploy_opts]) do
      {:ok, report} ->
        done = [{node, report} | done]
        if settle > 0, do: Process.sleep(settle)
        health.(node) |> healthy(node, rest, done, binary, ctx)

      # The node may still be working, and may finish and commit. Rolling it back
      # blindly could undo a deploy we have not seen the result of, so it is reported
      # for the operator instead and only the nodes that definitely finished are undone.
      {:error, {:erpc, :timeout}} ->
        {:error, failure} = fail(node, :timeout, :timed_out_state_unknown, done, target)
        {:error, Map.update(failure, :needs_attention, [node], &[node | &1])}

      {:error, reason} ->
        fail(node, :deploy, reason, done, target)
    end
  end

  defp healthy(:ok, _node, rest, done, binary, ctx), do: do_roll(rest, done, binary, ctx)

  defp healthy({:error, reason}, node, _rest, done, _binary, {_, _, _, target}),
    do: fail(node, :health, reason, done, target)

  # Only nodes where something actually changed have anything to roll back, and only THIS roll's
  # patch may be undone: a node where another patch is on top is left alone and reported.
  defp fail(node, stage, reason, done, target) do
    rolled_back =
      for {n, %{changed: changed, removed: removed}} <- done, changed != [] or removed != [] do
        {n, call(n, Hotcode.Loader, :rollback, [target])}
      end

    failure = %{node: node, stage: stage, reason: reason, rolled_back: rolled_back}

    case for({n, {:error, {:not_top, _, _}}} <- rolled_back, do: n) do
      [] -> {:error, failure}
      attention -> {:error, Map.put(failure, :needs_attention, attention)}
    end
  end

  defp default_health(node), do: call(node, Hotcode.Health, :check, [])

  defp call(node, mod, fun, args) do
    :erpc.call(node, mod, fun, args, call_timeout())
  catch
    :error, {:erpc, reason} -> {:error, {:erpc, reason}}
    # an exception on the other node (a peer on an older Hotcode with no preflight_binary/1)
    :error, {:exception, reason, _stack} -> {:error, {:exception, reason}}
    :exit, reason -> {:error, {:exit, reason}}
  end
end
