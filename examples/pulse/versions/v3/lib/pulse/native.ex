defmodule Pulse.Native do
  @moduledoc """
  The facade over the Rust NIF: callers only ever call this module.

  A NIF library cannot be replaced inside a module that already loaded one, so a new NIF ships
  as a NEW module (`Pulse.Native.V2`, versions/v3) beside the old one, and the deploy that
  brings it changes only the `@nif` line below.
  """
  @nif Pulse.Native.V2

  @doc "FNV-1a (32 bit) of a binary, computed in Rust."
  def checksum(binary) when is_binary(binary), do: @nif.checksum(binary)

  @doc "Which Rust library is answering."
  def version, do: @nif.version()
end
