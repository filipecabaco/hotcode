defmodule Hotcode.TableDeployTest do
  @moduledoc """
  A hot deploy that changes what an ETS table stores: the rows are rewritten for the new code,
  a rollback gives the old code the rows it reads, and a deploy that cannot work (a release with
  no way back, a buggy migration, a process that fails to migrate after the tables did) leaves
  the table and the code exactly as they were.
  """
  use ExUnit.Case, async: false

  import Hotcode.Fixtures

  alias Hotcode.{Loader, Table}
  alias Hotcode.Demo.Listener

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

    # v1 is what the node runs, and a process owns its table
    {:ok, _} = Loader.deploy(unpack!(bundles().tab1))
    parent = self()

    owner =
      spawn(fn ->
        {:ok, _} = Demo.Tab.create()
        Demo.Tab.put(:a, 1)
        Demo.Tab.put(:b, 2)
        send(parent, :ready)
        receive do: (:stop -> :ok)
      end)

    assert_receive :ready
    on_exit(fn -> send(owner, :stop) end)
    {:ok, owner: owner}
  end

  defp rows, do: :demo_tab |> :ets.tab2list() |> Enum.sort()
  defp vsn, do: Table.versions()[:demo_tab].vsn

  test "a deploy that changes the rows rewrites them, and the new code reads them" do
    assert rows() == [a: 1, b: 2]

    assert {:ok, _} = Loader.deploy(unpack!(bundles().tab2))
    assert rows() == [{:a, 1, 0}, {:b, 2, 0}]
    assert vsn() == 2
    assert Demo.Tab.__hotcode_table__().vsn == 2
  end

  test "a rollback gives the old code the rows it reads, before the old code is loaded" do
    {:ok, _} = Loader.deploy(unpack!(bundles().tab2))
    Demo.Tab.put(:c, 3)
    assert {:ok, _} = Loader.rollback()

    assert rows() == [a: 1, b: 2, c: 3]
    assert vsn() == 1
    assert Demo.Tab.__hotcode_table__().vsn == 1
  end

  test "a release that could not be rolled back is refused, and nothing changes" do
    assert {:error, {:table_migration_failed, info}} =
             Loader.deploy(unpack!(bundles().tab2_nodown))

    assert info.code_restored
    assert info.message =~ "downgrade"
    assert rows() == [a: 1, b: 2]
    assert vsn() == 1
    assert Demo.Tab.__hotcode_table__().vsn == 1
    assert %{version: "tab1"} = Loader.status()
  end

  test "a migration that raises on one row leaves every row as it was" do
    Demo.Tab.put(:poison, 9)

    assert {:error, {:table_migration_failed, info}} = Loader.deploy(unpack!(bundles().tab2_bad))
    assert info.code_restored
    assert rows() == [a: 1, b: 2, poison: 9]
    assert vsn() == 1
    assert Demo.Tab.__hotcode_table__().vsn == 1
  end

  test "if a PROCESS fails to migrate after the tables did, the tables go back too" do
    # a session that the buggy migration of the same release rejects
    {:ok, _} = Loader.deploy(unpack!(bundles().v1))
    {:ok, l} = Listener.start_link(handler: Demo.Session)
    port = Listener.port(l)
    sock = connect(port)
    ask(sock, "inc")
    ask(sock, "inc")

    assert {:error, {:migration_failed, info}} = Loader.deploy(unpack!(bundles().tab2_failproc))
    assert info.code_restored

    assert rows() == [a: 1, b: 2]
    assert vsn() == 1
    assert Demo.Tab.__hotcode_table__().vsn == 1
  end

  test "the table survives its owner being replaced, and the replacement sees the migrated rows",
       %{owner: owner} do
    {:ok, _} = Loader.deploy(unpack!(bundles().tab2))

    ref = Process.monitor(owner)
    send(owner, :stop)
    assert_receive {:DOWN, ^ref, _, _, _}

    # the keeper holds it with the rows in the shape of the new code
    assert rows() == [{:a, 1, 0}, {:b, 2, 0}]
    assert {:ok, :demo_tab} = Demo.Tab.create()
    assert :ets.info(:demo_tab, :owner) == self()
    assert rows() == [{:a, 1, 0}, {:b, 2, 0}]
  end

  test "a deploy that does not touch the table's module leaves it alone" do
    before = rows()
    assert {:ok, _} = Loader.deploy(unpack!(bundles().plain1))
    assert rows() == before
    assert vsn() == 1
  end
end
