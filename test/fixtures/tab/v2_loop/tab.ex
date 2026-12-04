defmodule Demo.Tab do
  @moduledoc false
  use Hotcode.Table, vsn: 2, name: :demo_tab

  def put(k, v), do: :ets.insert(:demo_tab, {k, v, 0})

  # an upgrade step that never returns
  def upgrade(1, {k, v}), do: spin({k, v, 0})
  def downgrade(2, {k, v, _count}), do: {k, v}

  defp spin(row), do: if(:erlang.phash2(row) >= 0, do: spin(row), else: row)
end
