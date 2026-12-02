defmodule Fxdep do
  def greet, do: "v2"
end

defmodule Fxdep.Shape do
  defstruct w: 1, h: 2
  def new, do: %__MODULE__{}
end

defprotocol Fxdep.Describe do
  def describe(term)
end

defimpl Fxdep.Describe, for: Atom do
  def describe(a), do: "atom #{a}"
end

# a NEW implementation: protocol dispatch has to be re-consolidated and shipped
defimpl Fxdep.Describe, for: Integer do
  def describe(i), do: "int #{i}"
end
