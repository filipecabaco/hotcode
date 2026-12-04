defmodule Hotcode.StructMigrator do
  @moduledoc """
  Zero-config state migration for the most common reason state changes shape: a
  `defstruct` gained or lost fields.

  `migrate/2` walks any term (maps, lists, tuples, nested structs) and rebuilds
  each struct whose module is in `targets` with the target's field set: fields
  that still exist keep their values, new fields get the target defaults, removed
  fields are dropped. `targets` is `%{module => defaults_map}`, where the defaults
  come from `Module.__struct__()`.

  It is pure map manipulation and never needs the struct's module to be loaded in
  any particular version, which is why the same function also runs the *reverse*
  migration on rollback (targets = the old defaults captured before the deploy).

  It cannot reach into ETS tables, `:persistent_term` or process dictionaries, and
  it cannot guess the meaning of a changed field. For that, use
  `Hotcode.Versioned` or `code_change/3`.
  """

  @doc """
  Rebuilds every struct in `term` whose module is a key of `targets`.

  ## Examples

  A field was added and another removed; the kept field keeps its value:

      iex> old = %{__struct__: Acct, balance: 10, legacy: :x}
      iex> defaults = %{__struct__: Acct, balance: 0, currency: "EUR"}
      iex> Hotcode.StructMigrator.migrate(%{acct: old}, %{Acct => defaults})
      %{acct: %{__struct__: Acct, balance: 10, currency: "EUR"}}

  It walks lists and tuples, and structs inside structs:

      iex> defaults = %{__struct__: Item, name: nil, qty: 1}
      iex> Hotcode.StructMigrator.migrate([{:ok, %{__struct__: Item, name: "a"}}], %{Item => defaults})
      [ok: %{__struct__: Item, name: "a", qty: 1}]

  With nothing to migrate the term is returned untouched:

      iex> Hotcode.StructMigrator.migrate(%{a: 1}, %{})
      %{a: 1}
  """
  @spec migrate(term(), %{module() => map()}) :: term()
  def migrate(term, targets) when map_size(targets) == 0, do: term
  def migrate(term, targets), do: walk(term, targets)

  @max_depth 24
  @max_terms 20_000

  @doc """
  Whether `term` contains a struct of any of `modules`.

  The walk is bounded like `Hotcode.Closures.find/3`'s: at most `:max_terms` terms (default
  20_000) and `:max_depth` levels of maps, lists and tuples (default 24). A term it cannot walk
  whole within that budget counts as holding one (`true`): the loader then treats the process as
  a holder and suspends it, as it does with a process too busy to show its state.

      iex> Hotcode.StructMigrator.holds?(%{a: [{:ok, %{__struct__: Item}}]}, [Item])
      true
      iex> Hotcode.StructMigrator.holds?(%{a: 1}, [Item])
      false
  """
  @spec holds?(term(), [module()], keyword()) :: boolean()
  def holds?(term, modules, opts \\ []) do
    ctx = %{modules: modules, max_depth: Keyword.get(opts, :max_depth, @max_depth)}
    _budget = look(term, 0, ctx, Keyword.get(opts, :max_terms, @max_terms))
    false
  catch
    :hotcode_holds -> true
  end

  # returns the budget left; throws `:hotcode_holds` on a hit or when the budget runs out
  defp look(_term, _depth, _ctx, budget) when budget <= 0, do: throw(:hotcode_holds)

  defp look(term, depth, %{max_depth: max}, _budget)
       when depth > max and (is_map(term) or is_list(term) or is_tuple(term)),
       do: throw(:hotcode_holds)

  defp look(%{__struct__: mod} = struct, depth, ctx, budget) do
    if mod in ctx.modules, do: throw(:hotcode_holds)
    look(Map.from_struct(struct), depth, ctx, budget)
  end

  defp look(map, depth, ctx, budget) when is_map(map) do
    Enum.reduce(map, budget - 1, fn {k, v}, left ->
      left = look(k, depth + 1, ctx, left)
      look(v, depth + 1, ctx, left)
    end)
  end

  defp look(list, depth, ctx, budget) when is_list(list), do: look_list(list, depth, ctx, budget)

  defp look(tuple, depth, ctx, budget) when is_tuple(tuple),
    do: tuple |> Tuple.to_list() |> look_list(depth, ctx, budget)

  defp look(_leaf, _depth, _ctx, budget), do: budget - 1

  defp look_list([], _depth, _ctx, budget), do: budget - 1

  defp look_list([h | t], depth, ctx, budget),
    do: look_list(t, depth, ctx, look(h, depth + 1, ctx, budget - 1))

  # the tail of an improper list
  defp look_list(tail, depth, ctx, budget), do: look(tail, depth + 1, ctx, budget)

  defp walk(%{__struct__: mod} = struct, targets) do
    # structs are not Enumerable, so go through from_struct
    fields =
      struct
      |> Map.from_struct()
      |> Map.new(fn {k, v} -> {k, walk(v, targets)} end)
      |> Map.put(:__struct__, mod)

    case targets do
      %{^mod => defaults} -> reshape(fields, defaults)
      _ -> fields
    end
  end

  defp walk(map, targets) when is_map(map),
    do: Map.new(map, fn {k, v} -> {walk(k, targets), walk(v, targets)} end)

  defp walk([h | t], targets), do: [walk(h, targets) | walk(t, targets)]

  defp walk(tuple, targets) when is_tuple(tuple),
    do: tuple |> Tuple.to_list() |> Enum.map(&walk(&1, targets)) |> List.to_tuple()

  defp walk(other, _), do: other

  defp reshape(fields, defaults) do
    if Map.keys(fields) == Map.keys(defaults),
      do: fields,
      else: Map.merge(defaults, Map.take(fields, Map.keys(defaults)))
  end
end
