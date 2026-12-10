defmodule Hotcode.Drain do
  @moduledoc """
  Waiting for processes that still run displaced code, instead of refusing at once.

  A deploy that replaces a module whose PREVIOUS version still runs in some process (a plain
  `spawn` loop, a `Task` in the middle of a long job, a stream) is refused with
  `{:error, {:lingering_old_code, %{module => [pid]}}}`: purging that version would kill those
  processes. Nothing is killed and nothing changes. When those processes end by themselves (a job
  that finishes, a loop that leaves through `__MODULE__.loop/1`), waiting a little is enough.

  Three ways to wait:

    * **per deploy, from the caller**: `hotcode push ... --wait-for-old-code 60s` (and the fleet
      push). Before its preflight, each node re-checks the modules the patch replaces every
      `interval` until no process runs their old code, or the time is up. Then the deploy goes
      on as usual, and refuses if something still lingers, naming the modules and pids.
    * **per node**: `config :hotcode, wait_for_old_code: 30_000` (ms) is the default for every
      deploy that arrives at that node and does not ask for a time itself.
    * **in a hook**: `c:Hotcode.Hook.before_deploy/1` can drain the work first (stop taking new
      jobs, wait for the running ones), then call `wait_for_old_code/2`. See "Draining long-running
      work" in the operations guide for a `Task.Supervisor` and an Oban recipe.

  The first two wait outside the loader: status calls and other requests are answered while a
  node waits. A hook runs inside the loader, which answers nothing else until it returns. A wait
  purges only a version that no process uses any more (`:code.soft_purge/1`), so
  it never kills anything.
  """

  @interval_ms 250
  @max_wait_ms 600_000

  @doc "The longest wait a deploy may ask for (10 minutes)."
  def max_wait_ms, do: @max_wait_ms

  @doc """
  The processes still running the old version of each module: `%{module => [pid]}`, empty when
  nothing lingers. The old version of a module no process uses is purged on the way
  (`:code.soft_purge/1`, which never kills); a process that merely holds a stale reference is
  garbage-collected once and checked again.
  """
  @spec lingering([module()]) :: %{module() => [pid()]}
  def lingering(modules) do
    case check(modules) do
      l when map_size(l) == 0 ->
        l

      l ->
        l |> Map.values() |> List.flatten() |> Enum.each(&:erlang.garbage_collect/1)
        check(modules)
    end
  end

  defp check(modules) do
    for mod <- modules,
        is_atom(mod),
        not :code.soft_purge(mod),
        into: %{},
        do: {mod, Hotcode.Loader.pids_on_old_code(mod)}
  end

  @doc """
  Re-checks `modules` every 250 ms (`:interval` option) until no process runs their old code
  (`:ok`) or `timeout_ms` has passed (`{:error, {:lingering_old_code, %{module => [pid]}}}`, the
  same refusal a deploy gives). A timeout of 0 checks once.

  Call it from a `before_deploy/1` hook with the plan's modules:

      def before_deploy(plan) do
        MyApp.Jobs.stop_taking_new_work()
        Hotcode.Drain.wait_for_old_code(plan.changed ++ plan.removed, 60_000)
      end
  """
  @spec wait_for_old_code([module()], non_neg_integer(), keyword()) ::
          :ok | {:error, {:lingering_old_code, map()}}
  def wait_for_old_code(modules, timeout_ms, opts \\ [])
      when is_integer(timeout_ms) and timeout_ms >= 0 do
    interval = Keyword.get(opts, :interval, @interval_ms)
    deadline = System.monotonic_time(:millisecond) + min(timeout_ms, @max_wait_ms)
    poll(modules, deadline, interval)
  end

  defp poll(modules, deadline, interval) do
    case lingering(modules) do
      l when map_size(l) == 0 ->
        :ok

      l ->
        again(deadline, interval, {:error, {:lingering_old_code, l}}, fn ->
          poll(modules, deadline, interval)
        end)
    end
  end

  # the time is up: `error`; else sleep an interval (never past the deadline) and `retry`
  defp again(deadline, interval, error, retry) do
    left = deadline - System.monotonic_time(:millisecond)

    if left <= 0 do
      error
    else
      Process.sleep(min(interval, left))
      retry.()
    end
  end

  @doc """
  `wait_for_old_code/3` for the modules a signed envelope replaces or removes (the keys of its
  statement's `base`).

  The envelope is verified first, as a preflight would (`Hotcode.Trust.verify/2` with
  `mode: :preflight`: the threshold of signatures from this node's trusted keys, the audience,
  the expiry, the replay counter, the hash, the module policy), so that only a release the
  signers authorized for this node can make anyone wait. An envelope that does not verify
  returns `{:error, reason}` at once, without waiting; the deploy that follows refuses it (and
  counts the refusal). Module names that are not atoms on this node already have no old code to
  wait for and are skipped (no atom is created).
  """
  @spec await_envelope(binary(), non_neg_integer()) ::
          :ok | {:error, term()}
  def await_envelope(envelope, timeout_ms) do
    case verified_modules(envelope) do
      {:ok, []} -> :ok
      {:ok, mods} -> wait_for_old_code(mods, timeout_ms)
      {:error, _} = error -> error
    end
  end

  defp verified_modules(envelope) do
    # the same counter the loader checks a deploy against (the stored one survives a boot)
    last_seq = max(Hotcode.Store.read_seq(), :persistent_term.get({Hotcode.Loader, :seq}, 0))

    case Hotcode.Trust.verify(envelope, mode: :preflight, last_seq: last_seq) do
      {:ok, _bundle, ctx} -> {:ok, base_modules(ctx.statement["base"])}
      {:error, _} = error -> error
    end
  rescue
    _ -> {:error, :malformed_envelope}
  catch
    _, _ -> {:error, :malformed_envelope}
  end

  defp base_modules(%{} = base),
    do: for(name <- Map.keys(base), is_binary(name), mod = existing(name), do: mod)

  defp base_modules(_base), do: []

  defp existing(name) do
    String.to_existing_atom(name)
  rescue
    ArgumentError -> nil
  end

  @doc """
  Waits until `supervisor` (a `Task.Supervisor`, a `DynamicSupervisor`, any supervisor) has no
  children left, or `timeout_ms` passed: `:ok` or `{:error, {:still_running, count}}`. It does not
  stop anyone from starting new children: stop taking new work first.
  """
  @spec await_children(Supervisor.supervisor(), non_neg_integer(), keyword()) ::
          :ok | {:error, {:still_running, pos_integer()}}
  def await_children(supervisor, timeout_ms, opts \\ []) do
    interval = Keyword.get(opts, :interval, @interval_ms)
    deadline = System.monotonic_time(:millisecond) + timeout_ms
    await_empty(supervisor, deadline, interval)
  end

  defp await_empty(sup, deadline, interval) do
    case Supervisor.count_children(sup) do
      %{active: 0} ->
        :ok

      %{active: n} ->
        again(deadline, interval, {:error, {:still_running, n}}, fn ->
          await_empty(sup, deadline, interval)
        end)
    end
  end
end
