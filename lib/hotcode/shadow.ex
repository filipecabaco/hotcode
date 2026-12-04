defmodule Hotcode.Shadow do
  @moduledoc false
  # A module of a patch, loaded under another name before the patch itself is loaded, so its
  # functions (a table's `upgrade/2` and `downgrade/2`, a `Hotcode.Versioned` chain, a struct's
  # defaults) can be run on copies of the live data while every process still runs the old code.
  # No process can reach a shadow: nothing refers to its name.
  #
  # The beam is renamed by rewriting atom 1 of its atom table (the module name) and every
  # occurrence of that atom in its literal table. Inside the shadow, `__MODULE__`, `%__MODULE__{}`
  # and remote calls to itself all name the shadow. Terms going in are renamed the same way
  # (`to_shadow/2`) and terms coming out are renamed back (`from_shadow/2`), so a clause that
  # matches `%__MODULE__{}` sees the live state as the real module would.
  #
  # What a shadow cannot reproduce: calls to OTHER modules of the same patch reach their old
  # versions (or nothing, for a new module). `raises_trusted` is false for a shadow whose code
  # calls another module of the patch: an exception raised inside it may come from that, and only
  # a run on the loaded code can tell. A module with `@on_load` is never shadowed (loading it
  # would run its hook).
  #
  # Fail safe: a module left without a shadow is not checked before loading, only after (load,
  # check, undo), so a release is never accepted on the strength of a check that did not run.
  # Any reason other than `@on_load` is unexpected (a beam this rewriting does not understand):
  # it is logged once per reason and reported as telemetry `[:hotcode, :shadow, :unavailable]`.
  #
  # Beam formats: the atom table (`AtU8`) has one length byte per atom up to OTP 27 and
  # compact-encoded lengths (negative count) from OTP 28. The literal table (`LitT`) is zlib
  # compressed up to OTP 27 (whose loader accepts nothing else) and may be stored uncompressed
  # from OTP 28. The rewritten chunk keeps the form it came in.

  require Logger

  @prefix "hotcode_shadow$"

  @type t :: %{real: module(), mod: module(), raises_trusted: boolean()}

  @doc false
  # Loads a shadow of each of `mods` that has a binary in the bundle. Returns
  # `%{real => shadow}` for the ones that could be loaded; the others are left out.
  @spec load(Hotcode.Bundle.t(), [module()]) :: %{module() => t()}
  def load(_bundle, []), do: %{}

  def load(bundle, mods) do
    patch = Map.keys(bundle.modules)

    for mod <- Enum.uniq(mods),
        %{binary: bin} <- [bundle.modules[mod]],
        {:ok, shadow} <- [load_one(mod, bin) |> report(mod)],
        into: %{} do
      {mod, %{real: mod, mod: shadow, raises_trusted: not calls_patch?(bin, mod, patch)}}
    end
  end

  defp report({:ok, _} = ok, _mod), do: ok
  # expected: loading a shadow would run the hook
  defp report({:error, :on_load}, _mod), do: :error

  defp report({:error, reason}, mod) do
    :telemetry.execute([:hotcode, :shadow, :unavailable], %{}, %{module: mod, reason: reason})
    key = {__MODULE__, :warned, kind(reason)}

    unless :persistent_term.get(key, false) do
      :persistent_term.put(key, true)

      Logger.warning(
        "hotcode: cannot load a shadow of #{inspect(mod)} (#{inspect(reason, limit: 8)}) on " <>
          "OTP #{:erlang.system_info(:otp_release)}; its table and state checks run after " <>
          "loading instead (load, check, undo). Logged once per reason."
      )
    end

    :error
  end

  defp kind(reason) when is_tuple(reason), do: elem(reason, 0)
  defp kind(reason), do: reason

  @doc false
  @spec unload(%{module() => t()}) :: :ok
  def unload(shadows) do
    for {_, %{mod: shadow}} <- shadows do
      :code.delete(shadow)
      # nothing runs it but the checks that already returned
      :code.purge(shadow)
    end

    :ok
  end

  @doc false
  # Runs `fun` with shadows of `mods` loaded, and unloads them afterwards whatever happens.
  def with_shadows(bundle, mods, fun) do
    shadows = load(bundle, mods)

    try do
      fun.(shadows)
    after
      unload(shadows)
    end
  end

  @doc false
  # One atom per module of a patch whose signatures were already checked (the shadow's name is
  # the real module's under a fixed prefix, and the same module always gets the same atom).
  # sobelow_skip ["DOS.StringToAtom"]
  def name(mod), do: String.to_atom(@prefix <> Atom.to_string(mod))

  @doc false
  # The live term as the shadow sees it: the real module's atom becomes the shadow's.
  def to_shadow(term, %{real: real, mod: shadow}), do: rename(term, real, shadow)

  @doc false
  # A term (a result, an error reason) back in the real module's terms. Strings get the same
  # treatment, so an exception message names the real module.
  def from_shadow(term, %{real: real, mod: shadow}) do
    term
    |> rename(shadow, real)
    |> rename_text(inspect(shadow), inspect(real))
    |> rename_text(Atom.to_string(shadow), Atom.to_string(real))
  end

  defp load_one(mod, bin) do
    shadow = name(mod)
    # a shadow left over by a check that did not finish
    :code.purge(shadow)
    :code.delete(shadow)
    :code.purge(shadow)

    with {:name, true} <- {:name, byte_size(Atom.to_string(shadow)) <= 255},
         {:ok, renamed} <- rename_beam(bin, shadow),
         {:ok, prepared} <-
           :code.prepare_loading([{shadow, ~c"hotcode-shadow://#{mod}", renamed}]),
         :ok <- :code.finish_loading(prepared) do
      {:ok, shadow}
    else
      {:name, false} -> {:error, :name_too_long}
      # prepare_loading refuses an @on_load module: it is not shadowed
      {:error, [{_, :on_load_not_allowed}]} -> {:error, :on_load}
      {:error, reason} -> {:error, {:load_failed, reason}}
      other -> {:error, {:load_failed, other}}
    end
  rescue
    e -> {:error, {:rewrite_failed, Exception.message(e)}}
  end

  # Does the code of `mod` call another module of the patch?
  defp calls_patch?(bin, mod, patch) do
    case :beam_lib.chunks(bin, [:imports]) do
      {:ok, {_, [imports: imports]}} ->
        Enum.any?(imports, fn {m, _f, _a} -> m != mod and m in patch end)

      _ ->
        true
    end
  end

  # -- beam rewriting --------------------------------------------------------------------------

  @drop [~c"Dbgi", ~c"Docs", ~c"ExCk", ~c"Abst", ~c"Meta"]

  defp rename_beam(bin, shadow) do
    {:ok, real, chunks} = :beam_lib.all_chunks(bin)

    chunks =
      chunks
      |> Enum.reject(fn {id, _} -> id in @drop end)
      |> Enum.map(fn
        {~c"AtU8", data} -> {~c"AtU8", rename_atom_table(data, shadow)}
        {~c"LitT", data} -> {~c"LitT", rename_literals(data, real, shadow)}
        other -> other
      end)

    :beam_lib.build_module(chunks)
  end

  # <<Count:32/signed, Atoms>>. A negative count means each length is a compact-encoded
  # integer (OTP 28+); a positive one, one length byte.
  defp rename_atom_table(<<count::signed-32, rest::binary>>, shadow) do
    new = Atom.to_string(shadow)

    if count < 0 do
      {len, rest} = decode_len(rest)
      <<_::binary-size(^len), tail::binary>> = rest
      <<count::signed-32, encode_len(byte_size(new))::binary, new::binary, tail::binary>>
    else
      <<len, _::binary-size(len), tail::binary>> = rest
      <<count::signed-32, byte_size(new), new::binary, tail::binary>>
    end
  end

  # compact term encoding, tag u (0)
  defp decode_len(<<n::4, 0::1, 0::3, rest::binary>>), do: {n, rest}
  defp decode_len(<<hi::3, 0::1, 1::1, 0::3, lo, rest::binary>>), do: {hi * 256 + lo, rest}

  defp encode_len(n) when n < 16, do: <<n::4, 0::4>>
  defp encode_len(n) when n < 2048, do: <<div(n, 256)::3, 0::1, 1::1, 0::3, rem(n, 256)>>

  # <<0:32, Count:32, (Size:32, Term)*>> uncompressed (OTP 28+), or
  # <<UncompressedSize:32, zlib(Count:32, (Size:32, Term)*)>>. Up to OTP 27 the loader only
  # reads the compressed form (it reports "corrupt literal table" otherwise), so the table is
  # written back in the form it was read.
  defp rename_literals(<<0::32, table::binary>>, real, shadow),
    do: <<0::32, rename_literal_table(table, real, shadow)::binary>>

  # The archive cap does not bound what a zlib stream inflates to, so the table is inflated in
  # bounded steps, up to @max_literals bytes (a beam whose literals are larger is not shadowed;
  # it is checked after loading instead, as for any module without a shadow).
  @max_literals 16 * 1024 * 1024

  defp rename_literals(<<size::32, _::binary>>, _real, _shadow) when size > @max_literals,
    do: raise(ArgumentError, "literal table larger than #{@max_literals} bytes")

  defp rename_literals(<<_size::32, compressed::binary>>, real, shadow) do
    case Hotcode.Archive.inflate_zlib(compressed, @max_literals) do
      {:ok, table} ->
        table = rename_literal_table(table, real, shadow)
        <<byte_size(table)::32, :zlib.compress(table)::binary>>

      {:error, reason} ->
        raise ArgumentError, "literal table: #{inspect(reason)}"
    end
  end

  # Literals are decoded without `:safe` because a literal may name atoms that do not exist yet,
  # and loading the module creates them anyway. A shadow is only made during a deploy
  # (`Hotcode.Loader` checks tables, versioned state and structs before loading), which runs after
  # `Hotcode.Trust.verify/2` accepted the full signature threshold; never in a `:plan`, which needs
  # one signature. The table was inflated within @max_literals bytes.
  # sobelow_skip ["Misc.BinToTerm"]
  defp rename_literal_table(<<count::32, rest::binary>>, real, shadow) do
    {terms, <<>>} =
      Enum.map_reduce(1..count//1, rest, fn _,
                                            <<size::32, term::binary-size(size), tail::binary>> ->
        new = term |> :erlang.binary_to_term() |> rename(real, shadow) |> :erlang.term_to_binary()
        {<<byte_size(new)::32, new::binary>>, tail}
      end)

    IO.iodata_to_binary([<<count::32>> | terms])
  end

  # -- term renaming ---------------------------------------------------------------------------

  defp rename(from, from, to), do: to
  defp rename(list, from, to) when is_list(list), do: rename_list(list, from, to)

  defp rename(tuple, from, to) when is_tuple(tuple),
    do: tuple |> Tuple.to_list() |> rename_list(from, to) |> List.to_tuple()

  defp rename(map, from, to) when is_map(map),
    do:
      map
      |> :maps.to_list()
      |> Map.new(fn {k, v} -> {rename(k, from, to), rename(v, from, to)} end)

  defp rename(other, _from, _to), do: other

  # improper lists too
  defp rename_list([h | t], from, to), do: [rename(h, from, to) | rename_list(t, from, to)]
  defp rename_list([], _from, _to), do: []
  defp rename_list(tail, from, to), do: rename(tail, from, to)

  defp rename_text(bin, from, to) when is_binary(bin), do: String.replace(bin, from, to)
  defp rename_text(list, from, to) when is_list(list), do: rename_text_list(list, from, to)

  defp rename_text(tuple, from, to) when is_tuple(tuple),
    do: tuple |> Tuple.to_list() |> rename_text_list(from, to) |> List.to_tuple()

  defp rename_text(map, from, to) when is_map(map),
    do: map |> :maps.to_list() |> Map.new(fn {k, v} -> {k, rename_text(v, from, to)} end)

  defp rename_text(other, _from, _to), do: other

  defp rename_text_list([h | t], from, to),
    do: [rename_text(h, from, to) | rename_text_list(t, from, to)]

  defp rename_text_list([], _from, _to), do: []
  defp rename_text_list(tail, from, to), do: rename_text(tail, from, to)
end
