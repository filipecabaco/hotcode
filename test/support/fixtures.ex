defmodule Hotcode.Fixtures do
  @moduledoc false
  alias Hotcode.Bundle

  # key => {source dir, bundle version}
  @sources %{
    v1: {"test/fixtures/session/v1", "1"},
    v2: {"test/fixtures/session/v2", "2"},
    v2_bad: {"test/fixtures/session/v2_bad", "2-bad"},
    v3: {"test/fixtures/session/v3", "3"},
    v2_nodown: {"test/fixtures/session/v2_nodown", "2-nodown"},
    v3_nodown: {"test/fixtures/session/v3_nodown", "3-nodown"},
    v2_noupgrade: {"test/fixtures/session/v2_noupgrade", "2-noupgrade"},
    v2_inner: {"test/fixtures/session/v2_inner", "2-inner"},
    stuck1: {"test/fixtures/stuck/v1", "s1"},
    stuck2: {"test/fixtures/stuck/v2", "s2"},
    plain1: {"test/fixtures/plain/v1", "p1"},
    plain2: {"test/fixtures/plain/v2", "p2"},
    onload: {"test/fixtures/risky/onload", "onload"},
    onload2: {"test/fixtures/risky/onload2", "onload2"},
    facade1: {"test/fixtures/facade/v1", "f1"},
    facade2: {"test/fixtures/facade/v2", "f2"},
    facade_bad: {"test/fixtures/facade/bad", "fbad"},
    appmod: {"test/fixtures/appmod/v1", "app1"},
    appmod2: {"test/fixtures/appmod/v2", "app2"},
    appmod_bad: {"test/fixtures/appmod/bad", "appbad"},
    linger1: {"test/fixtures/linger/v1", "l1"},
    linger2: {"test/fixtures/linger/v2", "l2"},
    combo: {"test/fixtures/combo", "combo"},
    crash1: {"test/fixtures/crash/v1", "c1"},
    crash2: {"test/fixtures/crash/v2", "c2"},
    apptwo1: {"test/fixtures/two/v1", "t1"},
    two_bad: {"test/fixtures/two/bad", "twobad"},
    sup1: {"test/fixtures/sup/v1", "sup1"},
    sup2: {"test/fixtures/sup/v2", "sup2"},
    sup3: {"test/fixtures/sup/v3", "sup3"},
    wire1: {"test/fixtures/wire/v1", "w1"},
    wire2: {"test/fixtures/wire/v2", "w2"},
    wire3: {"test/fixtures/wire/v3", "w3"},
    wire_onestep: {"test/fixtures/wire/onestep", "wx"},
    tab1: {"test/fixtures/tab/v1", "tab1"},
    tab2: {"test/fixtures/tab/v2", "tab2"},
    tab2_nodown: {"test/fixtures/tab/v2_nodown", "tab2-nodown"},
    tab2_bad: {"test/fixtures/tab/v2_bad", "tab2-bad"},
    tab2_failproc: {"test/fixtures/tab/v2_failproc", "tab2-failproc"},
    hosted1: {"test/fixtures/hosted/v1", "h1"},
    hosted2: {"test/fixtures/hosted/v2", "h2"},
    hosted2_bad: {"test/fixtures/hosted/v2_bad", "h2-bad"},
    hosted2_nodown: {"test/fixtures/hosted/v2_nodown", "h2-nodown"}
  }

  @modules [
    Demo.Session,
    Demo.Stuck,
    Demo.Plain,
    Demo.Plain.State,
    Demo.WithOnLoad,
    Demo.AppMod,
    Demo.Sup,
    Demo.Linger,
    Demo.Facade,
    Demo.Fresh,
    Demo.BadLoad,
    Demo.Boom,
    Demo.AppTwo,
    Demo.Inbox,
    Demo.Wire,
    Demo.Tab,
    Demo.Hosted.Consumer,
    Demo.Hosted.Item,
    Demo.Hosted.Handler
  ]

  @doc "Directory holding the compiled beams of an example (built once, in a separate VM)."
  def dir(key), do: release(key).dir

  @doc "The example compiled (once, by an external elixirc): a `Hotcode.Test.Release`."
  def release(key) do
    {src, version} = Map.fetch!(@sources, key)
    Hotcode.Test.build(src, version: version)
  end

  @doc "Packed bundle (binary) for an example."
  def bundle(key), do: release(key).binary

  @doc "All bundles as a map, built once."
  def bundles do
    case :persistent_term.get({__MODULE__, :bundles}, nil) do
      nil ->
        b = Map.new(Map.keys(@sources), &{&1, bundle(&1)})
        :persistent_term.put({__MODULE__, :bundles}, b)
        b

      b ->
        b
    end
  end

  # -- signing ---------------------------------------------------------------

  @doc "Fixed test key pairs (generated once per run)."
  def key(name) do
    case :persistent_term.get({__MODULE__, :key, name}, nil) do
      nil ->
        pair = Hotcode.Trust.generate_key()
        :persistent_term.put({__MODULE__, :key, name}, pair)
        pair

      pair ->
        pair
    end
  end

  def pub(name), do: key(name) |> elem(0) |> Base.encode64()
  def priv(name), do: key(name) |> elem(1)

  @doc "Turns trust ON for the node under test: default-deny, keys alice and bob trusted."
  def trust!(opts \\ []) do
    env = [
      unsafe_allow_unsigned: false,
      trusted_keys: [%{name: "alice", public: pub(:alice)}, %{name: "bob", public: pub(:bob)}],
      audience: "test",
      allowed_prefixes: ["Demo"],
      threshold: Keyword.get(opts, :threshold, 1)
    ]

    for {k, v} <- env, do: Application.put_env(:hotcode, k, v)
    Hotcode.Guard.reset()
    :ok
  end

  def untrust! do
    for k <- [
          :trusted_keys,
          :audience,
          :allowed_prefixes,
          :threshold,
          :store_dir,
          :retain_state,
          :supervision
        ],
        do: Application.delete_env(:hotcode, k)

    Application.put_env(:hotcode, :unsafe_allow_unsigned, true)
    Hotcode.Guard.reset()
    :ok
  end

  @doc "md5 (hex) of a module's beam in an example, as a node running it would report."
  def md5(key, mod) do
    {:ok, {_, md5}} =
      :beam_lib.md5(File.read!(Path.join(dir(key), "Elixir.#{inspect(mod)}.beam")))

    Base.encode16(md5)
  end

  @doc """
  A signed envelope for an example bundle. `:base` maps module names to the md5 the
  node is expected to run now. Options: `:signers` (default `[:alice]`), `:audience`,
  `:now`, `:ttl_ms`, `:force`, `:requires`, `:auto_rollback` (`[after_ms:, attempts:]`, the
  signed deadman policy).
  """
  def signed(key, base, opts \\ []) do
    envelope =
      Hotcode.Envelope.build(bundle(key),
        audience: Keyword.get(opts, :audience, "test"),
        base: base,
        now: Keyword.get(opts, :now, System.os_time(:millisecond)),
        ttl_ms: Keyword.get(opts, :ttl_ms, 900_000),
        force: Keyword.get(opts, :force, false),
        restart_apps: Keyword.get(opts, :restart_apps, []),
        requires: Keyword.get(opts, :requires, []),
        auto_rollback: Keyword.get(opts, :auto_rollback),
        rollout: Keyword.get(opts, :rollout)
      )

    Enum.reduce(
      Keyword.get(opts, :signers, [:alice]),
      envelope,
      &Hotcode.Envelope.sign(&2, priv(&1))
    )
  end

  def unpack!(bin) do
    {:ok, b} = Bundle.unpack(bin)
    b
  end

  # -- tcp client --

  def connect(port) do
    {:ok, s} = :gen_tcp.connect(~c"127.0.0.1", port, [:binary, packet: :line, active: false])
    s
  end

  def ask(sock, cmd) do
    :ok = :gen_tcp.send(sock, cmd <> "\n")
    {:ok, line} = :gen_tcp.recv(sock, 0, 2_000)
    String.trim(line)
  end

  @doc "Runs ON a peer node: loads v1 (as its 'release') and starts an unlinked listener."
  def bootstrap(bundle_binary) do
    Application.put_env(:hotcode, :unsafe_allow_unsigned, true)
    {:ok, bundle} = Hotcode.Bundle.unpack(bundle_binary)
    {:ok, _} = Hotcode.Loader.deploy(bundle, store: false)
    Application.put_env(:hotcode, :unsafe_allow_unsigned, false)
    {:ok, l} = Hotcode.Demo.Listener.start(handler: Demo.Session)
    :persistent_term.put({__MODULE__, :listener}, l)
    {:ok, l}
  end

  @doc "Health-check stand-ins: what a configured `health_check` can return or do."
  def health(result), do: result
  def health_raises, do: raise("the database is on fire")

  @doc "A health check that takes `ms` before answering `result` (a roll that stays busy)."
  def health_after(ms, result) do
    Process.sleep(ms)
    result
  end

  @doc "Runs ON a node: a roll of `envelope` over `nodes` whose health check never ends. Its pid."
  def roll_hanging(envelope, nodes) do
    health = fn _node -> Process.sleep(:infinity) end
    spawn(fn -> Hotcode.Rollout.roll(envelope, nodes, health: health) end)
  end

  @doc """
  A health check that, while the roll waits on it, has a second patch land on `other_node` by
  another path (a direct deploy), then fails: the interleaving of two operators, made exact.
  """
  def deploy_elsewhere_then_fail(other_node, envelope) do
    {:ok, _} = :erpc.call(other_node, Hotcode.Loader, :deploy_binary, [envelope])
    {:error, :unhealthy}
  end

  @doc """
  Runs ON a node: `n` processes ask `Hotcode.Cluster.applied?(version)` at once. Returns
  `{answers, ms}`, the answers and how long the slowest caller waited.
  """
  def concurrent_applied(version, n) do
    t0 = System.monotonic_time(:millisecond)

    answers =
      1..n
      |> Enum.map(fn _ -> Task.async(fn -> Hotcode.Cluster.applied?(version) end) end)
      |> Task.await_many(30_000)

    {answers, System.monotonic_time(:millisecond) - t0}
  end

  @doc """
  Runs ON a node: a process that takes the roll lock (`{Hotcode.Rollout, pid}`, what a roll holds)
  on `nodes` and keeps it until `release_roll_lock/1`. Returns its pid once the lock is held.
  """
  def hold_roll_lock(nodes) do
    me = self()

    pid =
      spawn(fn ->
        true = :global.set_lock({Hotcode.Rollout, self()}, nodes)
        send(me, {:held, self()})

        receive do
          :release -> :global.del_lock({Hotcode.Rollout, self()}, nodes)
        end
      end)

    receive do
      {:held, ^pid} -> pid
    after
      10_000 -> raise "the roll lock was not taken"
    end
  end

  def release_roll_lock(pid) do
    send(pid, :release)
    :ok
  end

  @doc """
  Runs ON a node: lets the roll lock go (`hold_roll_lock/1`) and at once sends `envelope` (a
  signed resume) to `via`, retrying while the lock is busy (for about two seconds). What a person
  racing the undo would do.
  """
  def release_then_resume(holder, envelope, via) do
    send(holder, :release)
    resume_until(envelope, via, 100)
  end

  defp resume_until(envelope, via, tries) do
    case :erpc.call(via, Hotcode.Spread, :resume, [envelope]) do
      {:error, {:busy, :roll_lock}} when tries > 0 ->
        Process.sleep(20)
        resume_until(envelope, via, tries - 1)

      other ->
        other
    end
  end

  @doc "Runs ON a peer node: the `wire` release: v1 loaded and its inbox process running."
  def bootstrap_wire(bundle_binary) do
    Application.put_env(:hotcode, :unsafe_allow_unsigned, true)
    {:ok, bundle} = Hotcode.Bundle.unpack(bundle_binary)
    {:ok, _} = Hotcode.Loader.deploy(bundle, store: false)
    Application.put_env(:hotcode, :unsafe_allow_unsigned, false)
    # not linked to anything: if a deploy crashes it, it stays dead and the test can see that
    GenServer.start(Demo.Inbox, nil, name: Demo.Inbox)
  end

  def listener_port, do: Hotcode.Demo.Listener.port(:persistent_term.get({__MODULE__, :listener}))

  @doc "Wipes demo modules and loader history so tests are independent."
  def reset do
    Hotcode.Loader.reset()

    for m <- @modules do
      :code.purge(m)
      :code.delete(m)
      :code.purge(m)
    end

    :ok
  end
end
