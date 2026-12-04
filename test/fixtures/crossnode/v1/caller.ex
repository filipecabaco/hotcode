defmodule Demo.Remote.Caller do
  @moduledoc false
  def old(node), do: :erpc.call(node, Demo.Remote.Target, :old, [])
  def ping(node, x), do: :rpc.call(node, Demo.Remote.Target, :ping, [x])
  def stays(node), do: :erpc.call(node, Demo.Remote.Target, :stays, [], 5_000)
  # a local call is no cross-node contract
  def local, do: apply(Demo.Remote.Target, :old, [])
end
