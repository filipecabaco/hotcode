defmodule Hotcode.StoreTest do
  @moduledoc "A hot patch must not silently vanish when the node restarts."
  use ExUnit.Case, async: false

  import Hotcode.Fixtures

  alias Hotcode.{Loader, Store}

  setup_all do
    bundles()
    :ok
  end

  setup do
    dir = Path.join(System.tmp_dir!(), "hotcode_store_#{System.unique_integer([:positive])}")
    Application.put_env(:hotcode, :store_dir, dir)
    reset()

    on_exit(fn ->
      Application.delete_env(:hotcode, :store_dir)
      File.rm_rf(dir)
      reset()
    end)

    {:ok, dir: dir}
  end

  defp patches(dir),
    do: dir |> File.ls!() |> Enum.filter(&(Path.extname(&1) in [".hcp", ".patch"]))

  # What the code server would do on boot: load the release's beams.
  defp boot_release(key) do
    reset()

    for path <- Path.wildcard(Path.join(dir(key), "*.beam")) do
      {:ok, {mod, _}} = :beam_lib.md5(File.read!(path))
      {:module, ^mod} = :code.load_binary(mod, String.to_charlist(path), File.read!(path))
    end
  end

  defp vsn, do: Demo.Session.module_info(:attributes)[:vsn]

  test "a stored patch is re-applied on top of the old release", %{dir: dir} do
    boot_release(:v1)
    {:ok, report} = Loader.deploy(unpack!(bundles().v2))
    assert report.persisted
    assert [_] = patches(dir)
    assert [2] = vsn()

    # restart from the old release
    boot_release(:v1)
    assert [1] = vsn()
    Store.reapply()
    assert [2] = vsn()
    assert %{version: "2", persisted: true} = Loader.status()
  end

  test "patches replay in order", %{dir: dir} do
    boot_release(:v1)
    {:ok, _} = Loader.deploy(unpack!(bundles().v2))
    {:ok, _} = Loader.deploy(unpack!(bundles().v3))
    assert length(patches(dir)) == 2

    boot_release(:v1)
    Store.reapply()
    assert [3] = vsn()
    assert %{history: ["3", "2"]} = Loader.status()
  end

  test "a patch the new release already contains is harmless", %{dir: dir} do
    boot_release(:v1)
    {:ok, _} = Loader.deploy(unpack!(bundles().v2))

    boot_release(:v2)
    Store.reapply()
    assert [2] = vsn()
    assert [_] = patches(dir)
  end

  test "a patch the release has moved past is discarded, not applied", %{dir: dir} do
    boot_release(:v1)
    {:ok, _} = Loader.deploy(unpack!(bundles().v2))

    # new release ships v3 code: the stored v1->v2 patch must NOT downgrade it
    boot_release(:v3)
    Store.reapply()
    assert [3] = vsn()
    assert patches(dir) == []

    # kept as evidence, renamed so nothing replays it
    assert [_] = Path.wildcard(Path.join(dir, "**/*.rejected-*"))
  end

  test "an image baked after hot deploys contains the stored patches: superseded, not rejected",
       %{dir: dir} do
    boot_release(:v1)
    {:ok, _} = Loader.deploy(unpack!(bundles().v2))
    {:ok, _} = Loader.deploy(unpack!(bundles().v3))

    # the image was rebuilt from the tree that had both patches (what a bake does)
    me = self()
    id = "store-superseded-#{System.unique_integer([:positive])}"

    :telemetry.attach(
      id,
      [:hotcode, :audit],
      fn _, _, meta, _ -> send(me, {:audit, meta}) end,
      nil
    )

    boot_release(:v3)

    log =
      ExUnit.CaptureLog.capture_log(fn -> Store.reapply() end)

    :telemetry.detach(id)

    assert [3] = vsn()
    assert patches(dir) == []
    assert length(Path.wildcard(Path.join(dir, "**/*.superseded-*"))) == 2
    assert Path.wildcard(Path.join(dir, "**/*.rejected-*")) == []
    assert_received {:audit, %{event: :superseded, patches: 2}}
    refute_received {:audit, %{event: :rejected}}
    assert log =~ "already contains stored patch"
    refute log =~ "[error]"
  end

  test "rollback also forgets the persisted patch", %{dir: dir} do
    boot_release(:v1)
    {:ok, _} = Loader.deploy(unpack!(bundles().v2))
    {:ok, _} = Loader.rollback()
    assert patches(dir) == []
  end

  test "without :store_dir the deploy says it is not persisted" do
    Application.delete_env(:hotcode, :store_dir)
    {:ok, report} = Loader.deploy(unpack!(bundles().v1))
    refute report.persisted
  end

  test "boot replay on a node that has not loaded its modules yet still records the previous code" do
    # a dev-style node: the release is only on the code path, nothing loaded yet
    path = String.to_charlist(dir(:plain1))
    true = :code.add_pathz(path)
    on_exit(fn -> :code.del_path(path) end)

    reset()
    {:ok, _} = Loader.deploy(unpack!(bundles().plain2))

    # cold restart: nothing loaded, patch replayed from the store
    reset()
    assert :code.is_loaded(Demo.Plain.State) == false
    Store.reapply()
    assert %{version: "p2"} = Loader.status()

    # a process that started on the patched code...
    {:ok, pid} = apply(Demo.Plain, :start_link, [nil])
    assert %{main: %{label: "default"}} = apply(Demo.Plain, :state, [pid])

    # ...must get its state shaped back when the patch is rolled back
    assert {:ok, %{killed: []}} = Loader.rollback()
    state = apply(Demo.Plain, :state, [pid])
    assert Map.has_key?(state.main, :unused)
    refute Map.has_key?(state.main, :label)
    assert apply(Demo.Plain, :version, [pid]) == "plain-v1"
  end
end
