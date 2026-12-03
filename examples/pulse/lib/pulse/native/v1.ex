defmodule Pulse.Native.V1 do
  @moduledoc """
  The Rust library (crate `native/crates/v1`) is embedded in this module's beam when it is
  compiled, and written to a fresh temporary file when the module loads. A patch carries only
  beams, so this is how a NIF travels in one.
  """
  @on_load :load_nif

  @so_path Path.expand("../../../native/priv/nif_v1.so", __DIR__)
  @external_resource @so_path
  @so File.read!(@so_path)

  def load_nif do
    # a fresh file every time (OS pid + counter): never overwrite a library that may be mapped
    path =
      Path.join(
        System.tmp_dir!(),
        "pulse_nif_v1_#{System.pid()}_#{System.unique_integer([:positive])}"
      )

    File.write!(path <> ".so", @so)
    result = :erlang.load_nif(String.to_charlist(path), 0)
    File.rm(path <> ".so")
    result
  end

  def checksum(_binary), do: :erlang.nif_error(:nif_not_loaded)
  def version, do: :erlang.nif_error(:nif_not_loaded)
end
