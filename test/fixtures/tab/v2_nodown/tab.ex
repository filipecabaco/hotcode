defmodule Demo.Tab do
  @moduledoc false
  use Hotcode.Table, vsn: 2, name: :demo_tab

  def put(k, v), do: :ets.insert(:demo_tab, {k, v, 0})

  # no downgrade/2: this release could not be rolled back
  def upgrade(1, {k, v}), do: {k, v, 0}
end
