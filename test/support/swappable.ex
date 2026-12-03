defmodule TestSupport.Swappable do
  @moduledoc false
  # A module of the project itself (compiled into _build, loaded from disk): the tests of
  # `use Hotcode.Test` hot-swap it and check that it is put back exactly as compiled.
  def version, do: 1
end
