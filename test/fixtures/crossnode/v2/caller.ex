defmodule Demo.Remote.Caller do
  @moduledoc false
  def fresh(node, x), do: :erpc.call(node, Demo.Remote.Target, :fresh, [x])
  def ping(node, x, y), do: Node.spawn(node, Demo.Remote.Target, :ping, [x, y])
  def stays(node), do: :erpc.call(node, Demo.Remote.Target, :stays, [], 5_000)
  # the module is not a literal: not recognised
  def dynamic(node, mod), do: :erpc.call(node, mod, :old, [])
  def local(x), do: Demo.Remote.Target.fresh(x)
end
