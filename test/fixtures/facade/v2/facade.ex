defmodule Demo.Facade do
  @moduledoc "v2 dispatches to a NEW module that has an @on_load (the Rustler side-by-side pattern)."
  def call, do: Demo.Fresh.hi()
end

defmodule Demo.Fresh do
  @on_load :boot
  def boot, do: :ok
  def hi, do: :hi_from_fresh
end
