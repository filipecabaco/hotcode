defmodule Hotcode.RemovedAppsTest do
  @moduledoc "A dependency the project no longer has is taken off a running node, or kept with a reason."
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog
  import Hotcode.Fixtures

  alias Hotcode.{Envelope, Loader, Manifest, Patch, RemovedApps}

  @moduletag :tmp_dir
  @apps [:ra_host, :ra_lib, :ra_base]

  setup do
    reset()
    trust!()
    Application.put_env(:hotcode, :allowed_prefixes, ["RaHost"])
    Application.put_env(:hotcode, :sync_deps, :signed)

    on_exit(fn ->
      capture_log(fn ->
        for app <- @apps, do: forget(app)
        Application.delete_env(:hotcode, :sync_deps)
        untrust!()
        reset()
      end)
    end)
  end

  defp forget(app) do
    modules = Application.spec(app, :modules) || []
    Application.stop(app)
    Application.unload(app)
    drop(modules ++ [RaHost, RaLib, RaLib.App, RaLib.Shape, RaBase, RaLib.Proto.RaHost.Thing])
  end

  defp drop(modules) do
    for mod <- modules, op <- [:purge, :delete, :purge], do: apply(:code, op, [mod])
  end

  # a build of one application, written out and unknown to this VM
  defp build(tmp, app, source, props) do
    dir = Path.join(tmp, "#{app}/ebin")
    File.rm_rf!(dir)
    File.mkdir_p!(dir)

    {built, _} = ExUnit.CaptureIO.with_io(:stderr, fn -> Code.compile_string(source) end)
    for {mod, bin} <- built, do: File.write!(Path.join(dir, "#{mod}.beam"), bin)
    modules = for {mod, _} <- built, do: mod
    drop(modules)

    spec =
      Keyword.merge([vsn: ~c"1.0.0", modules: modules, registered: []], props)

    File.write!(
      Path.join(dir, "#{app}.app"),
      :io_lib.format("~p.~n", [{:application, app, spec}])
    )

    {app, dir}
  end

  defp libraries(tmp) do
    base =
      build(tmp, :ra_base, "defmodule RaBase, do: def(one, do: 1)", applications: [:kernel])

    lib =
      build(
        tmp,
        :ra_lib,
        """
        defmodule RaLib.App do
          use Application
          def start(_, _), do: Supervisor.start_link([RaLib], strategy: :one_for_one)
        end

        defmodule RaLib.Shape, do: defstruct([:a])
        defprotocol RaLib.Proto, do: def(v(x))

        defmodule RaLib do
          use GenServer
          def start_link(opts), do: GenServer.start_link(__MODULE__, nil, opts ++ [name: __MODULE__])
          def value, do: GenServer.call(__MODULE__, :value)
          def init(nil), do: {:ok, Application.get_env(:ra_lib, :start) + RaBase.one()}
          def handle_call(:value, _, n), do: {:reply, n, n}
        end
        """,
        applications: [:kernel, :stdlib, :elixir, :ra_base],
        env: [start: 41],
        mod: {RaLib.App, []}
      )

    [base, lib]
  end

  @uses "defmodule RaHost, do: def(go, do: RaLib.value())"
  @free "defmodule RaHost, do: def(go, do: :alone)"

  # the node runs the host and its libraries, as a release with them would
  defp node_with_libraries(tmp, host \\ @uses) do
    libs = libraries(tmp)
    host = build(tmp, :ra_host, host, applications: [:kernel, :elixir, :ra_lib])
    for {_, dir} <- [host | libs], do: Code.prepend_path(dir)
    on_exit(fn -> for {_, dir} <- [host | libs], do: Code.delete_path(dir) end)
    {:ok, _} = Application.ensure_all_started(:ra_host)

    for {app, _} <- [host | libs],
        mod <- Application.spec(app, :modules),
        do: Code.ensure_loaded!(mod)

    :ok
  end

  # the project's build after `mix.exs` lost the libraries
  defp envelope(tmp, source, opts \\ []) do
    {_, dir} = build(Path.join(tmp, "new"), :ra_host, source, applications: [:kernel, :elixir])
    # building it unloaded what the node runs
    if opts[:reload] != false, do: Code.ensure_loaded!(RaHost)
    node = scoped()

    {:ok, bundle, summary} =
      Patch.build(node, [ra_host: dir],
        version: Keyword.get(opts, :version, "x"),
        remove: true,
        own: ["ra_host"],
        allowed_prefixes: ["RaHost"]
      )

    bundle
    |> Envelope.build(
      audience: "test",
      base: summary.base,
      remove_apps: Keyword.get(opts, :remove_apps, summary.remove_apps)
    )
    |> Envelope.sign(priv(:alice))
  end

  # this VM runs much more than the pretended node
  defp scoped do
    names = Enum.map(@apps, &Atom.to_string/1)

    Manifest.local()
    |> Map.update!("apps", &Map.take(&1, names ++ ["kernel", "stdlib", "elixir"]))
    |> Map.update!("modules", &Map.filter(&1, fn {_, m} -> m["app"] in names end))
  end

  defp deploy(env) do
    {result, log} = with_log(fn -> Loader.deploy_binary(env) end)
    {result, log}
  end

  defp running, do: for({app, _, _} <- Application.started_applications(), do: app)

  test "stopped, unloaded and purged once the new code is live; a rollback brings it back", %{
    tmp_dir: tmp
  } do
    node_with_libraries(tmp)
    assert apply(RaHost, :go, []) == 42
    # changed while it ran: a rollback must not go back to what the .app file says
    Application.put_env(:ra_lib, :start, 99)
    env = envelope(tmp, @free)

    assert {:ok, %{remove_apps: ["ra_base", "ra_lib"]}} = Loader.plan_binary(env)

    assert {:ok, %{remove_apps: ["ra_base \"1.0.0\"", "ra_lib \"1.0.0\""]}} =
             Envelope.describe(env)

    assert {{:ok, %{removed_apps: [:ra_lib, :ra_base], kept_apps: kept}}, _} = deploy(env)
    assert kept == %{}
    assert apply(RaHost, :go, []) == :alone
    assert Process.whereis(RaLib) == nil
    for mod <- [RaLib, RaLib.App, RaBase], do: assert(:code.is_loaded(mod) == false)

    manifest = Manifest.local()
    refute is_map_key(manifest["apps"], "ra_lib")
    refute is_map_key(manifest["requires"], "ra_lib")
    refute is_map_key(manifest["modules"], "Elixir.RaBase")
    assert %{dependencies: %{removed: [:ra_base, :ra_lib], kept: %{}}} = Loader.status()

    # the host's own .app file still lists it: restarting the host has to work
    assert RemovedApps.removed?(:ra_lib)
    assert Application.spec(:ra_base) == nil

    capture_log(fn ->
      :ok = Application.stop(:ra_host)
      assert {:ok, _} = Application.ensure_all_started(:ra_host)
    end)

    capture_log(fn ->
      assert {:ok, %{restored_apps: [:ra_lib, :ra_base], not_started_apps: []}} =
               Loader.rollback()
    end)

    assert :ra_lib in running() and :ra_base in running()
    refute RemovedApps.removed?(:ra_lib)
    assert apply(RaHost, :go, []) == 100
    assert %{dependencies: %{removed: []}} = Loader.status()
  end

  test "a module that still names it keeps it, and what it needs; the deploy goes on", %{
    tmp_dir: tmp
  } do
    node_with_libraries(tmp)
    env = envelope(tmp, "defmodule RaHost, do: def(go, do: {:still, apply(RaLib, :value, [])})")

    assert {{:ok, %{removed_apps: [], kept_apps: kept}}, log} = deploy(env)
    assert kept["ra_lib"] == "RaHost still refers to it"
    assert kept["ra_base"] =~ "refer" or kept["ra_base"] =~ "ra_lib, which stays, needs it"
    assert log =~ "kept application ra_lib"
    assert apply(RaHost, :go, []) == {:still, 42}
    assert %{dependencies: %{kept: ^kept}, version: "x"} = Loader.status()

    # asked and answered: nothing left to deploy
    dir = Path.join(tmp, "new/ra_host/ebin")
    assert :no_changes = Patch.build(scoped(), [ra_host: dir], version: "y", remove: true)
  end

  test "configuration that names it keeps it", %{tmp_dir: tmp} do
    node_with_libraries(tmp)
    Application.put_env(:ra_host, :adapter, one: [{RaLib, []}])

    assert {{:ok, %{kept_apps: %{"ra_lib" => why}}}, _} = deploy(envelope(tmp, @free))
    assert why == "config :ra_host, :adapter names it"
    assert RaLib.value() == 42
  end

  test "a process another application started from it keeps it", %{tmp_dir: tmp} do
    node_with_libraries(tmp)
    {:ok, pid} = GenServer.start(RaLib, nil)

    assert {{:ok, %{kept_apps: %{"ra_lib" => why}}}, _} = deploy(envelope(tmp, @free))
    assert why =~ "a process of"
    assert why =~ "runs RaLib"
    assert Process.alive?(pid)
    GenServer.stop(pid)
  end

  test "a process that is running its code: everything is started again", %{tmp_dir: tmp} do
    node_with_libraries(tmp)
    drop([RaBase])

    loop =
      "defmodule RaBase do\n def one, do: 1\n def loop, do: receive(do: (:stop -> one()))\nend"

    build(tmp, :ra_base, loop, applications: [:kernel])
    Code.ensure_loaded!(RaBase)
    # not started by a behaviour: only its stack shows it
    pid = spawn(RaBase, :loop, [])

    assert {{:ok, %{removed_apps: [], kept_apps: kept}}, _} = deploy(envelope(tmp, @free))
    assert %{"ra_base" => "a process still runs its code", "ra_lib" => _} = kept
    assert RaLib.value() == 42
    assert Process.alive?(pid)
    send(pid, :stop)
  end

  test "the operator allows it, and only the version the signers saw", %{tmp_dir: tmp} do
    node_with_libraries(tmp)

    env =
      envelope(tmp, @free, remove_apps: %{"ra_lib" => "0.9.0", "kernel" => "1", "nope" => "1"})

    assert {{:ok, %{kept_apps: kept}}, _} = deploy(env)
    assert kept["ra_lib"] == "the node runs 1.0.0, not 0.9.0"
    assert kept["kernel"] =~ "the runtime needs it"
    refute is_map_key(kept, "nope")
    assert RaLib.value() == 42

    Application.delete_env(:hotcode, :sync_deps)
    # nothing is even asked of a node that does not allow it
    dir = Path.join(tmp, "new/ra_host/ebin")
    assert :no_changes = Patch.build(scoped(), [ra_host: dir], version: "y", remove: true)

    {:ok, bundle} = Hotcode.Bundle.build([], "y")

    env =
      bundle
      |> Envelope.build(audience: "test", remove_apps: %{"ra_lib" => "1.0.0"})
      |> Envelope.sign(priv(:alice))

    assert {{:ok, %{kept_apps: %{"ra_lib" => why}}}, _} = deploy(env)
    assert why =~ "sync_deps"
    assert RaLib.value() == 42
  end

  test "the implementations it leaves behind do not keep it", %{tmp_dir: tmp} do
    thing = """
    defmodule RaHost.Thing, do: defstruct([:x])
    defimpl RaLib.Proto, for: RaHost.Thing, do: def(v(_), do: 1)
    """

    # compiled where RaLib.Proto exists
    libs = libraries(tmp)
    for {_, dir} <- libs, do: Code.prepend_path(dir)
    node_with_libraries_and(tmp, libs, thing)
    on_exit(fn -> drop([RaHost.Thing]) end)

    assert {{:ok, %{removed_apps: [:ra_lib, :ra_base]}}, _} = deploy(envelope(tmp, @free))
  end

  defp node_with_libraries_and(tmp, libs, more) do
    host = build(tmp, :ra_host, @uses <> "\n" <> more, applications: [:kernel, :elixir, :ra_lib])
    Code.prepend_path(elem(host, 1))
    on_exit(fn -> for {_, dir} <- [host | libs], do: Code.delete_path(dir) end)
    {:ok, _} = Application.ensure_all_started(:ra_host)

    for {app, _} <- [host | libs],
        mod <- Application.spec(app, :modules),
        do: Code.ensure_loaded!(mod)
  end

  test "a removed dependency can be added again, whatever its prefix, but takes no module's name",
       %{tmp_dir: tmp} do
    node_with_libraries(tmp)
    assert {{:ok, %{removed_apps: [_, _]}}, _} = deploy(envelope(tmp, @free))

    libs = libraries(Path.join(tmp, "again"))
    host = {:ra_host, Path.join(tmp, "ra_host/ebin")}
    dirs = [host | libs]
    opts = [version: "back", add: ["ra_lib", "ra_base"], allowed_prefixes: ["RaHost"]]
    {:ok, bundle, summary} = Patch.build(scoped(), dirs, opts)
    assert summary.new_apps == ["ra_base", "ra_lib"]

    # without the setting on the node the prefix decides, as ever
    assert {:error, {:dependencies, _}} =
             Patch.build(Map.put(scoped(), "sync_deps", false), dirs, opts)

    env =
      bundle
      |> Envelope.build(audience: "test", base: summary.base, add_apps: summary.new_apps)
      |> Envelope.sign(priv(:alice))

    # somebody else's module of that name is never replaced
    {:module, _, _, _} = Module.create(RaBase, nil, Macro.Env.location(__ENV__))
    assert {{:error, {:policy_denied, [RaBase]}}, _} = deploy(env)
    drop([RaBase])

    assert {{:ok, %{new_apps: [:ra_base, :ra_lib]}}, _} = deploy(env)
    refute RemovedApps.removed?(:ra_lib)
    assert apply(RaHost, :go, []) == 42

    # and off again: the placeholder is back for the host
    capture_log(fn -> assert {:ok, _} = Loader.rollback() end)
    assert RemovedApps.removed?(:ra_lib)
    assert apply(RaHost, :go, []) == :alone
  end
end
