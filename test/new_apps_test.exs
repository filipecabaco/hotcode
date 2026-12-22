defmodule Hotcode.NewAppsTest do
  @moduledoc "A new dependency with a supervision tree is added to a running node, and removed."
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog
  import Hotcode.Fixtures

  alias Hotcode.{Envelope, Loader, Patch}

  @moduletag :tmp_dir

  setup do
    reset()
    trust!()
    Application.put_env(:hotcode, :allowed_prefixes, ["Na*"])

    on_exit(fn ->
      for app <- [:na_beacon, :na_base] do
        Application.stop(app)
        Application.unload(app)
      end

      Application.delete_env(:hotcode, :allow_new_apps)
      untrust!()
      reset()
    end)
  end

  # a build of one application: compiled, written out, and then unknown to this VM
  defp build(tmp, app, source, props) do
    dir = Path.join(tmp, "#{app}/ebin")
    File.mkdir_p!(dir)

    modules =
      for {mod, bin} <- Code.compile_string(source) do
        File.write!(Path.join(dir, "#{mod}.beam"), bin)
        :code.purge(mod)
        :code.delete(mod)
        mod
      end

    spec = [vsn: ~c"1.0.0", modules: modules, registered: []] ++ props

    File.write!(
      Path.join(dir, "#{app}.app"),
      :io_lib.format("~p.~n", [{:application, app, spec}])
    )

    {app, dir}
  end

  # :na_beacon needs :na_base, so they have to start in that order
  defp beacon(tmp, start \\ "{:ok, Application.get_env(:na_beacon, :start)}") do
    base =
      build(tmp, :na_base, "defmodule NaBase do\n def one, do: 1\nend", applications: [:kernel])

    beacon =
      build(
        tmp,
        :na_beacon,
        """
        defmodule NaBeacon.Application do
          use Application
          def start(_, _), do: Supervisor.start_link([NaBeacon], strategy: :one_for_one)
        end

        defmodule NaBeacon do
          use GenServer
          def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)
          def value, do: GenServer.call(__MODULE__, :value)
          def init(nil), do: #{start}
          def handle_call(:value, _, n), do: {:reply, n + NaBase.one(), n}
        end
        """,
        applications: [:kernel, :stdlib, :elixir, :na_base],
        env: [start: 41],
        mod: {NaBeacon.Application, []}
      )

    [beacon, base]
  end

  # the node runs nothing of them; :na_host is the project that now depends on the beacon
  defp envelope(tmp, apps, opts \\ []) do
    host =
      build(tmp, :na_host, "defmodule NaHost do\n def go, do: NaBeacon.value()\nend",
        applications: [:kernel, :na_beacon]
      )

    node = %{
      "apps" => %{"na_host" => "1.0.0", "kernel" => "1", "stdlib" => "1", "elixir" => "1"},
      "modules" => %{}
    }

    {:ok, bundle, summary} =
      Patch.build(node, [host | apps],
        version: "x",
        add: ["na_beacon", "na_base"],
        allowed_prefixes: ["Na*"]
      )

    bundle
    |> Envelope.build(
      audience: "test",
      base: summary.base,
      add_apps: Keyword.get(opts, :add_apps, summary.new_apps)
    )
    |> Envelope.sign(priv(:alice))
  end

  defp running, do: for({app, _, _} <- Application.started_applications(), do: app)

  test "added and started in dependency order, then removed by a rollback", %{tmp_dir: tmp} do
    Application.put_env(:hotcode, :allow_new_apps, [:na_beacon, :na_base])
    env = envelope(tmp, beacon(tmp))

    assert {:ok, %{new_apps: ["na_base", "na_beacon"]}} = Loader.plan_binary(env)
    refute :na_beacon in running()

    capture_log(fn ->
      assert {:ok, %{new_apps: [:na_base, :na_beacon]}} = Loader.deploy_binary(env)
    end)

    assert :na_beacon in running()
    assert apply(NaHost, :go, []) == 42
    assert Hotcode.Manifest.local()["apps"]["na_beacon"] == "1.0.0"

    capture_log(fn -> assert {:ok, _} = Loader.rollback() end)
    refute :na_beacon in running()
    assert :code.is_loaded(NaBeacon) == false
    assert Application.spec(:na_beacon) == nil
  end

  test "the operator has to allow it", %{tmp_dir: tmp} do
    env = envelope(tmp, beacon(tmp))

    capture_log(fn ->
      assert {:error, {:new_app, _, :not_permitted}} = Loader.deploy_binary(env)
    end)

    assert Application.spec(:na_beacon) == nil
  end

  test "the signers have to name it", %{tmp_dir: tmp} do
    Application.put_env(:hotcode, :allow_new_apps, [:na_beacon, :na_base])
    env = envelope(tmp, beacon(tmp), add_apps: ["na_base"])

    capture_log(fn ->
      assert {:error, {:unsigned_new_apps, ["na_beacon"]}} = Loader.deploy_binary(env)
    end)
  end

  test "an application that fails to start leaves the node as it was", %{tmp_dir: tmp} do
    Application.put_env(:hotcode, :allow_new_apps, [:na_beacon, :na_base])
    env = envelope(tmp, beacon(tmp, "{:stop, :no}"))

    capture_log(fn ->
      assert {:error, {:new_app, "na_beacon", {:start_failed, _}}} = Loader.deploy_binary(env)
    end)

    assert Application.spec(:na_base) == nil
    assert :code.is_loaded(NaHost) == false
    assert %{history: []} = Loader.status()
  end
end
