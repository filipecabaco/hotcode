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

  @doc """
  Whether `term` contains a struct of any of `modules`, at any depth.

      iex> Hotcode.StructMigrator.holds?(%{a: [{:ok, %{__struct__: Item}}]}, [Item])
      true
      iex> Hotcode.StructMigrator.holds?(%{a: 1}, [Item])
      false
  """
  @spec holds?(term(), [module()]) :: boolean()
  def holds?(%{__struct__: mod} = struct, modules),
    do: mod in modules or holds?(Map.from_struct(struct), modules)

  def holds?(map, modules) when is_map(map),
    do: Enum.any?(map, fn {k, v} -> holds?(k, modules) or holds?(v, modules) end)

  def holds?([h | t], modules), do: holds?(h, modules) or holds?(t, modules)

  def holds?(tuple, modules) when is_tuple(tuple),
    do: tuple |> Tuple.to_list() |> Enum.any?(&holds?(&1, modules))

  def holds?(_other, _modules), do: false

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
