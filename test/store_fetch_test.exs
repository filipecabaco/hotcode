defmodule Hotcode.StoreFetchTest do
  @moduledoc """
  A node without a durable disk boots the image's code. `store_fetch` hands it, at boot, the
  signed envelopes it should be running; each one is verified like a stored patch.
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog
  import Hotcode.Fixtures

  alias Hotcode.{Loader, Store, TestCluster}

  @session "Elixir.Demo.Session"

  setup_all do
    bundles()
    :ok
  end

  setup do
    bucket = Path.join(System.tmp_dir!(), "hc_bucket_#{System.unique_integer([:positive])}")
    File.mkdir_p!(bucket)
    reset()
    trust!()
    Application.put_env(:hotcode, :store_fetch, {Store, :fetch_dir, [bucket]})

    on_exit(fn ->
      Application.delete_env(:hotcode, :store_fetch)
      Application.delete_env(:hotcode, :fetch_test)
      untrust!()
      reset()
      File.rm_rf(bucket)
    end)

    {:ok, bucket: bucket}
  end

  # a fresh container: the image's code (v1) loaded, nothing else known
  defp boot_image do
    reset()

    for path <- Path.wildcard(Path.join(dir(:v1), "*.beam")) do
      {:ok, {mod, _}} = :beam_lib.md5(File.read!(path))
      {:module, ^mod} = :code.load_binary(mod, String.to_charlist(path), File.read!(path))
    end
  end

  defp vsn, do: Demo.Session.module_info(:attributes)[:vsn]

  defp put(bucket, name, envelope), do: File.write!(Path.join(bucket, name), envelope)

  defp v2, do: signed(:v2, %{@session => md5(:v1, Demo.Session)}, now: 1_000)
  defp v3, do: signed(:v3, %{@session => md5(:v2, Demo.Session)}, now: 2_000)

  test "no store_dir: the fetched envelope is verified and re-applied at boot", %{bucket: b} do
    put(b, "a.hcp", v2())
    boot_image()
    assert [1] = vsn()

    capture_log(fn -> Store.reapply() end)
    assert [2] = vsn()
    assert %{version: "2", history: ["2"]} = Loader.status()
  end

  test "replayed in the statements' order, whatever order the hook returns", %{bucket: b} do
    # file names sort v3 first
    put(b, "1.hcp", v3())
    put(b, "2.hcp", v2())
    boot_image()

    capture_log(fn -> Store.reapply() end)
    assert [3] = vsn()
    assert %{history: ["3", "2"]} = Loader.status()
  end

  test "an envelope the keys do not verify is not applied, nor anything after it", %{bucket: b} do
    put(
      b,
      "1.hcp",
      signed(:v2, %{@session => md5(:v1, Demo.Session)}, now: 1_000, signers: [:mallory])
    )

    put(b, "2.hcp", v3())
    boot_image()

    log = capture_log(fn -> Store.reapply() end)
    assert log =~ "fetched patch fetched #1 rejected"
    assert [1] = vsn()
    assert %{version: nil} = Loader.status()
    # nothing of ours was renamed or removed
    assert length(File.ls!(b)) == 2
  end

  test "a hook that crashes or answers garbage fetches nothing and never stops the boot" do
    Application.put_env(:hotcode, :store_fetch, {Hotcode.StoreFetchTest, :boom, []})
    boot_image()
    log = capture_log(fn -> assert :ok = Store.reapply() end)
    assert log =~ "store_fetch failed"
    assert [1] = vsn()

    Application.put_env(:hotcode, :store_fetch, {Hotcode.StoreFetchTest, :garbage, []})
    log = capture_log(fn -> assert :ok = Store.reapply() end)
    assert log =~ "store_fetch failed"
  end

  def boom, do: raise("bucket unreachable")
  def garbage, do: :what

  test "with a store_dir: fetched envelopes are kept there, and one already there is not applied twice",
       %{bucket: b} do
    dir = Path.join(System.tmp_dir!(), "hc_store_#{System.unique_integer([:positive])}")
    Application.put_env(:hotcode, :store_dir, dir)
    on_exit(fn -> File.rm_rf(dir) end)

    put(b, "2.hcp", v2())
    boot_image()
    capture_log(fn -> Store.reapply() end)
    assert [2] = vsn()
    assert [_] = Path.wildcard(Path.join(dir, "*.hcp"))

    # the next boot: store_dir has it, the bucket too (and v3 now)
    put(b, "3.hcp", v3())
    boot_image()
    capture_log(fn -> Store.reapply() end)
    assert [3] = vsn()
    assert %{history: ["3", "2"]} = Loader.status()
    assert length(Path.wildcard(Path.join(dir, "*.hcp"))) == 2
  end

  describe "a restarted node with an empty disk" do
    @describetag :cluster

    test "boots on the image, replays from the hook, runs the release again", %{bucket: b} do
      # the first life of the node: deployed over the wire, stored on its (ephemeral) disk
      disk = Path.join(System.tmp_dir!(), "hc_disk_#{System.unique_integer([:positive])}")
      on_exit(fn -> File.rm_rf(disk) end)
      [first] = TestCluster.start([:eph], env: %{eph: [store_dir: Path.join(disk, "one")]})
      env = signed(:v2, %{@session => md5(:v1, Demo.Session)})
      assert {:ok, _} = TestCluster.call(first, Loader, :deploy_binary, [env])
      # what CI uploads next to pushing it: the same signed bytes
      put(b, "000001.hcp", env)
      TestCluster.stop(first)

      # the replacement: same image (v1), a new empty disk, the hook
      [second] =
        TestCluster.start([:eph2],
          env: %{
            eph2: [
              store_dir: Path.join(disk, "two"),
              store_fetch: {Store, :fetch_dir, [b]}
            ]
          }
        )

      assert TestCluster.call(second, Loader, :status, []).version == "1"
      assert :ok = TestCluster.call(second, Store, :reapply, [])

      assert %{version: "2", history: ["2", "1"]} = TestCluster.call(second, Loader, :status, [])

      assert TestCluster.call(second, Demo.Session, :module_info, [:md5]) |> Base.encode16() ==
               md5(:v2, Demo.Session)

      assert [_] = Path.wildcard(Path.join([disk, "two", "*.hcp"]))
    end
  end
end
