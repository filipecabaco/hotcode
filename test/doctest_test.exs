defmodule Hotcode.DoctestTest do
  use ExUnit.Case, async: true

  doctest Hotcode.Hash
  doctest Hotcode.StructMigrator
  doctest Hotcode.Closures
end
