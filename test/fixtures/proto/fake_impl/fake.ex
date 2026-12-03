# Named like an implementation, but it is not one: no defimpl, no __impl__.
defmodule String.Chars.Demo.Money do
  def to_string(_), do: "not an implementation"
end
