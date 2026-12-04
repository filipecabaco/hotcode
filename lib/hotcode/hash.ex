defmodule Hotcode.Hash do
  @moduledoc """
  Two SHA-256 digests of a beam, for two different jobs.

    * `code/1`: digest of the chunks that define behaviour only (atoms, code,
      literals, imports, exports, funs, attributes). It ignores debug info, line
      tables and compile paths, so the same source compiled in another directory or
      on another machine gets the same digest. Used to decide *what changed*.
    * `file/1`: digest of the exact bytes. Used where bytes must not change
      unnoticed: the signature covers the patch by this digest.

  The VM itself only exposes MD5 for loaded modules (`module_info(:md5)`), so MD5
  still appears where a loaded module is compared with a beam. It is never used
  to authenticate anything.
  """

  @code_chunks [
    ~c"AtU8",
    ~c"Atom",
    ~c"Code",
    ~c"StrT",
    ~c"ImpT",
    ~c"ExpT",
    ~c"LitT",
    ~c"FunT",
    ~c"Attr"
  ]

  # Attributes that record WHERE a module was built rather than what it does.
  @build_attrs [:external_resource]

  @doc """
  SHA-256 (lowercase hex) of the behaviour-defining chunks of a beam. Stable across build
  directories and machines.

  ## Examples

      iex> {:ok, _mod, beam} = Hotcode.Hash.__beam_fixture__()
      iex> String.length(Hotcode.Hash.code(beam))
      64
  """
  @spec code(binary()) :: String.t()
  def code(beam) do
    {:ok, _mod, chunks} = :beam_lib.all_chunks(beam)

    chunks
    |> Enum.filter(fn {id, _} -> id in @code_chunks end)
    |> Enum.map(fn
      {~c"Attr", data} -> {~c"Attr", normalize_attrs(data)}
      other -> other
    end)
    |> Enum.sort()
    |> Enum.map(fn {id, data} -> [id, <<byte_size(data)::32>>, data] end)
    |> sha256()
  end

  # `@external_resource` holds absolute paths, so the same dependency built in two
  # directories would otherwise differ. `:safe` is not usable here: an attribute can name an atom
  # this VM has not seen yet, and the digest must not depend on which atoms exist. The beams
  # reach this only after the envelope's signatures were checked (`Trust.verify` unpacks the
  # bundle after `check_signatures`), or come from this node's own build and loaded code.
  # sobelow_skip ["Misc.BinToTerm"]
  defp normalize_attrs(data) do
    data
    |> :erlang.binary_to_term()
    |> Enum.reject(fn {key, _} -> key in @build_attrs end)
    |> :erlang.term_to_binary()
  end

  @doc "SHA-256 (lowercase hex) of the exact bytes, as signed."
  @spec file(binary()) :: String.t()
  def file(bytes), do: sha256(bytes)

  @doc """
  SHA-256 as lowercase hex.

  ## Examples

      iex> Hotcode.Hash.sha256("abc")
      "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
  """
  @spec sha256(iodata()) :: String.t()
  def sha256(data), do: :crypto.hash(:sha256, data) |> Base.encode16(case: :lower)

  @doc false
  # used by the doctest above: the beam of this very module, loaded from disk
  def __beam_fixture__ do
    {_, beam, _} = :code.get_object_code(__MODULE__)
    {:ok, __MODULE__, beam}
  end
end
