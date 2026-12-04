defmodule Hotcode.VersionedAdoptTest do
  @moduledoc """
  Adding `use Hotcode.Versioned` to a module whose processes are already running, in a hot
  deploy: `vsn: 1` takes the running state as version 1 and keeps it; a higher first version is
  refused before anything is loaded.
  """
  use ExUnit.Case, async: false

  alias Hotcode.Loader

  @sources %{
    v1: "test/fixtures/adopt/v1",
    v2: "test/fixtures/adopt/v2",
    v2_skip: "test/fixtures/adopt/v2_skip"
  }

  setup_all do
    bundles = Map.new(@sources, fn {k, src} -> {k, build(src, k)} end)
    {:ok, bundles: bundles}
  end

  setup do
    reset()
    on_exit(&reset/0)
    :ok
  end

  defp build(src, key), do: Hotcode.Test.build(src, version: "adopt-#{key}").binary

  defp reset do
    Loader.reset()
    :code.purge(Demo.Adopt)
    :code.delete(Demo.Adopt)
    :code.purge(Demo.Adopt)
  end

  defp deploy(bundles, key) do
    {:ok, bundle} = Hotcode.Bundle.unpack(bundles[key])
    Loader.deploy(bundle)
  end

  defp running!(bundles) do
    {:ok, _} = deploy(bundles, :v1)
    {:ok, pid} = apply(Demo.Adopt, :start_link, [41])
    assert GenServer.call(pid, :version) == "adopt-v1"
    pid
  end

  test "a running module adopts `use Hotcode.Versioned, vsn: 1`: state kept, no restart",
       %{bundles: bundles} do
    pid = running!(bundles)

    assert {:ok, report} = deploy(bundles, :v2)
    assert report.processes >= 1
    assert GenServer.call(pid, :version) == "adopt-v2"
    assert GenServer.call(pid, :state) == %{count: 41}
    # GenServer options are passed through `use Hotcode.Versioned`
    assert apply(Demo.Adopt, :child_spec, [1]).restart == :temporary

    # and back: vsn 1 rolls back to the unversioned release with the state untouched
    assert {:ok, _} = Loader.rollback()
    assert GenServer.call(pid, :version) == "adopt-v1"
    assert GenServer.call(pid, :state) == %{count: 41}
  end

  test "adopting at vsn 2 straight away is refused before loading, with a message",
       %{bundles: bundles} do
    pid = running!(bundles)

    assert {:error, {:migration_failed, info}} = deploy(bundles, :v2_skip)
    assert {:unsupported_transition, old, 2} = info.reason
    assert is_integer(old) and old > 0xFFFFFFFF
    assert info.message =~ "Deploy it as vsn: 1 first"
    assert info.code_restored

    assert Process.alive?(pid)
    assert GenServer.call(pid, :version) == "adopt-v1"
    assert GenServer.call(pid, :state) == %{count: 41}
  end
end
