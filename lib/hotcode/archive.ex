defmodule Hotcode.Archive do
  @moduledoc """
  Reads `.tar.gz` data that has NOT been authenticated yet, without letting it
  exhaust memory. `:erl_tar` has no output limit, so a few hundred KB of gzip could
  otherwise expand to gigabytes before any signature is looked at. The gzip layer is
  inflated here in bounded steps; the tar layer is then read from the capped result.
  """

  @max_bytes 128 * 1024 * 1024

  @spec extract(binary(), pos_integer()) :: {:ok, %{String.t() => binary()}} | {:error, term()}
  def extract(binary, max \\ @max_bytes) when is_binary(binary) do
    with {:ok, tar} <- gunzip(binary, max), do: untar(tar)
  end

  # The tar is the output of `gunzip/2`, already capped at `max` bytes, and it is extracted to
  # memory (no file is written, so no path in it is ever used): what it yields is no larger than
  # the capped tar itself.
  # sobelow_skip ["DOS.Tar"]
  defp untar(tar) do
    case :erl_tar.extract({:binary, tar}, [:memory]) do
      {:ok, files} -> {:ok, Map.new(files, fn {name, data} -> {to_string(name), data} end)}
      {:error, reason} -> {:error, {:bad_archive, reason}}
    end
  end

  defp gunzip(binary, max) do
    z = :zlib.open()

    try do
      :zlib.inflateInit(z, 31)
      inflate(z, :zlib.safeInflate(z, binary), [], 0, max)
    catch
      _, _ -> {:error, :bad_gzip}
    after
      :zlib.close(z)
    end
  end

  defp inflate(z, {state, out}, acc, size, max) when state in [:continue, :finished] do
    size = size + IO.iodata_length(out)
    acc = [acc | out]

    cond do
      size > max -> {:error, :too_large}
      state == :finished -> {:ok, IO.iodata_to_binary(acc)}
      true -> inflate(z, :zlib.safeInflate(z, []), acc, size, max)
    end
  end

  defp inflate(_z, _other, _acc, _size, _max), do: {:error, :bad_gzip}
end
