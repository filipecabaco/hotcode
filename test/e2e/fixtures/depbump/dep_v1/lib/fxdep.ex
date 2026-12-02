defmodule Fxdep do
  def greet, do: "v1"
end

defmodule Fxdep.Shape do
  defstruct w: 1
  def new, do: %__MODULE__{}
end

defprotocol Fxdep.Describe do
  def describe(term)
end

defimpl Fxdep.Describe, for: Atom do
  def describe(a), do: "atom #{a}"
end
