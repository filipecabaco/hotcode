defmodule Hotcode.Cluster do
  @moduledoc """
  What the nodes of a cluster run, and the gate for changes that must not outrun it.

  During a roll, and for as long as a failed roll or a partition leaves it, the cluster is
  **mixed**: some nodes run release N, some N+1. Code that talks to other nodes (a message
  format, a protocol between nodes) must therefore be changed in a fixed order, because the old
  code can never be taught to read a new format and "I will translate on arrival" only works in
  one direction. This is expand/contract, over three releases:

    1. **Readers first.** Release `R1` makes every receiver accept BOTH the old and the new
       format. Senders still send the old one. Nothing can break, and `R1` rolls back freely.
    2. **Then writers.** Release `R2` sends the new format, but only where
       `Hotcode.Cluster.applied?("R1")` says every node can read it. It is built with
       `--requires R1`, so no node accepts it, and the roll does not start, before that holds.
    3. **Then clean up.** Release `R3` deletes the old-format clause, once nothing sends it.

  Rolling `R2` back is always safe (`R1` still reads both). Rolling `R1` back is not, once
  anything wrote the new format: that is the one thing this order cannot undo.

  ## The gate

      def send_ping(node, n) do
        if Hotcode.Cluster.applied?("R1"),
          do: GenServer.cast({Inbox, node}, {:ping, %{n: n, v: 2}}),
          else: GenServer.cast({Inbox, node}, {:ping, n})
      end

  `applied?/1` is true only when **every** node that runs Hotcode has the release live. It answers
  from a short cache (`config :hotcode, cluster_cache_ms: 1_000`), so it is cheap enough for a
  hot path, and it is conservative: a node that does not answer (or answers too slowly) counts
  as "not applied". Concurrent callers share one refresh (see `applied?/2`).

  ## What counts as live on a node

  The hot patches on its stack (applied and not rolled back), plus the releases its image
  declares it already contains:

      # this image was built from a tree that includes r1 and r2 (a cold deploy)
      config :hotcode, releases: ["r1", "r2"]

  Without it, a release that reached a node by a new image instead of a hot patch is never
  "applied" there, and a later `--requires` on it fails (safely) forever. Declare only what the
  image really contains: the node takes the list on trust, as it does the rest of its config.

  Releases are matched by **name**, the bundle version. By default that is the git short SHA,
  which two builds of one (dirty) commit share; build any release you will require with
  `--version NAME` so the name identifies one build.

  A node that is partitioned away is invisible to its peers, so the gate cannot see that it is
  still on the old code. List every node that must be heard from, and the gate fails closed
  while any is missing:

      config :hotcode, expected_nodes: [:"app@10.0.0.1", :"app@10.0.0.2", :"app@10.0.0.3"]
  """

  @key __MODULE__

  @doc """
  Every node that runs Hotcode (this one, its connected peers and `:expected_nodes`), with the
  releases live on it: `{:ok, [version]}` (its hot patches newest first, then the releases its
  image declares with `config :hotcode, releases: [...]`), or `{:error, reason}` for a node that
  did not answer. Live, not cached.
  """
  @spec versions() :: %{node() => {:ok, [String.t()]} | {:error, term()}}
  def versions do
    nodes = Enum.uniq(Hotcode.Rollout.nodes([]) ++ expected())

    results =
      :erpc.multicall(nodes, Hotcode.Loader, :status, [], 2_000)

    nodes
    |> Enum.zip(results)
    |> Map.new(fn
      # `releases`: what the node's image declares it contains (an older peer has no such key)
      {node, {:ok, %{version: v, history: h} = st}} ->
        {node, {:ok, Enum.uniq(Enum.reject([v | h], &is_nil/1) ++ Map.get(st, :releases, []))}}

      {node, other} ->
        {node, {:error, other}}
    end)
  end

  @doc """
  Every node of the cluster as this node last saw it: `%{node:, status: :up | :down | :unreachable,
  version:, releases:, seen_ms_ago:, on_version_ms:, diverged_ms:, metadata:, spread:}`. Kept
  fresh by
  `Hotcode.Cluster.Members`, see there for how and for the convergence report.
  """
  defdelegate members, to: Hotcode.Cluster.Members

  @doc """
  True when `version` is applied on every node. Cached for `:cluster_cache_ms`; unknown means
  false. Pass `fresh: true` to skip the cache.

  Refreshes are single-flight per version: however many processes ask at once, one probe of the
  cluster runs (in a Hotcode process that owns the refresh) and they all get its answer. An expired answer of
  `false` is returned at once while the refresh runs in the background (false is the safe
  answer); an expired `true`, or no answer yet, waits for the refresh. A `fresh: true` caller
  never takes an answer from a probe that started before it asked. Answers are stored only if
  they come from a probe that started later than the stored one, so a slow old probe cannot
  overwrite a newer answer.
  """
  @spec applied?(String.t(), keyword()) :: boolean()
  def applied?(version, opts \\ []) when is_binary(version) do
    now = System.monotonic_time(:millisecond)
    fresh = Keyword.get(opts, :fresh, false)

    case cached(version) do
      {answer, until} when until > now and not fresh ->
        answer

      {false, _expired} when not fresh ->
        refresh_async(version)
        false

      _ ->
        refresh(version, fresh)
    end
  end

  @doc "Blocks until `applied?(version, fresh: true)` or `timeout` ms pass. Returns a boolean."
  @spec await_applied(String.t(), timeout()) :: boolean()
  def await_applied(version, timeout \\ 10_000) do
    deadline = System.monotonic_time(:millisecond) + timeout
    do_await(version, deadline)
  end

  defp do_await(version, deadline) do
    cond do
      applied?(version, fresh: true) -> true
      System.monotonic_time(:millisecond) >= deadline -> false
      true -> Process.sleep(50) && do_await(version, deadline)
    end
  end

  # long enough for one probe round (5 s target probe + 2 s status multicall), with margin
  @wait 15_000

  defp refresh(version, fresh), do: refresh(Process.whereis(__MODULE__.Refresher), version, fresh)

  # the application is not running (a script calling in directly): probe in this process
  defp refresh(nil, version, _fresh) do
    started = System.monotonic_time(:millisecond)
    answer = probe(version)
    store(version, answer, started)
    answer
  end

  defp refresh(pid, version, fresh) do
    GenServer.call(pid, {:refresh, version, fresh}, @wait)
  catch
    # unknown is "not applied"
    :exit, _ -> false
  end

  defp refresh_async(version) do
    case Process.whereis(__MODULE__.Refresher) do
      nil -> :ok
      pid -> GenServer.cast(pid, {:refresh, version})
    end
  end

  @doc false
  # One probe of the cluster: true only if every node answered with `version` live.
  def probe(version) do
    case versions() do
      map when map_size(map) == 0 ->
        false

      map ->
        Enum.all?(map, fn {_, r} ->
          match?({:ok, vs} when is_list(vs), r) and version in elem(r, 1)
        end)
    end
  end

  @doc false
  # Stores the answer of a probe that started at `started` (monotonic ms), unless a probe that
  # started later already stored one: only newer wins.
  def store(version, answer, started) do
    ttl = Application.get_env(:hotcode, :cluster_cache_ms, 1_000)

    # a plain ETS row, not persistent_term: this is rewritten every cache period
    if :ets.whereis(@key) != :undefined,
      do: store_newer(:ets.lookup(@key, version), version, answer, started, ttl)

    :ok
  end

  defp store_newer([{_key, _answer, _until, newer}], _version, _new_answer, started, _ttl)
       when newer > started,
       do: :ok

  defp store_newer(_stored, version, answer, started, ttl),
    do: :ets.insert(@key, {version, answer, started + ttl, started})

  defp cached(version) do
    with tab when tab != :undefined <- :ets.whereis(@key),
         [{^version, answer, until, _started}] <- :ets.lookup(@key, version) do
      {answer, until}
    else
      _ -> nil
    end
  end

  @doc false
  def init_cache do
    if :ets.whereis(@key) == :undefined,
      do: :ets.new(@key, [:named_table, :public, read_concurrency: true])

    :ok
  end

  @doc """
  The releases this node's image declares it contains (`config :hotcode, releases: [...]`), as
  strings. A node that declares the cluster's head release runs it, cold: convergence does not
  pull it and `Hotcode.Readiness` does not hold the node back (an image baked after hot deploys).
  """
  @spec declared_releases() :: [String.t()]
  def declared_releases,
    do: :hotcode |> Application.get_env(:releases, []) |> Enum.map(&to_string/1)

  @verified {__MODULE__, :verified_releases}

  @doc """
  The releases this node runs without having hot-deployed them: those its image declares
  (`declared_releases/0`), and those a comparison with its peers' live patches showed it has: every
  module those patches touched is the same code here. `Hotcode.Cluster.Members` makes that
  comparison when a peer runs a patch this node does not list, so an image that contains exactly
  the hot-deployed code needs no declaration.
  """
  @spec contained_releases() :: [String.t()]
  def contained_releases,
    do: Enum.uniq(declared_releases() ++ verified_releases())

  @doc false
  def verified_releases, do: :persistent_term.get(@verified, [])

  @doc false
  def put_verified(versions) do
    if versions != verified_releases(), do: :persistent_term.put(@verified, versions)
    :ok
  end

  defp expected, do: Application.get_env(:hotcode, :expected_nodes, [])
