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

  # `@external_resource` holds absolute paths, so the same dependency built in two directories
  # would otherwise differ: the `Attr` chunk is hashed without those entries.
  #
  # The chunk comes from a beam no one may have authenticated yet (`mix hotcode.sign` and
  # `describe` read an envelope before anyone signed it; a `:plan` needs one signature, not the
  # threshold), so decoding it must create no atom and inflate nothing:
  #
  #   1. a chunk of at most 1 MB that is not a compressed term is decoded with `:safe` (no new
  #      atoms), the entries dropped, the rest encoded again. This is the digest of every
  #      earlier version.
  #   2. when that is refused (the chunk names an atom this VM does not have yet, which a
  #      legitimate attribute may do) or the chunk is larger, the top-level list is split into its
  #      elements by walking the external term format without decoding anything, and the
  #      `external_resource` elements are left out. For a chunk the compiler wrote (canonical
  #      encoding), these are exactly the bytes step 1 produces, so a node that lacks an atom gets
  #      the same digest as a builder that has it.
  #   3. anything else (a compressed term, a shape the walk does not know) is hashed as its raw
  #      bytes, nothing removed.
  @max_decoded_attrs 1024 * 1024

  defp normalize_attrs(<<131, 80, _::binary>> = data), do: data
  defp normalize_attrs(data) when byte_size(data) > @max_decoded_attrs, do: by_elements(data)

  defp normalize_attrs(data) do
    case safe_decode(data) do
      {:ok, attrs} when is_list(attrs) ->
        attrs |> Enum.reject(&build_attr?/1) |> :erlang.term_to_binary()

      _ ->
        by_elements(data)
    end
  end

  # `:safe` refuses any atom this VM does not have yet (and new external fun references), and
  # the clauses above only let through a chunk of at most 1 MB that is not a compressed term, so
  # this decoding creates no atom and inflates nothing.
  # sobelow_skip ["Misc.BinToTerm"]
  defp safe_decode(data) do
    {:ok, :erlang.binary_to_term(data, [:safe])}
  rescue
    ArgumentError -> :error
  end

  defp build_attr?({key, _}), do: key in @build_attrs
  defp build_attr?(_), do: false

  defp by_elements(<<131, 108, n::32, rest::binary>> = data) do
    case split(rest, n, []) do
      {:ok, elements, <<106>>} -> elements |> Enum.reject(&build_attr_bytes?/1) |> encode_list()
      _ -> data
    end
  end

  defp by_elements(data), do: data

  defp encode_list([]), do: <<131, 106>>

  defp encode_list(elements),
    do: IO.iodata_to_binary([<<131, 108, length(elements)::32>>, elements, <<106>>])

  @build_attr_names Enum.map(@build_attrs, &Atom.to_string/1)

  # a 2-tuple whose first element is one of the atoms in `@build_attrs`, in any atom encoding
  defp build_attr_bytes?(<<104, 2, tag, len, name::binary-size(len), _::binary>>)
       when tag in [115, 119],
       do: name in @build_attr_names

  defp build_attr_bytes?(<<104, 2, tag, len::16, name::binary-size(len), _::binary>>)
       when tag in [100, 118],
       do: name in @build_attr_names

  defp build_attr_bytes?(_), do: false

  # the byte spans of the next `n` terms
  defp split(bin, 0, acc), do: {:ok, Enum.reverse(acc), bin}
  defp split(bin, n, _acc) when n > byte_size(bin), do: :error

  defp split(bin, n, acc) do
    case skip(bin, 1) do
      {:ok, rest} ->
        split(rest, n - 1, [binary_part(bin, 0, byte_size(bin) - byte_size(rest)) | acc])

      :error ->
        :error
    end
  end

  # Skips `k` terms of the external term format, without decoding any of them. Tail recursive,
  # each term consumes at least one byte, so the work is bounded by the chunk's size. Pids,
  # ports, references, funs and anything unknown return `:error`.
  defp skip(bin, 0), do: {:ok, bin}
  defp skip(bin, k) when k > byte_size(bin), do: :error
  defp skip(<<97, r::binary>>, k), do: drop(r, 1, k - 1)
  defp skip(<<98, r::binary>>, k), do: drop(r, 4, k - 1)
  defp skip(<<99, r::binary>>, k), do: drop(r, 31, k - 1)
  defp skip(<<70, r::binary>>, k), do: drop(r, 8, k - 1)
  defp skip(<<t, len::16, r::binary>>, k) when t in [100, 107, 118], do: drop(r, len, k - 1)
  defp skip(<<t, len, r::binary>>, k) when t in [115, 119], do: drop(r, len, k - 1)
  defp skip(<<109, len::32, r::binary>>, k), do: drop(r, len, k - 1)
  defp skip(<<77, len::32, _bits, r::binary>>, k), do: drop(r, len, k - 1)
  defp skip(<<110, n, _sign, r::binary>>, k), do: drop(r, n, k - 1)
  defp skip(<<111, n::32, _sign, r::binary>>, k), do: drop(r, n, k - 1)
  defp skip(<<104, arity, r::binary>>, k), do: skip(r, k - 1 + arity)
  defp skip(<<105, arity::32, r::binary>>, k), do: skip(r, k - 1 + arity)
  defp skip(<<106, r::binary>>, k), do: skip(r, k - 1)
  # a list: its elements and its tail
  defp skip(<<108, n::32, r::binary>>, k), do: skip(r, k + n)
  defp skip(<<116, arity::32, r::binary>>, k), do: skip(r, k - 1 + 2 * arity)
  # an external fun: module, function, arity
  defp skip(<<113, r::binary>>, k), do: skip(r, k + 2)
  defp skip(_bin, _k), do: :error

  defp drop(r, n, k) when byte_size(r) >= n,
    do: skip(binary_part(r, n, byte_size(r) - n), k)

  defp drop(_r, _n, _k), do: :error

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
