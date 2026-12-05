defmodule Hotcode.Cluster.Members.Backend do
  @moduledoc """
  How `Hotcode.Cluster.Members` learns what every node runs, and tells the others what this one
  runs. Two implementations:

    * `Hotcode.Cluster.Members.Local` (the default): every node casts its status to every peer
      when it changes, and probes every node (`:erpc.multicall` of `Hotcode.Loader.status/0`)
      every `interval_ms`. No dependency. Each probe is one call per node, so a cluster of N nodes
      makes N x N calls per interval: fine for tens of nodes, heavy for hundreds.
    * `Hotcode.Cluster.Members.Syn` (`config :hotcode, members_backend: :syn`, needs the `:syn`
      dependency): each node keeps its status as its own metadata in a `:syn` scope (`:hotcode` by
      default, `config :hotcode, syn_scope: name`), and `:syn` replicates it. A change costs one
      message to each peer; reading the table costs nothing on the network.

  Every node of a cluster must use the same backend: a node on one does not see the nodes on the
  other.

  `status` is the map of `Hotcode.Loader.status/0` (version, history, releases, head, required,
  metadata, spread); `probe/1` answers, for each node asked, `{:ok, status}`, `:down`,
  `:unreachable` or `:tooling` (a node that runs no Hotcode: a shell, the CLI).
  """

  @callback init() :: :ok
  @callback announce(status :: map()) :: :ok
  @callback probe(nodes :: [node()]) :: [{node(), {:ok, map()} | :down | :unreachable | :tooling}]

  @doc "The configured backend module (falls back to `Local`, with a warning, without `:syn`)."
  @spec module() :: module()
  def module do
    case Application.get_env(:hotcode, :members_backend, :local) do
      :syn ->
        # named at run time: without :syn the module does not exist, and the compiler must not
        # see a call to it
        mod = Module.concat(Hotcode.Cluster.Members, Syn)

        if Code.ensure_loaded?(mod) and Code.ensure_loaded?(:syn) do
          mod
        else
          require Logger

          Logger.warning(
            "hotcode: members_backend: :syn needs the :syn dependency; using the built-in table"
          )

          Hotcode.Cluster.Members.Local
        end

      _ ->
        Hotcode.Cluster.Members.Local
    end
  end
end

defmodule Hotcode.Cluster.Members.Local do
  @moduledoc """
  The built-in backend of `Hotcode.Cluster.Members`: announcements cast to every peer, and a
  periodic probe of every node over distribution. See `Hotcode.Cluster.Members.Backend`.
  """
  @behaviour Hotcode.Cluster.Members.Backend

  @impl true
  def init, do: :ok

  @impl true
  def announce(status) do
    for n <- Node.list(),
        do: GenServer.cast({Hotcode.Cluster.Members, n}, {:announce, node(), status})

    :ok
  end

  @impl true
  def probe(nodes) do
    results = :erpc.multicall(nodes, Hotcode.Loader, :status, [], 2_000)
    for {n, r} <- Enum.zip(nodes, results), do: {n, classify(r)}
  end

  @doc false
  def classify({:ok, %{version: _} = status}), do: {:ok, status}
  def classify({:error, {:erpc, :noconnection}}), do: :down
  def classify({:exit, {:noproc, _}}), do: :tooling
  def classify({:error, {:erpc, :notsup}}), do: :tooling
  def classify({:error, {:erpc, :undef}}), do: :tooling
  def classify(_), do: :unreachable
end

if Code.ensure_loaded?(:syn) do
  defmodule Hotcode.Cluster.Members.Syn do
    @moduledoc """
    The `:syn` backend of `Hotcode.Cluster.Members` (`config :hotcode, members_backend: :syn`).

    Each node's `Hotcode.Cluster.Members` process joins the group `:nodes` of the scope
    (`config :hotcode, syn_scope: :hotcode`) with its status as metadata, and joins again when
    the status changes (a deploy, a rollback, a spread role). `:syn` replicates the metadata to
    every node of the scope and drops a node's entry when its process dies or its node
    disconnects, so the table is read locally, without calling anyone.

    It never installs a `:syn` event handler: an application has one handler for all scopes
    (Supabase Realtime installs its own) and Hotcode must not replace it.

    A node that is connected but absent from the scope is treated as tooling (a shell, the CLI),
    unless it is in `expected_nodes` or was seen before: then it is `:unreachable`. What this backend
    cannot see that the probe of the built-in one does: a node whose loader is stuck while its
    `Members` process lives keeps showing its last status. It does not progress either, and is
    reported like any node that stays behind.
    """
    @behaviour Hotcode.Cluster.Members.Backend

    @group :nodes

    @doc "The scope name (`config :hotcode, syn_scope:`, default `:hotcode`)."
    def scope, do: Application.get_env(:hotcode, :syn_scope, :hotcode)

    @impl true
    def init do
      {:ok, _} = Application.ensure_all_started(:syn)
      :ok = :syn.add_node_to_scopes([scope()])
      :persistent_term.put({__MODULE__, :scope}, scope())
      :ok
    end

    # the backend can be chosen after Members started (configuration set at runtime): the scope
    # is joined on first use
    defp ensure_scope do
      if :persistent_term.get({__MODULE__, :scope}, nil) != scope(), do: init()
      :ok
    end

    @impl true
    def announce(status) do
      ensure_scope()
      # called from the Members process itself: it is the member, and syn monitors it
      meta =
        Map.take(status, [:version, :history, :releases, :head, :required, :metadata, :spread])

      :ok = :syn.join(scope(), @group, self(), meta)
    end

    @impl true
    def probe(nodes) do
      ensure_scope()
      seen = seen()

      known = for {n, _} <- :ets.tab2list(Hotcode.Cluster.Members), into: MapSet.new(), do: n
      expected = Application.get_env(:hotcode, :expected_nodes, [])
      connected = MapSet.new([node() | Node.list()])
      asked = Enum.uniq(nodes ++ Map.keys(seen))

      for n <- asked, do: {n, answer(n, seen, connected, {expected, known})}
    end

    # what each member of the group published, by node
    defp seen do
      for {pid, meta} <- :syn.members(scope(), @group), into: %{}, do: {node(pid), meta}
    catch
      _, _ -> %{}
    end

    defp answer(n, seen, _connected, _known) when is_map_key(seen, n), do: {:ok, seen[n]}

    defp answer(n, _seen, connected, {expected, known}) do
      cond do
        not MapSet.member?(connected, n) -> :down
        n in expected or MapSet.member?(known, n) -> :unreachable
        true -> :tooling
      end
    end
  end
end
