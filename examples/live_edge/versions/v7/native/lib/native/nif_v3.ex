defmodule Native.Nif.V3 do
  @moduledoc """
  A buggy NIF (see the crate), shipped the same way.

  A Rustler NIF whose shared library is EMBEDDED in this module's beam at compile time and
  written to a fresh temporary file when the module loads. A patch carries only beams, so this
  is how a new NIF travels in one. (A real project can ship the library in `priv/` instead and
  load it with `use Rustler`; Hotcode only cares that this is a NEW module.)

  The crate is in `native/crates/v3`; `demo.exs` builds it once with cargo and puts the library
  at `native/priv/nif_v3.so`.
  """
  @on_load :load_nif

  @so_path Path.expand("../../priv/nif_v3.so", __DIR__)
  @external_resource @so_path
  @so File.read!(@so_path)

  def load_nif do
    # a fresh file every time: never rewrite a library that may still be mapped
    base =
      Path.join(
        System.tmp_dir!(),
        "edge_nif_v3_#{System.os_time(:microsecond)}_#{:erlang.phash2(@so)}"
      )

    File.write!(base <> ".so", @so)
    :erlang.load_nif(String.to_charlist(base), 0)
  end

  def checksum(_binary), do: :erlang.nif_error(:nif_not_loaded)
  def version, do: :erlang.nif_error(:nif_not_loaded)
end
