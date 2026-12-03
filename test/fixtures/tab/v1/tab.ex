defmodule Demo.Tab do
  @moduledoc false
  use Hotcode.Table, vsn: 1, name: :demo_tab

  def put(k, v), do: :ets.insert(:demo_tab, {k, v})
end