end

defmodule Hotcode.Cluster.Refresher do
  @moduledoc false
  # Single-flight refreshes for `Hotcode.Cluster.applied?/2`: at most one probe per version is in
  # flight, every caller asking meanwhile waits for that one, and a `fresh` caller that arrives
  # during a probe waits for the NEXT one (started after it asked). The answer is written by this
  # process alone, through `Hotcode.Cluster.store/3`, which keeps only the newest probe's answer.
  use GenServer

  def start_link(_), do: GenServer.start_link(__MODULE__, :ok, name: __MODULE__)

  @impl true
  def init(:ok), do: {:ok, %{}}

  @impl true
  def handle_call({:refresh, version, fresh}, from, runs) do
    case runs do
      %{^version => run} when fresh -> {:noreply, %{runs | version => add(run, :again, from)}}
      %{^version => run} -> {:noreply, %{runs | version => add(run, :waiters, from)}}
      _ -> {:noreply, start(runs, version, [from])}
    end
  end

  @impl true
  def handle_cast({:refresh, version}, runs) do
    if Map.has_key?(runs, version),
      do: {:noreply, runs},
      else: {:noreply, start(runs, version, [])}
  end

  @impl true
  def handle_info({:DOWN, ref, :process, _, reason}, runs) do
    case Enum.find(runs, fn {_, run} -> run.ref == ref end) do
      nil ->
        {:noreply, runs}

      {version, run} ->
        answer = answer(reason, version, run)

        Enum.each(run.waiters, &GenServer.reply(&1, answer))
        runs = Map.delete(runs, version)
        runs = if run.again == [], do: runs, else: start(runs, version, run.again)
        {:noreply, runs}
    end
  end

  defp answer({:answer, answer}, version, run) do
    Hotcode.Cluster.store(version, answer, run.started)
    answer
  end

  # the probe crashed: unknown, so "not applied", and nothing is cached
  defp answer(_reason, _version, _run), do: false

  defp add(run, key, from), do: Map.update!(run, key, &[from | &1])

  # the probe runs in its own process so this one keeps queueing callers while it waits
  defp start(runs, version, waiters) do
    started = System.monotonic_time(:millisecond)
    {_pid, ref} = spawn_monitor(fn -> exit({:answer, Hotcode.Cluster.probe(version)}) end)
    Map.put(runs, version, %{ref: ref, started: started, waiters: waiters, again: []})
  end
end
