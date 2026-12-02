defmodule Demo.Boom do
  @moduledoc "v2: a struct whose __struct__ raises, to force a crash right after the code swap."
  def __struct__, do: raise("boom after the swap")
  def __struct__(_), do: raise("boom after the swap")
end
