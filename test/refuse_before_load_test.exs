defmodule Hotcode.RefuseBeforeLoadTest do
  @moduledoc """
  A release the node refuses must never have been live. Everything that can refuse it without
  loading it (a table chain with a hole, a `Hotcode.Versioned` chain without its downgrade, a
  migration that raises on the live state) is checked while every process still runs the old
  code: the loader never loads the refused modules, so no process, suspended or not, can run
  them even for a moment.

  The loader's own calls to `:code` are traced: a refused release must not appear in any of them.
  """
  use ExUnit.Case, async: false

  import Hotcode.Fixtures

  alias Hotcode.{Loader, Table}
  alias Hotcode.Demo.Listener

  @moduletag timeout: 120_000

  setup_all do
    bundles()
    :ok
  end

  setup do
    reset()
    :ets.delete_all_objects(Hotcode.Tables)

    on_exit(fn ->
      Table.drop(:demo_tab)
      reset()
    end)

    :ok
  end

  # {result of fun, modules the loader loaded (for real) while it ran}
  defp loads_during(fun) do
    loader = Process.whereis(Loader)
    :erlang.trace_pattern({:code, :finish_loading, 1}, true, [:global])
    :erlang.trace_pattern({:code, :load_binary, 3}, true, [:global])
    :erlang.trace(loader, true, [:call])

    result =
      try do
        fun.()
      after
        :erlang.trace(loader, false, [:call])
        :erlang.trace_pattern({:code, :finish_loading, 1}, false, [:global])
        :erlang.trace_pattern({:code, :load_binary, 3}, false, [:global])
      end

    ref = :erlang.trace_delivered(loader)
    assert_receive {:trace_delivered, ^loader, ^ref}, 5_000
    {result, collect(loader, [])}
  end

  defp collect(loader, acc) do
    receive do
      {:trace, ^loader, :call, {:code, :finish_loading, [{:"$prepared$", prepared}]}} ->
        collect(loader, acc ++ Enum.map(prepared, &elem(&1, 0)))

      {:trace, ^loader, :call, {:code, :load_binary, [mod | _]}} ->
        collect(loader, acc ++ [mod])
    after
      0 -> acc
    end
  end

  defp demo_loads(mods), do: Enum.filter(mods, &String.starts_with?(inspect(&1), "Demo."))

  defp table_owner do
    {:ok, _} = Loader.deploy(unpack!(bundles().tab1))
    parent = self()

    owner =
      spawn(fn ->
        {:ok, _} = Demo.Tab.create()
        Demo.Tab.put(:a, 1)
        send(parent, :ready)
        receive do: (:stop -> :ok)
      end)

    assert_receive :ready
    on_exit(fn -> send(owner, :stop) end)
  end

  defp sessions do
    {:ok, _} = Loader.deploy(unpack!(bundles().v1))
    {:ok, l} = Listener.start_link(handler: Demo.Session)
    a = connect(Listener.port(l))
    ask(a, "inc")
    b = connect(Listener.port(l))
    ask(b, "inc")
    ask(b, "inc")
    a
  end

  describe "refused before anything is loaded" do
    test "a table whose chain has no way back" do
      table_owner()
      md5 = Demo.Tab.module_info(:md5)

      {result, loaded} = loads_during(fn -> Loader.deploy(unpack!(bundles().tab2_nodown)) end)

      assert {:error, {:table_migration_failed, info}} = result
      assert info.loaded == false and info.code_restored
      assert info.message =~ "no downgrade(2, _) clause"
      assert demo_loads(loaded) == []
      assert Demo.Tab.module_info(:md5) == md5
      assert :ets.tab2list(:demo_tab) == [a: 1]
    end

    test "a table migration that raises on a live row" do
      table_owner()
      Demo.Tab.put(:poison, 9)

      {result, loaded} = loads_during(fn -> Loader.deploy(unpack!(bundles().tab2_bad)) end)

      assert {:error, {:table_migration_failed, info}} = result
      assert info.loaded == false
      assert info.message =~ "cannot migrate this row"
      assert demo_loads(loaded) == []
    end

    test "a Versioned process whose release has no downgrade clause" do
      a = sessions()

      {result, loaded} = loads_during(fn -> Loader.deploy(unpack!(bundles().v2_nodown)) end)

      assert {:error, {:migration_failed, info}} = result
      assert info.loaded == false
      assert info.reason == {:cannot_roll_back, {:no_step, :downgrade, 2}}

      assert info.message ==
               "refused, it could not be rolled back: Demo.Session has no downgrade(2, _) clause: add one so this deploy can be rolled back"

      assert demo_loads(loaded) == []
      assert ask(a, "version") == "v1"
    end

    test "a Versioned migration that raises on one live state" do
      a = sessions()

      {result, loaded} = loads_during(fn -> Loader.deploy(unpack!(bundles().v2_bad)) end)

      assert {:error, {:migration_failed, info}} = result
      assert info.loaded == false
      assert {:step_failed, :upgrade, 1, "cannot migrate a session with count 2"} = info.reason
      assert {_pid, Demo.Session} = info.failed
      assert demo_loads(loaded) == []
      assert ask(a, "get") == "count=1"
    end

    test "an exception inside an upgrade clause names the real module, not the check's copy" do
      sessions()

      {result, loaded} = loads_during(fn -> Loader.deploy(unpack!(bundles().v2_inner)) end)

      assert {:error, {:migration_failed, info}} = result
      assert info.loaded == false
      assert {:step_failed, :upgrade, 1, message} = info.reason
      assert message =~ "no function clause matching in Demo.Session.history/1"
      refute message =~ "shadow"
      assert demo_loads(loaded) == []
    end

    test "a hole in a Versioned chain several steps long (v1 -> v3)" do
      sessions()

      {result, loaded} = loads_during(fn -> Loader.deploy(unpack!(bundles().v3_nodown)) end)

      assert {:error, {:migration_failed, %{loaded: false} = info}} = result
      assert info.reason == {:cannot_roll_back, {:no_step, :downgrade, 3}}
      assert demo_loads(loaded) == []
    end
  end

  test "a refusal only a run of the loaded code can find is still undone, and says so" do
    # Demo.Session v2 here is a plain GenServer whose code_change/3 fails: only loading it shows
    # that. The table, migrated by then, goes back too.
    table_owner()
    {:ok, _} = Loader.deploy(unpack!(bundles().v1))
    {:ok, l} = Listener.start_link(handler: Demo.Session)
    a = connect(Listener.port(l))
    ask(a, "inc")

    {result, loaded} = loads_during(fn -> Loader.deploy(unpack!(bundles().tab2_failproc)) end)

    assert {:error, {:migration_failed, info}} = result
    assert info.loaded == true and info.code_restored
    assert Demo.Session in demo_loads(loaded)
    assert :ets.tab2list(:demo_tab) == [a: 1]
    assert ask(a, "version") == "v1"
  end

  test "a release that passes every check is loaded once, and works" do
    table_owner()

    {result, loaded} = loads_during(fn -> Loader.deploy(unpack!(bundles().tab2)) end)

    assert {:ok, _} = result
    assert demo_loads(loaded) == [Demo.Tab]
    assert :ets.tab2list(:demo_tab) == [{:a, 1, 0}]
  end
end
