defmodule Hotcode.Test.Cluster do
  @moduledoc """
  A real cluster for tests: each node is its own BEAM started with `:peer`, runs `:hotcode`
  configured like production (signed envelopes only, keys generated for the test), and is
  meshed with the others over Erlang distribution. Nodes can run **different versions** of your
  code, which is what a rolling deploy looks like halfway through.

      @moduletag :cluster

      test "v1 and v2 nodes talk to each other" do
        v1 = build("test/releases/v1")
        v2 = build("test/releases/v2")

        cluster =
          Hotcode.Test.Cluster.start([:a, :b],
            release: v1,
            boot: {MyApp.TestBoot, :start, []}
          )

        # b moves to v2 alone: a mixed-version cluster
        Hotcode.Test.Cluster.load(cluster, :b, v2)
        assert %{a: _, b: "test-" <> _} = Hotcode.Test.Cluster.versions(cluster)

        # ... exercise a <-> b ...

        # the real thing: a signed roll across every node
        {:ok, _} = Hotcode.Test.Cluster.deploy(cluster, v2)
      end

  ## What it needs

  The nodes are started with `-name` on `127.0.0.1`, so the machine needs `epmd` (it ships with
  Erlang; `epmd -daemon` starts it, and a node started with a name starts it too). The test VM
  itself does **not** join the cluster (the nodes are driven through their standard I/O), so
  `Hotcode.Rollout` on a node sees exactly the nodes under test. Each node is a full VM: a few
  hundred milliseconds to start, and the test module must be `async: false` (`use Hotcode.Test`).

  Tag these tests (`@moduletag :cluster`) and exclude the tag where distribution is not
  available, for example in `test_helper.exs`:

      cluster? = match?({:ok, _}, Node.start(:"test@127.0.0.1", :longnames))
      ExUnit.start(exclude: if(cluster?, do: [], else: [:cluster]))

  The nodes are linked to the test process: they stop when the test ends, passed or failed.

  ## Code on the nodes

  The nodes get the test VM's code paths, so your compiled application, its deps and Hotcode
  are there; modules defined in a test file (`.exs`) are not. `boot:` must therefore be an
  `{module, function, args}` of compiled code (in `test/support`, for example), and so must
  anything passed to `call/5`.
  """

  alias Hotcode.Test.Release

  defstruct nodes: [], audience: "hotcode-test", keys: %{}

  @type member :: %{name: atom(), node: node(), peer: pid()}
  @type t :: %__MODULE__{nodes: [member()], audience: String.t(), keys: map()}

  @doc """
  Starts one node per name and meshes them. Every node:

    1. starts `:hotcode` with this cluster's keys trusted (`:keys`, default one generated
       key named `"test"`), `audience: "hotcode-test"` and `allowed_prefixes:` (default: the
       first segment of every module of `release:`);
    2. loads `release:` (a `Hotcode.Test.Release`, or `%{name => release}` for nodes that start
       on different versions), its "boot release", unsigned and not persisted;
    3. runs `boot:` (`{m, f, args}`), your application's start for the test.

  Options: `:release`, `:boot`, `:env` (more `:hotcode` env on every node), `:env_by_node`
  (`%{name => env}`), `:audience`, `:allowed_prefixes`, `:keys` (`%{name => {public, private}}`,
  from `Hotcode.Trust.generate_key/0`).
  """
  @spec start([atom()], keyword()) :: t()
  def start(names, opts \\ []) when is_list(names) do
    keys = Keyword.get_lazy(opts, :keys, fn -> %{"test" => Hotcode.Trust.generate_key()} end)
    audience = Keyword.get(opts, :audience, "hotcode-test")
    cluster = %__MODULE__{audience: audience, keys: keys}
    members = Enum.map(names, &start_node(&1, cluster, opts))
    cluster = %{cluster | nodes: members}
    mesh(cluster)
    cluster
  end

  # `name` is an atom the test chose for the node (one atom per node a test starts).
  # sobelow_skip ["DOS.BinToAtom"]
  defp start_node(name, cluster, opts) do
    peer_name = :"hc_#{name}_#{System.unique_integer([:positive])}"

    {:ok, peer, node} =
      case :peer.start_link(%{
             name: peer_name,
             host: ~c"127.0.0.1",
             longnames: true,
             connection: :standard_io,
             args: Enum.flat_map(:code.get_path(), &[~c"-pa", &1])
           }) do
        {:ok, _, _} = ok ->
          ok

        other ->
          raise "Hotcode.Test.Cluster could not start node #{name} (#{inspect(other)}): " <>
                  "the nodes need Erlang distribution on 127.0.0.1, so `epmd` must be able to " <>
                  "run (`epmd -daemon`)"
      end

    member = %{name: name, node: node, peer: peer}
    release = release_for(opts[:release], name)

    prefixes =
      Keyword.get_lazy(opts, :allowed_prefixes, fn -> prefixes(release) end)

    env =
      [
        trusted_keys:
          for(
            {key_name, {pub, _}} <- cluster.keys,
            do: %{name: key_name, public: Base.encode64(pub)}
          ),
        audience: cluster.audience,
        allowed_prefixes: prefixes,
        unsafe_allow_unsigned: false
      ]
      |> Keyword.merge(Keyword.get(opts, :env, []))
      |> Keyword.merge(get_in(opts, [:env_by_node, name]) || [])

    {:ok, _} = call(member, Application, :ensure_all_started, [:hotcode])
    for {k, v} <- env, do: :ok = call(member, Application, :put_env, [:hotcode, k, v])

    if release, do: {:ok, _} = load_member(member, release)
    :ok = call(member, Hotcode.Guard, :reset, [])

    case opts[:boot] do
      nil -> :ok
      {m, f, a} -> call(member, m, f, a)
    end

    member
  end

  defp release_for(nil, _), do: nil
  defp release_for(%Release{} = release, _), do: release
  defp release_for(map, name) when is_map(map), do: Map.get(map, name)

  defp prefixes(nil), do: []

  defp prefixes(%Release{modules: modules}) do
    modules
    |> Enum.map(fn m -> m |> Module.split() |> hd() end)
    |> Enum.uniq()
  end

  @doc "Full mesh over distribution (the nodes do not connect to each other by themselves)."
  @spec mesh(t()) :: :ok
  def mesh(%__MODULE__{nodes: nodes}) do
    for a <- nodes, b <- nodes, a.node != b.node, do: true = call(a, Node, :connect, [b.node])
    :ok
  end

  @doc "The member called `name`."
  @spec member(t(), atom()) :: member()
  def member(%__MODULE__{nodes: nodes}, name),
    do: Enum.find(nodes, &(&1.name == name)) || raise(ArgumentError, "no node #{inspect(name)}")

  @doc """
  Runs `mod.fun(args)` on a node (`name` or a member), through its standard I/O rather than
  distribution. `mod` must be compiled code (not a module of a test file).
  """
  def call(cluster_or_member, name_or_mod, mod_or_fun, fun_or_args, args_or_timeout \\ nil)

  def call(%__MODULE__{} = cluster, name, mod, fun, args),
    do: call(member(cluster, name), mod, fun, args)

  def call(%{peer: peer}, mod, fun, args, timeout),
    do: :peer.call(peer, mod, fun, args, timeout || 120_000)

  @doc """
  Loads `release` on one node, **unsigned** (as its boot release would be), bypassing the
  signature check for that one call: the way to put the cluster on mixed versions.
  """
  @spec load(t(), atom(), Release.t()) :: {:ok, map()} | {:error, term()}
  def load(%__MODULE__{} = cluster, name, %Release{} = release),
    do: load_member(member(cluster, name), release)

  defp load_member(member, %Release{binary: binary}),
    do: call(member, __MODULE__, :__load_unsigned__, [binary])

  @doc false
  # Runs ON a node.
  def __load_unsigned__(binary) do
    {:ok, bundle} = Hotcode.Bundle.unpack(binary)
    before = Application.get_env(:hotcode, :unsafe_allow_unsigned, false)
    Application.put_env(:hotcode, :unsafe_allow_unsigned, true)

    try do
      Hotcode.Loader.deploy(bundle, store: false)
    after
      Application.put_env(:hotcode, :unsafe_allow_unsigned, before)
    end
  end

  @doc """
  A signed envelope for `release`, valid for this cluster. `base:` (what the target nodes must be
  running, `%{"Elixir.Mod" => md5}`) defaults to what node `on:` (default: the first) runs now.
  Other options go to `Hotcode.Envelope.build/2` (`force:`, `requires:`, `auto_rollback:`, ...);
  `signers:` picks keys by name (default: all of them).
  """
  @spec sign(t(), Release.t(), keyword()) :: binary()
  def sign(%__MODULE__{} = cluster, %Release{} = release, opts \\ []) do
    coordinator = coordinator(cluster, opts)

    base =
      Keyword.get_lazy(opts, :base, fn ->
        call(coordinator, __MODULE__, :__base__, [release.modules])
      end)

    envelope =
      Hotcode.Envelope.build(
        release.binary,
        opts
        |> Keyword.drop([:on, :signers, :base])
        |> Keyword.merge(audience: cluster.audience, base: base)
      )

    signers = Keyword.get(opts, :signers, Map.keys(cluster.keys))

    Enum.reduce(signers, envelope, fn signer, acc ->
      {_, priv} = Map.fetch!(cluster.keys, signer)
      Hotcode.Envelope.sign(acc, priv)
    end)
  end

  @doc false
  # Runs ON a node: the md5 it runs for each module (nil: not loaded), the `base` of a statement.
  def __base__(modules) do
    Map.new(modules, fn mod ->
      md5 =
        case :code.is_loaded(mod) do
          false -> nil
          _ -> Base.encode16(mod.module_info(:md5))
        end

      {Atom.to_string(mod), md5}
    end)
  end

  @doc """
  A real operator action: signs `release` (or takes a signed envelope) and runs
  `Hotcode.Rollout.deploy_cluster/2` on node `on:` (default: the first), across every node.
  """
  @spec deploy(t(), Release.t() | binary(), keyword()) :: {:ok, map()} | {:error, term()}
  def deploy(cluster, release_or_envelope, opts \\ [])

  def deploy(%__MODULE__{} = cluster, %Release{} = release, opts),
    do: deploy(cluster, sign(cluster, release, opts), opts)

  def deploy(%__MODULE__{} = cluster, envelope, opts) when is_binary(envelope) do
    rollout_opts = Keyword.drop(opts, [:on, :signers, :base, :force, :requires, :auto_rollback])
    call(coordinator(cluster, opts), Hotcode.Rollout, :deploy_cluster, [envelope, rollout_opts])
  end

  defp coordinator(cluster, opts) do
    case opts[:on] do
      nil -> hd(cluster.nodes)
      name -> member(cluster, name)
    end
  end

  @doc "The version each node's loader reports: `%{name => version}`."
  @spec versions(t()) :: %{atom() => String.t() | nil}
  def versions(%__MODULE__{nodes: nodes}),
    do: Map.new(nodes, &{&1.name, call(&1, Hotcode.Loader, :status, []).version})

  @doc "Stops every node."
  @spec stop(t()) :: :ok
  def stop(%__MODULE__{nodes: nodes}) do
    Enum.each(nodes, fn %{peer: peer} ->
      try do
        :peer.stop(peer)
      catch
        :exit, _ -> :ok
      end
    end)
  end
end
