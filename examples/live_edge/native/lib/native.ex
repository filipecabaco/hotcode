defmodule Native do
  @moduledoc """
  The facade over the Rust NIF. Callers only ever call `Native`; which `Native.Nif.V*` module
  does the work is decided here.

  **Why side by side.** A Rustler NIF cannot be upgraded in place (`:erlang.load_nif/2` on a
  module that already has a NIF library returns `{:error, {:upgrade, ...}}`). So a new NIF
  ships as a NEW module (`Native.Nif.V2`) next to the old one, and a deploy changes only this
  facade to call it. The old module keeps working until rollback or a later cleanup deploy.
  """

  @nif Native.Nif.V1

  @doc "FNV-1a checksum of a binary, computed in Rust."
  def hash(binary) when is_binary(binary) do
    Native.Stats.record()
    @nif.checksum(binary)
  end

  def version, do: @nif.version()
end
