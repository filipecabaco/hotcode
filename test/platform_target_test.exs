defmodule Hotcode.PlatformTargetTest do
  @moduledoc """
  The commands through a platform target (`Hotcode.Target`): the tunnel is opened for the command,
  the release is recorded on the platform after a deploy or a rollback, and a tunnel that cannot
  open is a clean exit 3 in the tool's own words.
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureIO
  import Hotcode.Fixtures

  alias Hotcode.TestCluster

  @moduletag :cluster
  @session "Elixir.Demo.Session"

  defmodule FakePlatform do
    @moduledoc "A platform as a project would add one: reaches a node and records what runs."
    @behaviour Hotcode.Target

    @impl true
    def parse("fake://" <> name), do: {:ok, name}

    @impl true
    def tunnel(_name), do: {:url, Application.fetch_env!(:hotcode, :fake_url)}

    @impl true
    def record(name, version) do
      send(Application.fetch_env!(:hotcode, :fake_owner), {:recorded, name, version})
      :recorded
    end
  end

  setup_all do
    bundles()
    :ok
  end

  setup do
    node = TestCluster.start_one(:plat)
    port = Hotcode.E2E.free_port()
    {:ok, _} = TestCluster.call(node, Hotcode, :serve, [[port: port]])

    dir = Path.join(System.tmp_dir!(), "hc_plat_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    System.put_env("HC_PLAT_KEY", "hotcode-ed25519-private\n" <> Base.encode64(priv(:alice)))
    Application.put_env(:hotcode, :targets, %{"fake" => FakePlatform})
    Application.put_env(:hotcode, :fake_url, "http://127.0.0.1:#{port}")
    Application.put_env(:hotcode, :fake_owner, self())

    on_exit(fn ->
      for k <- [:targets, :fake_url, :fake_owner], do: Application.delete_env(:hotcode, k)
      System.delete_env("HC_PLAT_KEY")
      # the peer is linked to the test process and goes with it
      File.rm_rf(dir)
    end)

    {:ok, node: node, dir: dir}
  end

  # runs a command: {exit, stdout, stderr}
  defp cli(fun) do
    me = self()

    err =
      capture_io(:stderr, fn ->
        out =
          capture_io(fn ->
            send(
              me,
              {:exit,
               try(
                 do:
                   (
                     fun.()
                     :normal
                   ),
                 catch: (:exit, c -> c)
               )}
            )
          end)

        send(me, {:out, out})
      end)

    assert_received {:exit, code}
    assert_received {:out, out}
    {code, out, err}
  end

  defp patch(dir) do
    path = Path.join(dir, "p#{System.unique_integer([:positive])}.hcp")
    File.write!(path, signed(:v2, %{@session => md5(:v1, Demo.Session)}))
    path
  end

  defp version(node), do: TestCluster.call(node, Hotcode.Loader, :status, []).version

  test "deploy and rollback through the platform, which records what runs", %{
    node: node,
    dir: dir
  } do
    {code, out, _} =
      cli(fn ->
        Mix.Tasks.Hotcode.Push.run([patch(dir), "fake://shop", "--key", "env:HC_PLAT_KEY"])
      end)

    assert code == :normal
    assert version(node) == "2"
    assert_received {:recorded, "shop", "2"}
    assert out =~ "recorded release 2 on fake://shop"

    {code, _, _} =
      cli(fn -> Mix.Tasks.Hotcode.Rollback.run(["fake://shop", "--key", "env:HC_PLAT_KEY"]) end)

    assert code == :normal
    assert version(node) == "1"
    assert_received {:recorded, "shop", "1"}
  end

  test "--no-record deploys and records nothing", %{node: node, dir: dir} do
    {code, _, _} =
      cli(fn ->
        Mix.Tasks.Hotcode.Push.run([
          patch(dir),
          "fake://shop",
          "--key",
          "env:HC_PLAT_KEY",
          "--no-record"
        ])
      end)

    assert code == :normal
    assert version(node) == "2"
    refute_received {:recorded, _, _}
  end

  describe "a tunnel that cannot open" do
    setup do
      fake = Path.join(System.tmp_dir!(), "fake_kubectl_#{System.unique_integer([:positive])}")

      File.write!(
        fake,
        "#!/bin/sh\necho 'error: statefulsets.apps \"web\" not found' >&2\nexit 1\n"
      )

      File.chmod!(fake, 0o755)
      System.put_env("HOTCODE_KUBECTL", fake)

      on_exit(fn ->
        System.delete_env("HOTCODE_KUBECTL")
        File.rm(fake)
      end)
    end

    test "is unreachable (exit 3), in kubectl's own words, at once", %{dir: dir} do
      {us, {code, _, err}} =
        :timer.tc(fn ->
          cli(fn ->
            Mix.Tasks.Hotcode.Push.run([
              patch(dir),
              "k8s://shop/statefulset/web",
              "--key",
              "env:HC_PLAT_KEY"
            ])
          end)
        end)

      assert code == {:shutdown, 3}
      assert err =~ ~s|statefulsets.apps "web" not found|
      assert us < 5_000_000
    end
  end

  test "a malformed platform target is a usage error (exit 2)", %{dir: dir} do
    {code, _, err} =
      cli(fn ->
        Mix.Tasks.Hotcode.Push.run([patch(dir), "k8s://shop", "--key", "env:HC_PLAT_KEY"])
      end)

    assert code == {:shutdown, 2}
    assert err =~ "not a valid k8s: target"
  end
end
