defmodule Hotcode.Fixtures do
  @moduledoc false
  alias Hotcode.Bundle

  # key => {source dir, bundle version}
  @sources %{
    v1: {"test/fixtures/session/v1", "1"},
    v2: {"test/fixtures/session/v2", "2"},
    v2_bad: {"test/fixtures/session/v2_bad", "2-bad"},
    v3: {"test/fixtures/session/v3", "3"},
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
    sup3: {"test/fixtures/sup/v3", "sup3"}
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
    Demo.AppTwo
  ]

  @doc "Directory holding the compiled beams of an example (built once, in a separate VM)."
  def dir(key) do
    case :persistent_term.get({__MODULE__, key}, nil) do
      nil ->
        {src, _} = Map.fetch!(@sources, key)

        out =
          Path.join(System.tmp_dir!(), "hotcode_fx_#{key}_#{System.unique_integer([:positive])}")

        File.mkdir_p!(out)

        pa =
          :code.get_path()
          |> Enum.map(&to_string/1)
          |> Enum.filter(&String.contains?(&1, "_build"))
          |> Enum.flat_map(&["-pa", &1])

        files = Path.wildcard(Path.join(src, "**/*.ex"))
        {output, 0} = System.cmd("elixirc", pa ++ ["-o", out | files], stderr_to_stdout: true)
        _ = output
        :persistent_term.put({__MODULE__, key}, out)
        out

      out ->
        out
    end
  end

  @doc "Packed bundle (binary) for an example."
  def bundle(key) do
    {_, version} = Map.fetch!(@sources, key)
    {:ok, bin} = Bundle.build_from_beams(dir(key), version)
    bin
  end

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
  `:now`, `:ttl_ms`, `:force`.
  """
  def signed(key, base, opts \\ []) do
    envelope =
      Hotcode.Envelope.build(bundle(key),
        audience: Keyword.get(opts, :audience, "test"),
        base: base,
        now: Keyword.get(opts, :now, System.os_time(:millisecond)),
        ttl_ms: Keyword.get(opts, :ttl_ms, 900_000),
        force: Keyword.get(opts, :force, false),
        restart_apps: Keyword.get(opts, :restart_apps, [])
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
