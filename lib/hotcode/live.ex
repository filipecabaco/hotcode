defmodule Hotcode.Live do
  @moduledoc false
  # What the hot patches live on a node made of its code, and whether another node runs the same.
  #
  # A release name says nothing by itself: an image baked after hot deploys contains their code
  # under no name at all, and a node that missed a patch can still carry the name of a later one.
  # So nodes compare code. `entries/2` is what a node tells a peer about its stack, `contained/2`
  # is what the peer concludes about itself, and `differing/2` is what a roll asks its targets.
  #
  # A module's code is `{md5, hash}` (`nil`: the module is not there). The MD5 is what the VM
  # reports for loaded code; the hash (`Hotcode.Hash.code/1`) ignores build paths, so an image
  # built in another directory than the patch still counts as the same code.

  @type code :: {String.t(), String.t() | nil} | nil | :unknown

  @doc """
  The live patches of a stack (newest first, as the loader keeps it), oldest first:
  `[%{version:, seq:, code: %{module_name => code}}]`, where `code` is what that patch left each
  module it touched at. `current` gives the code a module runs now.
  """
  def entries(stack, current) do
    {entries, _} =
      Enum.reduce(stack, {[], %{}}, fn entry, {acc, later} ->
        before = before(entry)
        # what a later patch found is what this one left; untouched since: what runs now
        left =
          Map.new(before, fn {m, _} -> {m, Map.get_lazy(later, m, fn -> current.(m) end)} end)

        code = Map.new(left, fn {m, c} -> {Atom.to_string(m), c} end)
        {[%{version: entry.version, seq: entry.seq, code: code} | acc], Map.merge(later, before)}
      end)

    entries
  end

  # the code each module this entry touched had before it
  defp before(entry) do
    added =
      for %{modules: mods} <- Map.get(entry, :new_apps, []), m <- mods, into: %{}, do: {m, nil}

    entry.previous
    |> Map.merge(Map.get(entry, :removed_code, %{}))
    |> Map.new(fn {m, bin} -> {m, code(bin)} end)
    |> Map.merge(added)
  end

  @doc "The code of a beam, `nil` for no beam, `:unknown` for one that could not be read."
  def code(nil), do: nil
  def code(:unavailable), do: :unknown

  def code(bin) do
    {:ok, {_, md5}} = :beam_lib.md5(bin)
    {Base.encode16(md5), Hotcode.Hash.code(bin)}
  end

  @doc "What all the entries together left the modules they touched at."
  def final(entries), do: Enum.reduce(entries, %{}, &Map.merge(&2, &1.code))

  @doc """
  The versions of the peer's `entries` whose code this node runs already: the longest run of
  patches, from the oldest, after which every module they touched is what `mine` says it is here.
  """
  def contained(entries, mine) do
    {_, _, contained} =
      Enum.reduce(entries, {%{}, [], []}, fn entry, {code, seen, contained} ->
        code = Map.merge(code, entry.code)
        seen = [entry.version | seen]
        {code, seen, if(differing(code, mine) == [], do: seen, else: contained)}
      end)

    Enum.reverse(contained)
  end

  @doc "The modules of `code` that `mine` does not run as given."
  def differing(code, mine),
    do: for({name, theirs} <- code, not same?(theirs, mine.(name)), do: name) |> Enum.sort()

  defp same?({md5, _}, {md5, _}), do: true
  defp same?({_, hash}, {_, hash}) when is_binary(hash), do: true
  defp same?(nil, nil), do: true
  defp same?(_, _), do: false

  @doc """
  The code this node runs for a module name. `tracked` holds the beams hot deploys loaded
  (`Hotcode.Loader.tracked/0`); any other is on disk.
  """
  def here(tracked) do
    fn name ->
      case existing(name) do
        nil -> nil
        mod -> running(mod, tracked)
      end
    end
  end

  @doc false
  # asked by a roll on each of its targets: which of these modules differ here
  def differing_here(code), do: differing(code, here(Hotcode.Loader.tracked()))

  @doc false
  def running(mod, tracked) do
    case :code.is_loaded(mod) do
      # a patch removed it: its beam may still be on disk
      false -> if removed?(mod), do: nil, else: code(on_disk(mod))
      _ -> loaded(Base.encode16(mod.module_info(:md5)), code(tracked[mod] || on_disk(mod)))
    end
  end

  defp removed?(mod),
    do: mod in Map.get(:persistent_term.get({Hotcode.Loader, :modules}, %{}), :removed, [])

  # the hash is only this code's when the beam found is the one that is loaded
  defp loaded(md5, {md5, _} = code), do: code
  defp loaded(md5, _other), do: {md5, nil}

  defp on_disk(mod) do
    case :code.get_object_code(mod) do
      {^mod, bin, _} -> bin
      :error -> nil
    end
  end

  # a name that was never an atom here cannot be a module of this node
  defp existing(name) do
    String.to_existing_atom(name)
  rescue
    ArgumentError -> nil
  end
end
