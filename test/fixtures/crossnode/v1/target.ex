defmodule Demo.Remote.Target do
  @moduledoc false
  def ping(x), do: {:pong, x}
  def old, do: :old
  def stays, do: :ok
end
