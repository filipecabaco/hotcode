defmodule Demo.Tab do
  @moduledoc false
  use Hotcode.Table, vsn: 2, name: :demo_tab

  def put(k, v), do: :ets.insert(:demo_tab, {k, v, 0})

  # a buggy migration: it blows up on the row with key :poison
  def migrate(1, {:poison, _}), do: raise("cannot migrate this row")
  def migrate(1, {k, v}), do: {k, v, 0}
  def downgrade(2, {k, v, _count}), do: {k, v}
end
