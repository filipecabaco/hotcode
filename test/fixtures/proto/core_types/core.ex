# Real implementations (they declare __impl__) for types that belong to Elixir itself.
defimpl String.Chars, for: Integer do
  def to_string(_), do: "replaced"
end

defimpl Enumerable, for: List do
  def count(_), do: {:ok, 0}
  def member?(_, _), do: {:ok, false}
  def reduce(_, {:halt, acc}, _), do: {:halted, acc}
  def reduce(_, {_, acc}, _), do: {:done, acc}
  def slice(_), do: {:ok, 0, fn _, _, _ -> [] end}
end
