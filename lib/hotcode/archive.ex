defmodule Hotcode.Archive do
  @moduledoc """
  Writes and reads the `.tar.gz` format of envelopes and bundles. Reading handles data that has
  NOT been authenticated yet, so it must not let that data exhaust memory or time.

  `:erl_tar` is not used to read: it has no output limit on the gzip layer, and it turns pax and
  GNU long-name records into charlists (16 bytes per character on a 64-bit VM), so a few KB of
  gzip could cost gigabytes before any signature is looked at. This module reads a small subset
  of ustar instead:

    * the gzip layer is inflated in bounded steps, up to `max` bytes (128 MB by default)
    * only regular files (typeflag `0` or NUL); any other entry type, including pax (`x`, `g`)
      and GNU (`L`, `K`) extension headers, links and directories, refuses the whole archive
    * a name is the ustar `prefix` and `name` fields joined by `/`, at most 255 bytes, made only
      of `A-Z a-z 0-9 . _ - + @ /`; no absolute path, no empty, `.` or `..` component
    * at most 4096 entries, no name twice, every header checksum must match
    * file contents are returned as sub-binaries of the inflated tar (no copies)

  `pack/1` writes exactly this subset, so everything it packs reads back. Archives written by
  `:erl_tar.create/3` with such names (what earlier versions produced) read too.
  """

  @max_bytes 128 * 1024 * 1024
  @max_entries 4096
  @max_name 255
  @block 512

  @type files :: %{String.t() => binary()}

  @doc "The reader's limits: inflated tar bytes, entries, name bytes."
  def limits, do: %{max_bytes: @max_bytes, max_entries: @max_entries, max_name: @max_name}

  @doc """
  Reads a gzip-compressed ustar archive into `%{name => contents}`. Errors: `:too_large` (the
  inflated tar exceeds `max` bytes), `:bad_gzip`, `{:bad_archive, reason}`.
  """
  @spec extract(binary(), pos_integer()) :: {:ok, files()} | {:error, term()}
  def extract(binary, max \\ @max_bytes) when is_binary(binary) do
    with {:ok, tar} <- gunzip(binary, max), do: untar(tar)
  end

  @doc """
  Packs `[{name, contents}]` (names as strings or charlists) into a gzip-compressed ustar archive
  that `extract/2` reads. Raises `ArgumentError` for a name `extract/2` would refuse, or for more
  entries than it accepts.
  """
  @spec pack([{String.t() | charlist(), binary()}]) :: binary()
  def pack(files) do
    if length(files) > @max_entries, do: raise(ArgumentError, "too many entries for one archive")

    entries =
      for {name, data} <- files do
        name = to_string(name)
        :ok = valid_name!(name)
        [header(name, byte_size(data)), data, padding(byte_size(data))]
      end

    :zlib.gzip([entries, <<0::size(2 * @block * 8)>>])
  end

  defp valid_name!(name) do
    case check_name(name) do
      :ok -> :ok
      {:error, reason} -> raise ArgumentError, "cannot pack #{inspect(name)}: #{inspect(reason)}"
    end
  end

  # -- writing ------------------------------------------------------------------

  defp header(name, size) do
    {prefix, short} = split_name(name)

    bin =
      IO.iodata_to_binary([
        pad(short, 100),
        octal(0o644, 8),
        octal(0, 8),
        octal(0, 8),
        octal(size, 12),
        octal(0, 12),
        "        ",
        "0",
        pad("", 100),
        "ustar\0",
        "00",
        pad("", 32),
        pad("", 32),
        octal(0, 8),
        octal(0, 8),
        pad(prefix, 155),
        pad("", 12)
      ])

    <<pre::binary-size(148), _::binary-size(8), post::binary>> = bin
    <<pre::binary, octal(checksum(bin), 7)::binary, " ", post::binary>>
  end

  # names up to 100 bytes go in `name`; longer ones are split at a `/` into prefix (<= 155 bytes)
  # and name (<= 100 bytes), as ustar defines
  defp split_name(name) when byte_size(name) <= 100, do: {"", name}

  defp split_name(name) do
    name
    |> :binary.matches("/")
    |> Enum.reverse()
    |> Enum.find(fn {at, 1} -> fits_split?(name, at) end)
    |> split_at(name)
  end

  defp split_at({at, 1}, name),
    do: {binary_part(name, 0, at), binary_part(name, at + 1, byte_size(name) - at - 1)}

  defp split_at(nil, name),
    do: raise(ArgumentError, "cannot pack #{inspect(name)}: name too long for ustar")

  defp fits_split?(name, at), do: at <= 155 and byte_size(name) - at - 1 <= 100

  defp pad(bin, width), do: [bin, :binary.copy(<<0>>, width - byte_size(bin))]

  defp octal(n, width) do
    digits = Integer.to_string(n, 8)
    String.duplicate("0", width - 1 - byte_size(digits)) <> digits <> <<0>>
  end

  defp padding(size), do: :binary.copy(<<0>>, rem(@block - rem(size, @block), @block))

  # header checksum: the sum of all bytes with the checksum field counted as eight spaces
  defp checksum(<<pre::binary-size(148), _::binary-size(8), post::binary>>),
    do: byte_sum(pre, 0) + 8 * ?\s + byte_sum(post, 0)

  defp byte_sum(<<b, rest::binary>>, acc), do: byte_sum(rest, acc + b)
  defp byte_sum(<<>>, acc), do: acc

  # -- reading ------------------------------------------------------------------

  defp untar(tar) do
    case entries(tar, 0, %{}) do
      {:ok, files} -> {:ok, files}
      {:error, reason} -> {:error, {:bad_archive, reason}}
    end
  end

  # end of archive: a zero block, or the end of the data (some writers omit the trailer)
  defp entries(tar, at, acc) when byte_size(tar) - at < @block, do: {:ok, acc}

  defp entries(tar, at, acc) do
    case binary_part(tar, at, @block) do
      <<0::size(@block * 8)>> -> {:ok, acc}
      header -> entry(tar, at, header, acc)
    end
  end

  defp entry(_tar, _at, _header, acc) when map_size(acc) >= @max_entries,
    do: {:error, :too_many_entries}

  defp entry(tar, at, header, acc) do
    with {:ok, name, size} <- parse_header(header),
         :ok <- unique(name, acc),
         {:ok, data} <- contents(tar, at + @block, size) do
      entries(tar, at + @block + size + byte_size(padding(size)), Map.put(acc, name, data))
    end
  end

  defp unique(name, acc) do
    if Map.has_key?(acc, name), do: {:error, {:duplicate, name}}, else: :ok
  end

  defp contents(tar, from, size) when from + size <= byte_size(tar),
    do: {:ok, binary_part(tar, from, size)}

  defp contents(_tar, _from, _size), do: {:error, :truncated}

  # ustar header fields, by offset: name 0..99, size 124..135, chksum 148..155, typeflag 156,
  # magic 257..262, prefix 345..499
  defp parse_header(header) do
    with :ok <- regular(:binary.at(header, 156)),
         :ok <- ustar(binary_part(header, 257, 6)),
         {:ok, sum} <- number(binary_part(header, 148, 8)),
         :ok <- same_checksum(sum, header),
         {:ok, size} <- number(binary_part(header, 124, 12)) do
      full_name(
        cstring(binary_part(header, 345, 155)),
        cstring(binary_part(header, 0, 100)),
        size
      )
    end
  end

  defp regular(type) when type in [?0, 0], do: :ok
  defp regular(type), do: {:error, {:entry_type, <<type>>}}

  defp ustar("ustar\0"), do: :ok
  defp ustar("ustar "), do: :ok
  defp ustar(_), do: {:error, :not_ustar}

  defp same_checksum(sum, header) do
    if checksum(header) == sum, do: :ok, else: {:error, :checksum}
  end

  # an octal field: digits, then NUL or space padding; base-256 (binary) numbers are refused
  defp number(field) do
    case field |> cstring() |> String.trim() |> Integer.parse(8) do
      {n, ""} when n >= 0 -> {:ok, n}
      _ -> {:error, :bad_number}
    end
  end

  defp cstring(field) do
    case :binary.match(field, <<0>>) do
      {at, 1} -> binary_part(field, 0, at)
      :nomatch -> field
    end
  end

  defp full_name("", name, size), do: named(name, size)
  defp full_name(prefix, name, size), do: named(prefix <> "/" <> name, size)

  defp named(name, size) do
    with :ok <- check_name(name), do: {:ok, name, size}
  end

  defp check_name(name) when byte_size(name) == 0 or byte_size(name) > @max_name,
    do: {:error, {:bad_name, name}}

  # a leading `/` makes an empty first component, so this also refuses absolute paths
  defp check_name(name) do
    with true <- safe_chars?(name),
         false <- Enum.any?(String.split(name, "/"), &(&1 in ["", ".", ".."])) do
      :ok
    else
      _ -> {:error, {:bad_name, name}}
    end
  end

  defp safe_chars?(<<c, rest::binary>>) when c in ?a..?z or c in ?A..?Z or c in ?0..?9,
    do: safe_chars?(rest)

  defp safe_chars?(<<c, rest::binary>>) when c in [?., ?_, ?-, ?+, ?@, ?/], do: safe_chars?(rest)
  defp safe_chars?(<<>>), do: true
  defp safe_chars?(_), do: false

  # -- zlib ---------------------------------------------------------------------

  defp gunzip(binary, max), do: bounded_inflate(binary, max, 31, :bad_gzip)

  @doc false
  # bounded inflate of a zlib stream (not gzip): data inside a beam chunk
  def inflate_zlib(binary, max), do: bounded_inflate(binary, max, 15, :bad_zlib)

  defp bounded_inflate(binary, max, window, error) do
    z = :zlib.open()

    try do
      :zlib.inflateInit(z, window)
      inflate(z, :zlib.safeInflate(z, binary), [], 0, max, error)
    catch
      _, _ -> {:error, error}
    after
      :zlib.close(z)
    end
  end

  defp inflate(z, {state, out}, acc, size, max, error) when state in [:continue, :finished] do
    size = size + IO.iodata_length(out)
    acc = [acc | out]

    cond do
      size > max -> {:error, :too_large}
      state == :finished -> {:ok, IO.iodata_to_binary(acc)}
      true -> inflate(z, :zlib.safeInflate(z, []), acc, size, max, error)
    end
  end

  defp inflate(_z, _other, _acc, _size, _max, error), do: {:error, error}
end
