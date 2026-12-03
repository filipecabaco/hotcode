defmodule Hotcode.TestCluster do
  @moduledoc false
  # A real multi-node cluster for tests: every node is its own BEAM (`:peer`), runs the
  # `:hotcode` application configured like production (default deny, signed envelopes only),
  # serves a real TCP listener on the v1 session code, and is meshed with the others over
  # Erlang distribution.
  #
  # The test VM is deliberately NOT part of the cluster (the peers are controlled through
  # their stdio, `connection: :standard_io`), so `Rollout.nodes/1` sees exactly the nodes
  # under test and a test can drive the same `deploy_cluster/2` an operator's node would.

  import ExUnit.Assertions
  import Hotcode.Fixtures

  defstruct [:name, :node, :peer, :port, :env]

  @doc """
  Starts one node per name and meshes them. Options:

    * `:env` - `%{name => [hotcode env]}`, per-node overrides of the production-like default
    * `:store` - a directory; each node gets `store_dir: dir/<name>`
  """
  def start(names, opts \\ []) when is_list(names) do
    nodes = Enum.map(names, &start_one(&1, opts))
    mesh(nodes)
    nodes
  end

  def start_one(name, opts \\ []) do
    {:ok, peer, node} =
      :peer.start_link(%{
        name: :"hc_#{name}_#{System.unique_integer([:positive])}",
        host: ~c"127.0.0.1",
        longnames: true,
        connection: :standard_io,
        args: peer_args()
      })

    n = %__MODULE__{name: name, node: node, peer: peer}

    env =
      [
        trusted_keys: [%{name: "alice", public: pub(:alice)}, %{name: "bob", public: pub(:bob)}],
        audience: "test",
        allowed_prefixes: ["Demo"],
        unsafe_allow_unsigned: false,
        cluster_cache_ms: 50
      ]
      |> maybe_store(opts[:store], name)
      |> Keyword.merge(get_in(opts, [:env, name]) || [])

    {:ok, _} = call(n, Application, :ensure_all_started, [:hotcode])
    for {k, v} <- env, do: :ok = call(n, Application, :put_env, [:hotcode, k, v])

    # the node's "release": v1 loaded, plus either a TCP listener that outlives every deploy
    # (the `session` release) or a process receiving messages from other nodes (`wire`)
    port =
      case Keyword.get(opts, :release, :session) do
        :session ->
          {:ok, _} = call(n, Hotcode.Fixtures, :bootstrap, [bundles().v1])
          nil

        :wire ->
          {:ok, _} = call(n, Hotcode.Fixtures, :bootstrap_wire, [bundles().wire1])
          :none
      end

    # bootstrap flips the flag for its own loading; production-like again
    :ok = call(n, Application, :put_env, [:hotcode, :unsafe_allow_unsigned, false])
    :ok = call(n, Hotcode.Guard, :reset, [])

    port =
      if port == :none, do: nil, else: call(n, Hotcode.Fixtures, :listener_port, [])

    %{n | port: port, env: env}
  end

  @doc """
  VM arguments of a test node: our code paths, and OTP's overlapping-partition protection off,
  so a test that cuts one link cuts exactly that link (the protection would also drop others).
  """
  def peer_args do
    # a cut link must stay cut until the test heals it (`mesh/1`): no transitive reconnects
    # ... and an rpc to a node we are cut from must not quietly reconnect: silence is what the
    # partition tests measure (`mesh/1` and `Node.connect/1` still connect explicitly)
    Enum.flat_map(:code.get_path(), &[~c"-pa", &1]) ++
      [~c"-kernel", ~c"prevent_overlapping_partitions", ~c"false"] ++
      [~c"-connect_all", ~c"false"] ++
      [~c"-kernel", ~c"dist_auto_connect", ~c"never"]
  end

  defp maybe_store(env, nil, _), do: env
  defp maybe_store(env, dir, name), do: Keyword.put(env, :store_dir, Path.join(dir, "#{name}"))

  @doc "Full mesh over Erlang distribution (peers don't connect to each other by themselves)."
  def mesh(nodes) do
    for a <- nodes, b <- nodes, a.node != b.node do
      true = call(a, Node, :connect, [b.node])
    end

    :ok
  end

  @doc "Runs `mod.fun(args)` on the node (not through distribution)."
  def call(%{peer: peer}, mod, fun, args, timeout \\ 120_000),
    do: :peer.call(peer, mod, fun, args, timeout)

  @doc "A real operator action: `Hotcode.Rollout.deploy_cluster/2`, executed on `coordinator`."
  def deploy(coordinator, envelope, opts \\ []),
    do: call(coordinator, Hotcode.Rollout, :deploy_cluster, [envelope, opts])

  def roll(coordinator, envelope, nodes, opts \\ []),
    do: call(coordinator, Hotcode.Rollout, :roll, [envelope, Enum.map(nodes, & &1.node), opts])

  def rollback(coordinator, envelope),
    do: call(coordinator, Hotcode.Rollout, :rollback_cluster, [envelope])

  def status(coordinator), do: call(coordinator, Hotcode.Rollout, :status_cluster, [])

  @doc "The version each node's loader reports, as `%{node => version}`."
  def versions(coordinator),
    do: Map.new(status(coordinator), fn {n, st} -> {n, st.version} end)

  def stop(%{peer: peer}), do: :peer.stop(peer)

  @doc "Signed rollback statement for the deploy of bundle version `version`."
  def signed_rollback(version, signers \\ [:alice]) do
    Enum.reduce(
      signers,
      Hotcode.Envelope.build_rollback(audience: "test", target_version: version),
      &Hotcode.Envelope.sign(&2, priv(&1))
    )
  end

  # -- clients ------------------------------------------------------------------------

  @doc "Opens a connection to the node's listener (owned by the caller)."
  def connect_to(%{port: port}), do: connect(port)

  @doc """
  Continuous load: one connection per node, each sending `inc` as fast as it is answered.
  `stop_load/1` returns, per node, every reply seen, in order.
  """
  def start_load(nodes) do
    parent = self()

    for n <- nodes do
      {n.name,
       Task.async(fn ->
         sock = connect(n.port)
         loop(sock, parent, [])
       end)}
    end
  end

  defp loop(sock, parent, acc) do
    receive do
      :stop -> {Enum.reverse(acc), open?(sock)}
    after
      0 ->
        :ok = :gen_tcp.send(sock, "inc\n")

        case :gen_tcp.recv(sock, 0, 5_000) do
          {:ok, line} -> loop(sock, parent, [String.trim(line) | acc])
          {:error, reason} -> {Enum.reverse([{:error, reason} | acc]), false}
        end
    end
  end

  defp open?(sock) do
    case :gen_tcp.recv(sock, 0, 0) do
      {:error, :timeout} -> true
      {:ok, _} -> true
      {:error, _} -> false
    end
  end

  def stop_load(load) do
    Map.new(load, fn {name, task} ->
      send(task.pid, :stop)
      {name, Task.await(task, 10_000)}
    end)
  end

  @doc "`count=N` of a reply line."
  def count(line) when is_binary(line) do
    [_, n] = Regex.run(~r/count=(\d+)/, line)
    String.to_integer(n)
  end

  @doc "The code version a reply line came from: v1 replies carry none."
  def code_of(line) do
    case Regex.run(~r/ v(\d+)$/, line) do
      [_, v] -> String.to_integer(v)
      nil -> 1
    end
  end

  @doc """
  The invariant a live deploy must keep: no error, no lost or repeated increment (the counter
  moves by exactly one per reply), and the code version never goes backwards except where
  `allow_back?` says a rollback happened.
  """
  def assert_unbroken(per_node, opts \\ []) do
    for {name, {replies, alive}} <- per_node do
      refute Enum.any?(replies, &match?({:error, _}, &1)),
             "#{name}: a request failed: #{inspect(Enum.filter(replies, &is_tuple/1))}"

      assert alive, "#{name}: connection did not survive"

      assert length(replies) > 20,
             "#{name}: too few requests to mean anything (#{length(replies)})"

      counts = Enum.map(replies, &count/1)
      assert counts == Enum.to_list(1..length(counts)), "#{name}: counter gap or repeat"

      unless opts[:allow_back?] do
        codes = Enum.map(replies, &code_of/1)
        assert codes == Enum.sort(codes), "#{name}: code went backwards"
      end
    end

    :ok
  end

  # -- messages between nodes (the `wire` release) --------------------------------------

  @doc "Starts a process ON `from` that pings every node in `targets` continuously."
  def start_pinger(from, targets),
    do: {from, call(from, Hotcode.WirePinger, :start, [Enum.map(targets, & &1.node)])}

  @doc "Stops it; returns `%{target_node => pings sent}`."
  def stop_pinger({from, pid}), do: call(from, Hotcode.WirePinger, :stop, [pid])

  @doc "What the node's inbox received, in order: `[{n, :old | :new}]`, or `:down` if it died."
  def inbox(node) do
    call(node, GenServer, :call, [Demo.Inbox, :got])
  catch
    _, _ -> :down
  end

  @doc "Total pings sent to each node by all these pingers."
  def sent_to(stops) do
    Enum.reduce(stops, %{}, fn sent, acc -> Map.merge(acc, sent, fn _, a, b -> a + b end) end)
  end
end
