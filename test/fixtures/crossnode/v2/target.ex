defmodule Demo.Remote.Target do
  @moduledoc false
  def ping(x, y), do: {:pong, x, y}
  def fresh(x), do: {:fresh, x}
  def stays, do: :ok
end
