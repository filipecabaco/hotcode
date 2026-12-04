defmodule Hotcode.AppModulesTest do
  @moduledoc """
  A hot deploy does not change the `.app` file: `Application.spec(app, :modules)` misses the
  modules a patch adds. `Hotcode.Loader.modules/1` and the hook payloads (`new`, `removed`,
  `unloaded`) let a registry built from that list be rebuilt.
  """
  use ExUnit.Case, async: false

  alias Hotcode.Loader

  defmodule Recorder do
    @moduledoc false
    @behaviour Hotcode.Hook
    alias Hotcode.Loader

    @impl true
    # Loader.modules/1 inside a hook (which runs in the loader process) must not deadlock
    def after_deploy(report),
      do: send(:app_modules_test, {:after_deploy, report, Loader.modules(:hotcode)})

    @impl true
    def after_rollback(report), do: send(:app_modules_test, {:after_rollback, report})
  end

  @mods [Demo.Remote.Target, Demo.Remote.Caller]

  setup do
    reset()
    Process.register(self(), :app_modules_test)
    Application.put_env(:hotcode, :hooks, [Recorder])

    on_exit(fn ->
      Application.delete_env(:hotcode, :hooks)
      reset()
    end)

    :ok
  end

  defp reset do
    Loader.reset()

    for m <- @mods do
      :code.purge(m)
      :code.delete(m)
      :code.purge(m)
    end
  end

  defp bundle(opts) do
    dir = Hotcode.Test.build("test/fixtures/crossnode/v1", version: "mods").dir
    {:ok, bin} = Hotcode.Bundle.build_from_beams(dir, Keyword.fetch!(opts, :version), opts)
    {:ok, bundle} = Hotcode.Bundle.unpack(bin)
    bundle
  end

  test "modules a patch adds are listed for their application, and dropped again" do
    apps = Map.new(@mods, &{&1, :hotcode})
    assert {:ok, _} = Loader.deploy(bundle(version: "add", apps: apps))

    # the .app list does not change...
    refute Demo.Remote.Target in Application.spec(:hotcode, :modules)
    refute Demo.Remote.Target in elem(:application.get_key(:hotcode, :modules), 1)
    # ...this one does
    mods = Loader.modules(:hotcode)
    assert Demo.Remote.Target in mods and Demo.Remote.Caller in mods
    assert Hotcode.Loader in mods
    refute Demo.Remote.Target in Loader.modules(:kernel)

    assert_receive {:after_deploy, report, seen_by_hook}
    assert report.new == Enum.sort(@mods)
    assert Demo.Remote.Target in seen_by_hook
    assert report.removed == []

    # a patch that removes a module
    assert {:ok, _} =
             Loader.deploy(
               bundle(version: "remove", apps: apps, removed: [Demo.Remote.Caller])
               |> Map.update!(:modules, &Map.delete(&1, Demo.Remote.Caller))
             )

    assert_receive {:after_deploy, %{removed: [Demo.Remote.Caller], new: []}, seen_by_hook}
    refute Demo.Remote.Caller in seen_by_hook
    refute Demo.Remote.Caller in Loader.modules(:hotcode)
    assert Demo.Remote.Target in Loader.modules(:hotcode)

    # undoing both: the added modules are unloaded and forgotten
    assert {:ok, _} = Loader.rollback()
    assert_receive {:after_rollback, %{unloaded: []}}
    assert Demo.Remote.Caller in Loader.modules(:hotcode)

    assert {:ok, _} = Loader.rollback()
    assert_receive {:after_rollback, %{unloaded: unloaded}}
    assert unloaded == Enum.sort(@mods)
    refute Demo.Remote.Target in Loader.modules(:hotcode)
  end
end
