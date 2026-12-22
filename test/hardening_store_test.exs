defmodule Hotcode.HardeningStoreTest do
  @moduledoc """
  Regression tests for the boot replay finding of the security review (Y3): what `store_fetch`
  returns must never make the node give up its local `store_dir`, and the files read at boot
  are bounded regular files.
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog
  import Hotcode.Fixtures

  alias Hotcode.{Loader, Store}

  @session "Elixir.Demo.Session"

  setup_all do
    bundles()
    :ok
  end

  defp boot_image do
    reset()

    for path <- Path.wildcard(Path.join(dir(:v1), "*.beam")) do
      {:ok, {mod, _}} = :beam_lib.md5(File.read!(path))
      {:module, ^mod} = :code.load_binary(mod, String.to_charlist(path), File.read!(path))
    end
  end

  defp vsn, do: Demo.Session.module_info(:attributes)[:vsn]

  setup do
    tag = System.unique_integer([:positive])
    store = Path.join(System.tmp_dir!(), "hc_y_store_#{tag}")
    bucket = Path.join(System.tmp_dir!(), "hc_y_bucket_#{tag}")
    File.mkdir_p!(bucket)
    reset()
    trust!()
    boot_image()

    on_exit(fn ->
      Application.delete_env(:hotcode, :store_fetch)
      Application.delete_env(:hotcode, :max_envelope_bytes)
      untrust!()
      reset()
      File.rm_rf(store)
      File.rm_rf(bucket)
    end)

    {:ok, store: store, bucket: bucket}
  end

  defp local_patches(store), do: Path.wildcard(Path.join(store, "*.hcp"))

  test "an unsigned fetched envelope claiming a low seq does not discard the local store",
       %{store: store, bucket: bucket} do
    Application.put_env(:hotcode, :store_dir, store)
    fix = signed(:v2, %{@session => md5(:v1, Demo.Session)})
    assert {:ok, _} = Loader.deploy_binary(fix)
    assert [_] = local_patches(store)

    junk = signed(:v2, %{@session => md5(:v1, Demo.Session)}, now: 1, signers: [:mallory])
    File.write!(Path.join(bucket, "zzz.hcp"), junk)
    Application.put_env(:hotcode, :store_fetch, {Store, :fetch_dir, [bucket]})

    boot_image()
    log = capture_log(fn -> Store.reapply() end)

    assert log =~ "fetched patch fetched #1 rejected"
    assert [2] = vsn()
    assert [_] = local_patches(store)
    assert Path.wildcard(Path.join(store, "*.rejected-*")) == []
  end

  test "the same envelope twice in the fetch source is applied once, and the local store stays",
       %{store: store, bucket: bucket} do
    now = System.os_time(:millisecond)
    v2 = signed(:v2, %{@session => md5(:v1, Demo.Session)}, now: now - 10_000)
    File.write!(Path.join(bucket, "000001.hcp"), v2)
    File.write!(Path.join(bucket, "r2.hcp"), v2)

    Application.put_env(:hotcode, :store_dir, store)
    assert {:ok, _} = Loader.deploy_binary(v2)
    v3 = signed(:v3, %{@session => md5(:v2, Demo.Session)}, now: now - 5_000)
    assert {:ok, _} = Loader.deploy_binary(v3)
    # the local copy of v2 is gone (a fresh volume that only has v3)
    [first | _] = Enum.sort(local_patches(store))
    File.rm!(first)

    Application.put_env(:hotcode, :store_fetch, {Store, :fetch_dir, [bucket]})
    boot_image()
    log = capture_log(fn -> Store.reapply() end)

    refute log =~ "out_of_order"
    refute log =~ "rejected"
    assert [3] = vsn()
    assert Path.wildcard(Path.join(store, "*.rejected-*")) == []
  end

  test "two different fetched envelopes claiming one seq: the second is refused and reported",
       %{bucket: bucket} do
    now = System.os_time(:millisecond) - 10_000
    a = signed(:v2, %{@session => md5(:v1, Demo.Session)}, now: now)
    b = signed(:v2, %{@session => md5(:v1, Demo.Session)}, now: now, force: true)
    assert a != b
    File.write!(Path.join(bucket, "a.hcp"), a)
    File.write!(Path.join(bucket, "b.hcp"), b)
    Application.put_env(:hotcode, :store_fetch, {Store, :fetch_dir, [bucket]})

    log = capture_log(fn -> Store.reapply() end)
    assert log =~ "fetched patch fetched #2 rejected ({:seq_conflict, #{now}})"
    assert [2] = vsn()
  end

  test "a fetched envelope that no longer fits is skipped alone; later ones still apply",
       %{store: store, bucket: bucket} do
    # local: v2 applied and stored; the fetched ones are signed after it
    Application.put_env(:hotcode, :store_dir, store)
    assert {:ok, _} = Loader.deploy_binary(signed(:v2, %{@session => md5(:v1, Demo.Session)}))

    now = System.os_time(:millisecond) + 10_000
    # fetched: a patch built for some other base (never fits), then v3 on top of v2
    File.write!(
      Path.join(bucket, "a.hcp"),
      signed(:v3, %{@session => "00000000000000000000000000000000"}, now: now + 1)
    )

    File.write!(
      Path.join(bucket, "b.hcp"),
      signed(:v3, %{@session => md5(:v2, Demo.Session)}, now: now + 2)
    )

    Application.put_env(:hotcode, :store_fetch, {Store, :fetch_dir, [bucket]})
    boot_image()
    log = capture_log(fn -> Store.reapply() end)

    assert log =~ "fetched patch fetched #1 rejected"
    assert [3] = vsn()
    assert Path.wildcard(Path.join(store, "*.rejected-*")) == []
  end

  test "fetch_dir skips symlinks, FIFOs and files above the size cap", %{bucket: bucket} do
    good = signed(:v2, %{@session => md5(:v1, Demo.Session)})
    File.write!(Path.join(bucket, "b_good.hcp"), good)
    :ok = File.ln_s("/dev/zero", Path.join(bucket, "a_zero.hcp"))
    :ok = File.ln_s(Path.join(bucket, "b_good.hcp"), Path.join(bucket, "c_link.hcp"))
    {_, 0} = System.cmd("mkfifo", [Path.join(bucket, "d_fifo.hcp")])

    task = Task.async(fn -> Store.fetch_dir(bucket) end)
    assert {:ok, {:ok, [^good]}} = Task.yield(task, 5_000)

    Application.put_env(:hotcode, :max_envelope_bytes, byte_size(good) - 1)
    assert {:ok, []} = Store.fetch_dir(bucket)
  end

  test "a symlink in store_dir is neither listed nor replayed", %{store: store} do
    Application.put_env(:hotcode, :store_dir, store)
    File.mkdir_p!(store)
    :ok = File.ln_s("/dev/zero", Path.join(store, "000001.hcp"))

    task = Task.async(fn -> {Store.stored(), capture_log(fn -> Store.reapply() end)} end)
    assert {:ok, {{:ok, []}, _log}} = Task.yield(task, 5_000)
    assert [1] = vsn()
  end

  test "rolling back a patch the store never got leaves the earlier one on disk",
       %{store: store} do
    Application.put_env(:hotcode, :store_dir, store)
    assert {:ok, _} = Loader.deploy_binary(signed(:v2, %{@session => md5(:v1, Demo.Session)}))
    assert [first] = local_patches(store)

    # the next patch goes live but cannot be written (a directory sits where its file would go)
    blocker = Path.join(store, "000002.hcp.tmp")
    File.mkdir_p!(blocker)

    capture_log(fn ->
      assert {:ok, %{persisted: false}} =
               Loader.deploy_binary(signed(:v3, %{@session => md5(:v2, Demo.Session)}))
    end)

    File.rmdir!(blocker)

    assert {:ok, _} = Loader.rollback()
    assert [2] = vsn()
    assert local_patches(store) == [first]

    boot_image()
    capture_log(fn -> Store.reapply() end)
    assert [2] = vsn()
  end

  test "rolling back after a restart removes that patch's file and no other", %{store: store} do
    Application.put_env(:hotcode, :store_dir, store)
    assert {:ok, _} = Loader.deploy_binary(signed(:v2, %{@session => md5(:v1, Demo.Session)}))
    assert [first] = local_patches(store)
    assert {:ok, _} = Loader.deploy_binary(signed(:v3, %{@session => md5(:v2, Demo.Session)}))

    boot_image()
    capture_log(fn -> Store.reapply() end)
    assert [3] = vsn()

    assert {:ok, _} = Loader.rollback()
    assert local_patches(store) == [first]
  end

  test "an older fetched patch kept in store_dir still replays when the fetch source is gone",
       %{store: store, bucket: bucket} do
    Application.put_env(:hotcode, :store_dir, store)
    File.mkdir_p!(store)
    now = System.os_time(:millisecond) + 10_000

    v3 = signed(:v3, %{@session => md5(:v2, Demo.Session)}, now: now + 2)
    File.write!(Path.join(store, "000001.hcp"), v3)

    v2 = signed(:v2, %{@session => md5(:v1, Demo.Session)}, now: now + 1)
    File.write!(Path.join(bucket, "a.hcp"), v2)
    Application.put_env(:hotcode, :store_fetch, {Store, :fetch_dir, [bucket]})

    boot_image()
    capture_log(fn -> Store.reapply() end)
    assert [3] = vsn()

    Application.delete_env(:hotcode, :store_fetch)
    boot_image()
    log = capture_log(fn -> Store.reapply() end)

    refute log =~ "out_of_order"
    assert [3] = vsn()
    assert [_, _] = local_patches(store)
  end
end
