defmodule Demo.WithOnLoad do
  @moduledoc "Risky: runs a hook on every load."
  @on_load :boot
  def boot, do: :ok
  def hi, do: :hi
end
