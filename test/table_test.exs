defmodule Hotcode.TableTest do
  @moduledoc """
  Versioned ETS tables: the rows are rewritten one version at a time, a deploy that could not be
  rolled back or whose chain has a hole leaves the table untouched, and a table outlives the
  process that owns it.
  """
  use ExUnit.Case, async: false

  alias Hotcode.Table

  defmodule S3 do
    use Hotcode.Table, vsn: 3, name: :hc_t_s3

    def upgrade(1, {id, user}), do: {id, user, %{}}
    def upgrade(2, {id, user, meta}), do: {id, user, Map.put(meta, :seen, 0)}
    def downgrade(3, {id, user, meta}), do: {id, user, Map.delete(meta, :seen)}
    def downgrade(2, {id, user, _meta}), do: {id, user}
  end

  defmodule NoDown do
    use Hotcode.Table, vsn: 2, name: :hc_t_nodown
    def upgrade(1, {id, v}), do: {id, v, 1}
  end

  defmodule NoStep do
    use Hotcode.Table, vsn: 3, name: :hc_t_nostep
    def upgrade(1, {id, v}), do: {id, v, 1}
    def downgrade(3, {id, v, _}), do: {id, v}
    def downgrade(2, {id, v, _}), do: {id, v}
  end

  defmodule Rekey do
    use Hotcode.Table, vsn: 2, name: :hc_t_rekey
    def upgrade(1, {id, v}), do: {{:user, id}, v}
    def downgrade(2, {{:user, id}, v}), do: {id, v}
  end

  defmodule Dropper do
    use Hotcode.Table, vsn: 2, name: :hc_t_drop
    def upgrade(1, {_id, :bad}), do: :delete
    def upgrade(1, {id, v}), do: {id, v, 1}
    def downgrade(2, {id, v, _}), do: {id, v}
  end

  defmodule Bag do
    use Hotcode.Table, vsn: 2, name: :hc_t_bag, options: [:bag, :public, :named_table]
    def upgrade(1, {k, v}), do: [{k, v}, {k, v * 10}]
    def downgrade(2, {k, v}), do: if(v >= 10, do: :delete, else: {k, v})
  end

  defmodule Lazy do
    use Hotcode.Table, vsn: 3, name: :hc_t_lazy
    def row_vsn({_id, vsn, _}), do: vsn
    def upgrade(1, {id, 1, d}), do: {id, 2, Map.put(d, :a, 1)}
    def upgrade(2, {id, 2, d}), do: {id, 3, Map.put(d, :b, 2)}
    def downgrade(3, {id, 3, d}), do: {id, 2, Map.delete(d, :b)}
    def downgrade(2, {id, 2, d}), do: {id, 1, Map.delete(d, :a)}
  end

  setup do
    on_exit(fn ->
      for m <- [S3, NoDown, NoStep, Rekey, Dropper, Bag, Lazy],
          do: Table.drop(m.__hotcode_table__().name)
    end)

    :ok
  end

  # a table whose rows are in version `vsn`, registered under `mod`
  defp table(mod, vsn, rows) do
    %{name: name, options: options} = mod.__hotcode_table__()
    tid = :ets.new(name, options)
    :ets.insert(tid, rows)
    :ok = Table.adopt(tid, mod, vsn)
    name
  end

  defp rows(name), do: name |> :ets.tab2list() |> Enum.sort()

  describe "migrating rows" do
    test "a chain runs one version at a time, and the registry records where the rows are" do
      name = table(S3, 1, [{1, "ann"}, {2, "bob"}])
      assert {:ok, [done]} = Table.migrate_changed([S3])

      assert rows(name) == [{1, "ann", %{seen: 0}}, {2, "bob", %{seen: 0}}]
      assert %{from: 1, to: 3} = done
      assert Table.versions()[name].vsn == 3
    end

    test "a table already at the module's version is left alone" do
      name = table(S3, 3, [{1, "ann", %{seen: 5}}])
      assert {:ok, []} = Table.migrate_changed([S3])
      assert rows(name) == [{1, "ann", %{seen: 5}}]
    end

    test "only the tables of the modules in the patch are touched" do
      a = table(S3, 1, [{1, "ann"}])
      assert {:ok, []} = Table.migrate_changed([Rekey])
      assert rows(a) == [{1, "ann"}]
    end

    test "a step may change the key, drop a row or expand it" do
      r = table(Rekey, 1, [{1, :a}, {2, :b}])
      d = table(Dropper, 1, [{1, :ok}, {2, :bad}, {3, :ok}])
      b = table(Bag, 1, [{:k, 1}, {:k, 2}])

      assert {:ok, done} = Table.migrate_changed([Rekey, Dropper, Bag])
      assert length(done) == 3

      assert rows(r) == [{{:user, 1}, :a}, {{:user, 2}, :b}]
      assert rows(d) == [{1, :ok, 1}, {3, :ok, 1}]
      assert rows(b) == [{:k, 1}, {:k, 2}, {:k, 10}, {:k, 20}]
    end

    test "rows that say which version they are in only go through the steps they still need" do
      n = table(Lazy, 1, [{:old, 1, %{}}, {:mid, 2, %{a: 1}}, {:new, 3, %{a: 1, b: 2}}])
      assert {:ok, [_]} = Table.migrate_changed([Lazy])

      assert rows(n) == [
               {:mid, 3, %{a: 1, b: 2}},
               {:new, 3, %{a: 1, b: 2}},
               {:old, 3, %{a: 1, b: 2}}
             ]
    end
  end

  describe "a deploy that cannot work leaves the table as it was" do
    test "a hole in the chain" do
      name = table(NoStep, 1, [{1, :a}])
      assert {:error, ^name, {:no_step, :upgrade, 2, _row}, []} = Table.migrate_changed([NoStep])
      assert rows(name) == [{1, :a}]
      assert Table.versions()[name].vsn == 1
    end

    test "a deploy that could not be rolled back is refused up front" do
      name = table(NoDown, 1, [{1, :a}])

      assert {:error, ^name, {:cannot_roll_back, {:no_step, :downgrade, 2, _}}, []} =
               Table.migrate_changed([NoDown])

      assert rows(name) == [{1, :a}]
    end

    test "a step that raises" do
      defmodule Boom do
        use Hotcode.Table, vsn: 2, name: :hc_t_boom
        def upgrade(1, {_, v}), do: Map.fetch!(v, :nope)
        def downgrade(2, row), do: row
      end

      name = table(Boom, 1, [{1, %{}}])
      assert {:error, ^name, {:step_failed, :upgrade, 1, _}, []} = Table.migrate_changed([Boom])
      assert rows(name) == [{1, %{}}]
      Table.drop(name)
    end

    test "revert puts back every row, the keys that moved and the rows that were dropped" do
      d = table(Dropper, 1, [{1, :ok}, {2, :bad}])
      r = table(Rekey, 1, [{1, :a}])
      assert {:ok, done} = Table.migrate_changed([Dropper, Rekey])
      assert rows(d) == [{1, :ok, 1}]

      assert :ok = Table.revert(done)
      assert rows(d) == [{1, :ok}, {2, :bad}]
      assert rows(r) == [{1, :a}]
      assert Table.versions()[d].vsn == 1
    end
  end

  describe "rolling back" do
    test "the newer module's downgrade chain reshapes the rows" do
      name = table(S3, 1, [{1, "ann"}])
      {:ok, done} = Table.migrate_changed([S3])
      assert rows(name) == [{1, "ann", %{seen: 0}}]

      assert :ok = done |> Table.describe() |> Table.downgrade()
      assert rows(name) == [{1, "ann"}]
      assert Table.versions()[name].vsn == 1

      # and a rollback that could not put the old code back re-applies the migration
      assert :ok = done |> Table.describe() |> Table.upgrade()
      assert rows(name) == [{1, "ann", %{seen: 0}}]
    end

    test "a one-step downgrade leaves rows already at the target alone" do
      name = table(Lazy, 3, [{:new, 3, %{a: 1, b: 2}}, {:lagging, 2, %{a: 1}}])
      tables = [%{name: name, mod: Lazy, tid: name, from: 2, to: 3}]

      assert :ok = Table.downgrade(tables)
      assert rows(name) == [{:lagging, 2, %{a: 1}}, {:new, 2, %{a: 1}}]
    end

    test "a downgrade that fails changes nothing" do
      defmodule BadDown do
        use Hotcode.Table, vsn: 2, name: :hc_t_baddown
        def upgrade(1, {id, v}), do: {id, v, 1}
        def downgrade(2, {_id, _v, _}), do: raise("no")
      end

      name = table(BadDown, 2, [{1, :a, 1}])
      tables = [%{name: name, mod: BadDown, tid: name, from: 1, to: 2}]
      assert {:error, ^name, {:step_failed, :downgrade, 2, _}} = Table.downgrade(tables)
      assert rows(name) == [{1, :a, 1}]
      Table.drop(name)
    end
  end

  describe "a table outlives its owner" do
    test "the keeper holds it, and the next create takes it over, rows intact" do
      parent = self()

      owner =
        spawn(fn ->
          {:ok, name} = S3.create()
          :ets.insert(name, {1, "ann", %{}})
          send(parent, {:created, name})
          receive do: (:stop -> :ok)
        end)

      assert_receive {:created, name}
      assert :ets.info(name, :owner) == owner

      ref = Process.monitor(owner)
      send(owner, :stop)
      assert_receive {:DOWN, ^ref, _, _, _}

      # not lost: the keeper has it
      assert :ets.info(name, :owner) == Process.whereis(Hotcode.Table.Keeper)
      assert rows(name) == [{1, "ann", %{}}]

      # the replacement takes it over
      assert {:ok, ^name} = S3.create()
      assert :ets.info(name, :owner) == self()
      assert rows(name) == [{1, "ann", %{}}]
    end

    test "Swap replaces the worker that owns a table, and the table with its rows moves on" do
      defmodule Worker do
        use GenServer
        def start_link(_), do: GenServer.start_link(__MODULE__, nil)

        @impl true
        def init(nil) do
          {:ok, _} = S3.create()
          {:ok, nil}
        end
      end

      {:ok, sup} =
        Supervisor.start_link([%{id: :w, start: {Worker, :start_link, [nil]}}],
          strategy: :one_for_one
        )

      [{:w, old, _, _}] = Supervisor.which_children(sup)
      assert :ets.info(:hc_t_s3, :owner) == old
      :ets.insert(:hc_t_s3, {1, "ann", %{}})

      assert {:ok, new} = Hotcode.Swap.child(sup, :w)
      assert new != old
      assert :ets.info(:hc_t_s3, :owner) == new
      assert rows(:hc_t_s3) == [{1, "ann", %{}}]
    end

    test "create twice in the owner is the same table" do
      {:ok, a} = S3.create()
      assert {:ok, ^a} = S3.create()
      assert Table.versions()[:hc_t_s3].owner == self()
    end
  end

  describe "declaring a table" do
    test "a private or protected table is refused: the deploy has to rewrite it" do
      for access <- [:private, :protected] do
        assert_raise ArgumentError, ~r/must be :public/, fn ->
          Code.eval_string(
            "defmodule Hotcode.TableTest.Refused#{access} do\n  use Hotcode.Table, vsn: 1, name: :x#{access}, options: [:set, :#{access}]\nend"
          )
        end
      end
    end

    test "adopting a table that does not exist is an error" do
      assert {:error, :no_such_table} = Table.adopt(:no_such_table_hc, S3, 1)
    end
  end
end
