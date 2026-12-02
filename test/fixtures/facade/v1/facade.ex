defmodule Demo.Facade do
  @moduledoc "A stable entry point that dispatches to the current implementation."
  def call, do: :v1
end
