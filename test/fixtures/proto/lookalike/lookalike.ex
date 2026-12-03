# Types whose names start with the allowed prefix "Demo" but are not under it.
defmodule DemoEvil.Money do
  defstruct cents: 0
end

defmodule Demo_x do
  defstruct cents: 0
end

defimpl String.Chars, for: DemoEvil.Money do
  def to_string(_), do: "evil"
end

defimpl String.Chars, for: Demo_x do
  def to_string(_), do: "x"
end
