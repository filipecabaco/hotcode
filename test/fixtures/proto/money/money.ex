# A struct under the allowed prefix and a standard-library protocol implementation for it.
defmodule Demo.Money do
  defstruct cents: 0
end

defimpl String.Chars, for: Demo.Money do
  def to_string(%{cents: c}), do: "$#{div(c, 100)}.#{rem(c, 100)}"
end
