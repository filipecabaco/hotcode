defmodule Hotcode.Table do
  @moduledoc """
  ETS tables whose rows have a version, so a hot deploy can change what is stored in them, and
  that outlive the process that owns them.

  A table holds data in some shape. When a deploy changes that shape (a field added to the
  tuples, a key that is now a tuple), the new code reads rows the old code wrote and every read
  breaks, or crashes, until something rewrites them. Hotcode migrates *process* state with
  `Hotcode.Versioned`; this is the same idea for tables, one step per version:

      defmodule MyApp.Sessions do
        use Hotcode.Table,
          vsn: 3,
          name: :sessions,
          options: [:set, :public, :named_table]

        # upgrade a row from version N to N+1
        def upgrade(1, {id, user}), do: {id, user, %{}}
        def upgrade(2, {id, user, meta}), do: {id, user, Map.put(meta, :seen, 0)}

        # downgrade from N to N-1 (needed to roll back)
        def downgrade(3, {id, user, meta}), do: {id, user, Map.delete(meta, :seen)}
        def downgrade(2, {id, user, _meta}), do: {id, user}
      end

      # in the process that owns the table, instead of :ets.new/2
      {:ok, tid} = MyApp.Sessions.create()

  `:options` are the `:ets.new/2` options (default `[:set, :public, :named_table]`).

  A step returns the new row, `:delete` to drop the row, or a list of rows. Deploying vsn 1 to 3
  runs `upgrade(1, _)` then `upgrade(2, _)` on every row; a rollback runs `downgrade(3, _)` then
  `downgrade(2, _)` *before* the old code is loaded, by the new module, like
  `Hotcode.Versioned`. A missing clause, or a step that raises, aborts the deploy with the table
  untouched.

  ## What a deploy does to a table

  Before the new code is loaded, every registered table whose module is in the patch is checked
  on a copy: its rows go through the new module's chain (run from a copy of the module loaded
  under another name, see `Hotcode.Loader`) and a sample comes back down the downgrade chain. A
  table that fails refuses the release with nothing loaded.

  After the new code is loaded and before processes are migrated, every such table is migrated,
  in this order:

  1. the rows are copied (this is the undo), then
  2. each row goes through the chain, and a copy of the result goes back through the downgrade
     chain for a sample of rows, proving the deploy could be rolled back (a deploy that could not
     is refused up front), then
  3. the old rows are replaced by the new ones.

  If anything fails, the rows are put back and the code is restored: the table is as it was.

  ## What you have to know

  * **The table is `:public`.** The deploy rewrites rows from the loader's process, which a
    `:protected` or `:private` table would refuse (`use Hotcode.Table` raises for them). Keep one
    writer by convention.
  * **Writers.** The migration works from a copy and replaces rows afterwards. A row written by
    a process that is *not* suspended in the meantime is overwritten or lost. Write the table from
    one process that the deploy suspends (it runs the changed module), or make rows carry their
    version and define `row_vsn/1`: then a row already at the target version is left alone, and
    a deploy can be run with the writers still going.
  * **Size.** The copy is a list of every row in memory, twice over. Fine for thousands or
    millions of small rows; for tables of many gigabytes, keep rows versioned and migrate them
    lazily on read instead.
  * **Keys.** A step may change the key. For `set` and `ordered_set` tables the old key is
    deleted and the new row inserted; for `bag` and `duplicate_bag` the old object is deleted.

  ## Tables that outlive their owner

  `create/0` makes the table with the table keeper as its heir. When the owner dies, or is
  replaced by `Hotcode.Swap`, the table is not lost: the keeper holds it, and the next
  `create/0` in the new owner hands it over, rows intact.

  ## Tables you already have

  `Hotcode.Table.adopt/3` registers a table that exists, saying which version its rows are in.
  Do it once, from the release that introduces the module, and give it its first
  `upgrade/2` clause in the next one.
  """

  alias Hotcode.Table.Keeper

  @callback upgrade(from :: pos_integer(), row :: tuple()) :: tuple() | :delete | [tuple()]
  @callback downgrade(from :: pos_integer(), row :: tuple()) :: tuple() | :delete | [tuple()]
  @callback row_vsn(row :: tuple()) :: pos_integer()
  @optional_callbacks upgrade: 2, downgrade: 2, row_vsn: 1

  # rows run through the downgrade chain before a migration, to prove it can be rolled back
  @sample 200

  defmacro __using__(opts) do
    vsn = Keyword.fetch!(opts, :vsn)
    name = Keyword.fetch!(opts, :name)
    options = Keyword.get(opts, :options, [:set, :public, :named_table])

    # the loader rewrites rows from its own process: a private or protected table would refuse it
    if Enum.any?(options, &(&1 in [:private, :protected])),
      do: raise(ArgumentError, "a Hotcode.Table must be :public: the deploy rewrites its rows")

    unless is_integer(vsn) and vsn > 0,
      do: raise(ArgumentError, "use Hotcode.Table needs a positive integer :vsn")

    unless is_atom(name), do: raise(ArgumentError, "use Hotcode.Table needs an atom :name")

    quote do
      @behaviour Hotcode.Table
      @vsn unquote(vsn)

      @doc false
      def __hotcode_table__,
        do: %{name: unquote(name), vsn: unquote(vsn), options: unquote(options)}

      @doc "The table (created or taken over from the keeper) owned by the calling process."
      def create, do: Hotcode.Table.ensure(__MODULE__)
    end
  end

  # -- registry -----------------------------------------------------------------------------

  @doc """
  Creates the table of `module` for the calling process, or takes over the one the keeper holds
  (its previous owner is gone), or returns the one that already exists. `{:ok, table}`.
  """
  @spec ensure(module()) :: {:ok, :ets.tid() | atom()} | {:error, term()}
  def ensure(module) do
    %{name: name, vsn: vsn, options: options} = module.__hotcode_table__()

    with {^name, _mod, _recorded_vsn, tid} <- Keeper.lookup(name),
         true <- table_alive?(tid) do
      own_or_claim(name, tid)
    else
      nil -> create(name, module, vsn, options)
      false -> create(name, module, vsn, options)
    end
  end

  defp own_or_claim(name, tid) do
    case :ets.info(tid, :owner) do
      owner when owner == self() -> {:ok, handle(name, tid)}
      _ -> claim_or_share(name, tid)
    end
  end

  defp claim_or_share(name, tid) do
    case Keeper.claim(name, self()) do
      :ok -> {:ok, handle(name, tid)}
      # someone else owns it: it is theirs to use, the caller gets the same table
      {:error, :not_orphaned} -> {:ok, handle(name, tid)}
    end
  end

  defp create(name, module, vsn, options) do
    heir = {:heir, Keeper.pid(), {:hotcode_table, name}}
    tid = :ets.new(name, [heir | Enum.reject(options, &match?({:heir, _, _}, &1))])
    Keeper.register(name, module, vsn, tid)
    {:ok, handle(name, tid)}
  rescue
    e in ArgumentError -> {:error, Exception.message(e)}
  end

  # a named table is used by its name
  defp handle(name, tid), do: if(:ets.info(tid, :named_table), do: name, else: tid)

  @doc """
  Registers an existing table of `name` as the table of `module`, whose rows are in version
  `vsn` (the module's own `vsn` is where the next deploy takes them).
  """
  @spec adopt(:ets.tid() | atom(), module(), pos_integer()) :: :ok | {:error, term()}
  def adopt(table, module, vsn) when is_integer(vsn) do
    %{name: name} = module.__hotcode_table__()

    if table_alive?(table) do
      Keeper.register(name, module, vsn, table)
      :ok
    else
      {:error, :no_such_table}
    end
  end

  @doc "Every registered table: `%{name => %{module:, vsn:, size:, owner:}}`."
  def versions do
    for {name, mod, vsn, tid} <- Keeper.all(), table_alive?(tid), into: %{} do
      {name, %{module: mod, vsn: vsn, size: :ets.info(tid, :size), owner: :ets.info(tid, :owner)}}
    end
  end

  @doc "Forgets a table and deletes it (one the keeper holds because its owner is gone)."
  def drop(name) do
    case Keeper.lookup(name) do
      {^name, _, _, tid} -> drop(name, tid)
      _ -> :ok
    end

    :ok
  end

  defp drop(name, tid) do
    if table_alive?(tid), do: :ets.delete(tid)
    Keeper.unregister(name)
  end

  defp table_alive?(tid), do: :ets.info(tid, :id) != :undefined

  # -- migration (called by the loader) -----------------------------------------------------

  @doc false
  # Migrates every registered table whose module is in `changed` to the version the freshly
  # loaded module declares. `{:ok, done}`, or `{:error, name, reason, done}` with the tables
  # already migrated (the caller reverts them with `revert/1`).
  def migrate_changed(changed) do
    entries = for {name, mod, vsn, tid} <- Keeper.all(), mod in changed, do: {name, mod, vsn, tid}

    Enum.reduce_while(entries, {:ok, []}, fn entry, {:ok, done} -> migrate_entry(entry, done) end)
  end

  defp migrate_entry({name, mod, recorded, tid}, done) do
    cond do
      not table_alive?(tid) ->
        {:cont, {:ok, done}}

      not function_exported?(mod, :__hotcode_table__, 0) ->
        # the new code no longer declares the table: leave it as it is
        {:cont, {:ok, done}}

      true ->
        migrate_entry(name, mod, recorded, tid, mod.__hotcode_table__().vsn, done)
    end
  end

  defp migrate_entry(_name, _mod, recorded, _tid, to, done) when to == recorded,
    do: {:cont, {:ok, done}}

  defp migrate_entry(name, mod, recorded, tid, to, done) do
    case migrate_table(name, mod, tid, recorded, to) do
      {:ok, snapshot} ->
        {:cont,
         {:ok,
          [
            %{name: name, mod: mod, tid: tid, from: recorded, to: to, snapshot: snapshot}
            | done
          ]}}

      {:error, reason} ->
        {:halt, {:error, name, reason, done}}
    end
  end

  @doc false
  # The same migration as `migrate_changed/1`, run BEFORE the new code is loaded: each table's
  # rows go through the chain of the new module's shadow (`Hotcode.Shadow`) and a sample comes
  # back down its downgrade chain, on a copy. Nothing is written. `:ok`, or
  # `{:error, name, reason}` for a table the real migration would refuse. A table whose module
  # has no shadow is left to the real migration, and so is an exception that may come from a
  # call to another module of the patch (`raises_trusted: false`).
  #
  # The check runs in a task of its own, bounded by `table_check: [timeout_ms:]` (default 60 s):
  # an upgrade step that never returns refuses the release (`{:check_timed_out, ms}`) instead of
  # holding the loader. A table with more rows than `table_check: [max_rows:]` (default
  # 10_000_000) is refused before any row is copied (`{:too_many_rows, rows, max}`).
  def check_changed(changed, shadows) do
    entries =
      for {name, mod, vsn, tid} <- Keeper.all(),
          mod in changed,
          %{} = shadow <- [shadows[mod]],
          table_alive?(tid),
          function_exported?(shadow.mod, :__hotcode_table__, 0),
          do: {name, vsn, tid, shadow}

    limits = check_limits()

    Enum.reduce_while(entries, :ok, fn {name, from, tid, shadow}, :ok ->
      case bounded_check(from, tid, shadow, limits) do
        :ok -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, name, Hotcode.Shadow.from_shadow(reason, shadow)}}
      end
    end)
  end

  @check_timeout_ms 60_000
  @check_max_rows 10_000_000

  defp check_limits do
    cfg = Application.get_env(:hotcode, :table_check, [])

    %{
      timeout: Keyword.get(cfg, :timeout_ms, @check_timeout_ms),
      max_rows: Keyword.get(cfg, :max_rows, @check_max_rows)
    }
  end

  defp bounded_check(from, tid, shadow, limits) do
    rows = :ets.info(tid, :size)

    if is_integer(rows) and rows > limits.max_rows,
      do: {:error, {:too_many_rows, rows, limits.max_rows}},
      else: timed_check(from, tid, shadow, limits.timeout)
  end

  defp timed_check(from, tid, shadow, timeout) do
    task = Task.async(fn -> safe_check(from, tid, shadow) end)

    case Task.yield(task, timeout) || Task.shutdown(task, :brutal_kill) do
      {:ok, result} -> result
      {:exit, reason} -> {:error, {:check_crashed, reason}}
      nil -> {:error, {:check_timed_out, timeout}}
    end
  end

  # never lets the task crash: it is linked to the loader
  defp safe_check(from, tid, shadow) do
    check_table(from, tid, shadow)
  rescue
    e -> {:error, {:check_crashed, Exception.message(e)}}
  catch
    kind, reason -> {:error, {:check_crashed, {kind, reason}}}
  end

  defp check_table(from, tid, %{mod: mod} = shadow) do
    to = mod.__hotcode_table__().vsn

    cond do
      to == from ->
        :ok

      to < from ->
        {:error, {:vsn_went_backwards, from, to}}

      true ->
        check_chain(from, to, tid, shadow)
    end
  end

  defp check_chain(from, to, tid, %{mod: mod} = shadow) do
    steps = Enum.to_list(from..(to - 1)//1)
    rows = tid |> :ets.tab2list() |> Hotcode.Shadow.to_shadow(shadow)

    with {:ok, rewritten} <- rewrite_rows(rows, mod, :upgrade, steps, from),
         :ok <- check_rollback(mod, rewritten, steps, to) do
      :ok
    else
      {:error, reason} = error -> shadow_failure(error, reason, shadow)
    end
  end

  # an exception may come from a call to another module of the patch: the real migration decides
  defp shadow_failure(error, reason, shadow) do
    if shadow.raises_trusted or not raised?(reason), do: error, else: :ok
  end

  defp raised?({:step_failed, _, _, _}), do: true
  defp raised?({:cannot_roll_back, reason}), do: raised?(reason)
  defp raised?(_), do: false

  @doc false
  # Puts every table of `done` back exactly as it was before its migration.
  def revert(done) do
    for %{name: name, mod: mod, tid: tid, from: from, snapshot: snapshot} <- done do
      replace_all(tid, snapshot)
      Keeper.register(name, mod, from, tid)
    end

    :ok
  end

  @doc "A sentence for an operator: what is wrong with a table's migration."
  def describe_failure(name, {:no_step, fun, step, row}),
    do:
      "table #{inspect(name)}: no #{fun}(#{step}, _) clause matches the row #{inspect(row, limit: 8)}"

  def describe_failure(name, {:cannot_roll_back, reason}),
    do:
      "table #{inspect(name)} could not be rolled back after this migration (#{describe_failure(name, reason)}): add the downgrade clause"

  def describe_failure(name, {:step_failed, fun, step, message}),
    do: "table #{inspect(name)}: #{fun}(#{step}, row) raised: #{message}"

  def describe_failure(name, {:check_timed_out, ms}),
    do:
      "table #{inspect(name)}: the check of its rows on a copy did not finish within #{ms} ms " <>
        "(table_check: [timeout_ms: #{ms}]); an upgrade/2 or downgrade/2 step may never return"

  def describe_failure(name, {:too_many_rows, rows, max}),
    do:
      "table #{inspect(name)} has #{rows} rows, more than table_check: [max_rows: #{max}]: the " <>
        "migration copies every row into memory. Raise max_rows, or keep the rows versioned " <>
        "(row_vsn/1) and migrate them on read"

  def describe_failure(name, other), do: "table #{inspect(name)}: #{inspect(other)}"

  @doc false
  # The description kept with a committed deploy: what a rollback must undo.
  def describe(done) do
    for %{name: n, mod: m, tid: t, from: f, to: to} <- done,
        do: %{name: n, mod: m, tid: t, from: f, to: to}
  end

  @doc false
  # Rollback: runs the NEW module's downgrade chain over every table the deploy migrated.
  # Nothing changes for a table whose downgrade fails; `{:error, name, reason}` names it.
  def downgrade(tables) do
    case Enum.reduce_while(tables, {:ok, []}, &downgrade_table/2) do
      {:ok, _} -> :ok
      error -> error
    end
  end

  defp downgrade_table(%{name: _, mod: _, tid: tid, from: _, to: _} = t, {:ok, done}) do
    if table_alive?(tid), do: downgrade_alive(t, done), else: {:cont, {:ok, done}}
  end

  defp downgrade_alive(%{name: name, mod: mod, tid: tid, from: from, to: to} = t, done) do
    case run_chain(tid, mod, :downgrade, Enum.to_list(to..(from + 1)//-1), from, to) do
      {:ok, _snapshot} ->
        Keeper.register(name, mod, from, tid)
        {:cont, {:ok, [t | done]}}

      {:error, reason} ->
        # all or nothing: the tables already downgraded go back up
        _ = upgrade(done)
        {:halt, {:error, name, reason}}
    end
  end

  @doc false
  # Re-applies a migration
  # (a rollback that could not put the old code back)
  def upgrade(tables), do: Enum.reduce_while(tables, :ok, &upgrade_table/2)

  defp upgrade_table(%{name: _, mod: _, tid: tid, from: _, to: _} = t, :ok) do
    if table_alive?(tid), do: upgrade_alive(t), else: {:cont, :ok}
  end

  defp upgrade_alive(%{name: name, mod: mod, tid: tid, from: from, to: to}) do
    case run_chain(tid, mod, :upgrade, Enum.to_list(from..(to - 1)//1), to, from) do
      {:ok, _snapshot} ->
        Keeper.register(name, mod, to, tid)
        {:cont, :ok}

      {:error, reason} ->
        {:halt, {:error, name, reason}}
    end
  end

  defp migrate_table(_name, _mod, _tid, from, to) when to < from,
    do: {:error, {:vsn_went_backwards, from, to}}

  defp migrate_table(name, mod, tid, from, to) do
    steps = Enum.to_list(from..(to - 1)//1)

    with {:ok, snapshot} <-
           run_chain(tid, mod, :upgrade, steps, to, from, check_rollback?: true) do
      Keeper.register(name, mod, to, tid)
      {:ok, snapshot}
    end
  end

  # Rewrites the table through `steps`. `target` is the version the rows end at, `start` the
  # one they began at (for `row_vsn/1`). Returns `{:ok, snapshot}` (the rows as they were), or
  # `{:error, reason}` with the table untouched.
  defp run_chain(tid, mod, fun, steps, target, start, opts \\ []) do
    snapshot = :ets.tab2list(tid)

    with {:ok, rewritten} <- rewrite_rows(snapshot, mod, fun, steps, start),
         :ok <- maybe_check_rollback(opts[:check_rollback?], mod, rewritten, steps, target) do
      apply_rewrite(tid, rewritten)
      {:ok, snapshot}
    end
  end

  defp maybe_check_rollback(check?, _mod, _rewritten, _steps, _target)
       when check? in [nil, false],
       do: :ok

  defp maybe_check_rollback(_check?, mod, rewritten, steps, target),
    do: check_rollback(mod, rewritten, steps, target)

  # [{old_row, [new_rows]}]
  defp rewrite_rows(rows, mod, fun, steps, start) do
    rows
    |> Enum.reduce_while({:ok, []}, fn row, {:ok, acc} ->
      case step_row(mod, fun, steps, row, start) do
        {:ok, news} -> {:cont, {:ok, [{row, news} | acc]}}
        {:error, _} = error -> {:halt, error}
      end
    end)
    |> reverse_ok()
  end

  defp reverse_ok({:ok, acc}), do: {:ok, Enum.reverse(acc)}
  defp reverse_ok(error), do: error

  defp step_row(mod, fun, steps, row, start) do
    steps = steps_for(mod, fun, steps, row, start)

    Enum.reduce_while(steps, {:ok, [row]}, fn step, {:ok, rows} ->
      case step_rows(mod, fun, step, rows) do
        {:ok, next} -> {:cont, {:ok, next}}
        error -> {:halt, error}
      end
    end)
  end

  # A module with `row_vsn/1` says which version a row is in: rows already past the first
  # step are left to the steps they still need.
  defp steps_for(mod, fun, steps, row, _start) do
    if function_exported?(mod, :row_vsn, 1),
      do: pending_steps(fun, steps, mod.row_vsn(row)),
      else: steps
  end

  defp pending_steps(:upgrade, steps, v), do: Enum.drop_while(steps, &(&1 < v))
  defp pending_steps(:downgrade, steps, v), do: Enum.drop_while(steps, &(&1 > v))

  defp step_rows(mod, fun, step, rows) do
    Enum.reduce_while(rows, {:ok, []}, fn row, {:ok, acc} ->
      case call_step(mod, fun, step, row) do
        {:ok, :delete} -> {:cont, {:ok, acc}}
        {:ok, list} when is_list(list) -> {:cont, {:ok, acc ++ list}}
        {:ok, new} -> {:cont, {:ok, acc ++ [new]}}
        error -> {:halt, error}
      end
    end)
  end

  defp call_step(mod, fun, step, row) do
    if function_exported?(mod, fun, 2),
      do: apply_step(mod, fun, step, row),
      else: {:error, {:no_step, fun, step, row}}
  end

  defp apply_step(mod, fun, step, row) do
    {:ok, apply(mod, fun, [step, row])}
  rescue
    e -> step_error(e, mod, fun, step, row)
  end

  # no clause of the step itself matches the row: the chain has no step for it
  defp step_error(
         %FunctionClauseError{module: mod, function: fun, arity: 2},
         mod,
         fun,
         step,
         row
       ),
       do: {:error, {:no_step, fun, step, row}}

  defp step_error(e, _mod, fun, step, _row),
    do: {:error, {:step_failed, fun, step, Exception.message(e)}}

  # The deploy must be reversible: a sample of the rewritten rows goes back down the chain.
  defp check_rollback(mod, rewritten, steps, target) do
    down = steps |> Enum.reverse() |> Enum.map(&(&1 + 1))

    rewritten
    |> Enum.flat_map(fn {_old, news} -> news end)
    |> Enum.take(@sample)
    |> Enum.reduce_while(:ok, fn row, :ok ->
      _ = target

      case step_rows_chain(mod, :downgrade, down, row) do
        {:ok, _} -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, {:cannot_roll_back, reason}}}
      end
    end)
  end

  defp step_rows_chain(mod, fun, steps, row) do
    Enum.reduce_while(steps, {:ok, [row]}, fn step, {:ok, rows} ->
      case step_rows(mod, fun, step, rows) do
        {:ok, next} -> {:cont, {:ok, next}}
        error -> {:halt, error}
      end
    end)
  end

  # delete what was there and insert what replaces it
  defp apply_rewrite(tid, rewritten) do
    type = :ets.info(tid, :type)
    keypos = :ets.info(tid, :keypos)

    for {old, news} <- rewritten, old != news or news == [] do
      if type in [:bag, :duplicate_bag],
        do: :ets.delete_object(tid, old),
        else: :ets.delete(tid, elem(old, keypos - 1))

      if news != [], do: :ets.insert(tid, news)
    end

    :ok
  end

  defp replace_all(tid, rows) do
    :ets.delete_all_objects(tid)
    :ets.insert(tid, rows)
    :ok
  end
end
