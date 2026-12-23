defmodule Hotcode.Store do
  @moduledoc """
  Persists applied patches so they survive a restart.

  A hot-loaded module lives only in memory. If the node restarts from the old
  release it boots the OLD code, silently undoing the deploy. With
  `config :hotcode, store_dir: "/var/lib/my_app/hotcode"` every applied patch is
  written to disk and re-applied during boot, before your own application starts.

  ## The store directory is untrusted input

  Whoever can write there must not be able to run code or pick what runs:

    * a patch is stored as the **raw signed envelope**, nothing else. What gets
      loaded, what it replaces and in which order all come from the verified
      statement, never from other fields in the file
    * at boot each envelope is verified again against the trusted keys (signatures,
      audience, patch hash, module policy). Expiry is skipped, since the patch is
      old by design; replay order is enforced instead: sequence numbers must
      strictly increase across files
    * a patch only applies while it still fits: for each module the installed beam
      must be the statement's `base` (release not rebuilt yet) or already the
      patch's own version. Anything else means the release moved on: that patch and every
      later one are renamed (`.superseded-TIME` when the release contains their code,
      `.rejected-TIME` otherwise) and never replayed
    * files are never decoded as Erlang terms in production (that can exhaust the
      atom table and crash every boot). Unsigned `.patch` term files exist only for
      `unsafe_allow_unsigned` test setups
    * a node started locked (`locked: true`) replays nothing

  Writing here can still *delete* patches (a downgrade to the release's code) or
  fill the disk. Protect the directory with file permissions.

  ## Nodes without a durable disk: `store_fetch`

  A container on an ephemeral disk (ECS/Fargate, a Kubernetes pod without a volume, a Fly
  machine without one) loses `store_dir` when it is replaced, and boots the image's code. With

      config :hotcode, store_fetch: {MyApp.Patches, :fetch, []}

  the node asks that function at boot, before your application starts, for the signed envelopes
  it should be running, and re-applies them like stored ones. The function returns
  `{:ok, [envelope_binary]}` (or a plain list); `{:error, _}` or a crash is logged and nothing is
  fetched. `fetch_dir/1` is a ready-made one for a directory (a mounted volume, an image layer):
  `store_fetch: {Hotcode.Store, :fetch_dir, ["/mnt/patches"]}`.

  A fetched envelope gets exactly the checks of a stored one: full verification against the
  trusted keys and policy (signatures, audience, patch hash, module policy; expiry skipped),
  strictly increasing `seq` (they are replayed in `seq` order, merged with whatever `store_dir`
  holds; a `seq` already in `store_dir` is taken from there), and the `base` fit. Whoever
  controls the fetched list can therefore withhold or reorder patches, never run code the
  signers did not sign. A fetched envelope is verified before its `seq` is used for ordering;
  one that fails verification, that does not apply, or that claims the `seq` of a different
  envelope is skipped and reported on its own (`Hotcode.Audit` `:rejected`), and an exact copy
  of another is skipped silently. A fetched envelope never causes the files of `store_dir` to be
  discarded. The list must name what should be live: an envelope that was rolled back
  must be removed from it (a node with a durable `store_dir` remembers its own rollbacks; a fresh
  container does not). With `store_dir` set as well, fetched envelopes that apply are written
  there, so a peer can pull them (`convergence`).

  The function runs before your application (and maybe before `:inets`/`:ssl`) has started:
  start what it needs itself (`Application.ensure_all_started(:inets)`).
  """

  require Logger

  @doc "The configured `store_dir`, or `nil`."
  @spec dir() :: Path.t() | nil
  def dir, do: Application.get_env(:hotcode, :store_dir)

  @doc "Is persistence configured?"
  @spec enabled?() :: boolean()
  def enabled?, do: is_binary(dir())

  @doc false
  def save(bundle, from, envelope \\ nil) do
    cond do
      not enabled?() ->
        :disabled

      is_binary(envelope) ->
        write("hcp", envelope)

      true ->
        # unsigned: only possible with unsafe_allow_unsigned (tests, local dev)
        patch = %{
          version: bundle.version,
          otp: bundle.otp,
          elixir: bundle.elixir,
          modules: Map.new(bundle.modules, fn {m, %{binary: b}} -> {m, b} end),
          removed: bundle.removed,
          from: from
        }

        write("patch", :erlang.term_to_binary(patch, [:compressed]))
    end
  end

  defp write(ext, bytes) do
    path = numbered(ext)
    atomic_write(path, bytes)
    {:ok, path}
  end

  # the path of the next file: they are numbered in the order they are written
  defp numbered(ext),
    do: Path.join(dir(), "#{String.pad_leading(Integer.to_string(next_seq()), 6, "0")}.#{ext}")

  @doc "Highest accepted `seq`, kept on disk so a restart cannot reopen the replay window."
  # The path is `store_dir` (operator configuration) and a fixed file name.
  # sobelow_skip ["Traversal.FileModule"]
  def read_seq do
    with dir when is_binary(dir) <- dir(),
         {:ok, text} <- File.read(Path.join(dir, "seq")),
         {n, _} <- Integer.parse(text) do
      n
    else
      _ -> 0
    end
  end

  def write_seq(seq) do
    if enabled?() do
      atomic_write(Path.join(dir(), "seq"), Integer.to_string(max(seq, read_seq())))
    end

    :ok
  end

  @doc """
  The exact `seq` of every patch that was rolled back (a SET, not a maximum: rolling
  back the newest patch must not condemn the older ones that are still live). A stored
  envelope in this set is never replayed, so a rolled-back patch cannot come back at
  the next boot, even if someone copies its file back into the directory.

  These files live in the store directory, so someone who can write there can delete
  them: protect the directory (see the module docs).
  """
  # The path is `store_dir` (operator configuration) and a fixed file name.
  # sobelow_skip ["Traversal.FileModule"]
  def revoked do
    with dir when is_binary(dir) <- dir(),
         {:ok, text} <- File.read(Path.join(dir, "revoked")) do
      text
      |> String.split("\n", trim: true)
      |> Enum.flat_map(&revoked_seq/1)
      |> MapSet.new()
    else
      _ -> MapSet.new()
    end
  end

  defp revoked_seq(line) do
    case Integer.parse(line) do
      {n, ""} -> [n]
      _ -> []
    end
  end

  def revoke(seq) do
    if enabled?() do
      all =
        revoked() |> MapSet.put(seq) |> Enum.sort() |> Enum.map_join("\n", &Integer.to_string/1)

      atomic_write(Path.join(dir(), "revoked"), all <> "\n")
    end

    :ok
  end

  @doc false
  # a statement rolled back and then applied again (a retry armed by a signed resume): its stored
  # copy may replay at boot again
  def unrevoke(seq) do
    if enabled?() do
      all =
        revoked()
        |> MapSet.delete(seq)
        |> Enum.sort()
        |> Enum.map_join("\n", &Integer.to_string/1)

      atomic_write(Path.join(dir(), "revoked"), all <> "\n")
    end

    :ok
  end

  # a crash mid-write must never leave a truncated number that LOWERS a counter
  # The path is `store_dir` (operator configuration) and a name this module chose.
  # sobelow_skip ["Traversal.FileModule"]
  defp atomic_write(path, bytes) do
    File.mkdir_p!(Path.dirname(path))
    File.write!(path <> ".tmp", bytes)
    File.rename!(path <> ".tmp", path)
  end

  @doc """
  The signed envelopes kept here, oldest first, as `{:ok, [%{version:, seq:}]}`, or
  `{:error, :no_store}` when no `store_dir` is configured. A rolled-back patch is not listed.

  The labels are read from each envelope's statement WITHOUT verifying it: they say which file
  is which, nothing more. This is what a lagging peer asks for when it converges
  (`Hotcode.Cluster.Members`); the peer verifies the bytes itself, as for any deploy. A patch
  applied on a node without a `store_dir` is not kept anywhere after its deploy, so such a node
  has nothing to offer.
  """
  @spec stored() :: {:ok, [%{version: String.t(), seq: integer()}]} | {:error, :no_store}
  def stored do
    if enabled?() do
      revoked = revoked()

      labels =
        for file <- files(),
            Path.extname(file) == ".hcp",
            {:ok, label} <- [label(file)],
            not MapSet.member?(revoked, label.seq),
            do: label

      {:ok, labels}
    else
      {:error, :no_store}
    end
  end

  @doc """
  The raw bytes of the stored signed envelope whose statement names `version` (the newest one if
  several do). Unverified: whoever receives it must verify it (`Hotcode.Loader.deploy_binary/2`).
  """
  @spec envelope(String.t()) :: {:ok, binary()} | {:error, :no_store | :not_stored}
  def envelope(version) when is_binary(version) do
    if enabled?() do
      revoked = revoked()

      files()
      |> Enum.filter(&(Path.extname(&1) == ".hcp"))
      |> Enum.reverse()
      |> Enum.find_value({:error, :not_stored}, &read_if(&1, version, revoked))
    else
      {:error, :no_store}
    end
  end

  defp read_if(file, version, revoked) do
    with {:ok, %{version: ^version, seq: seq}} <- label(file),
         false <- MapSet.member?(revoked, seq) do
      read_regular(file)
    else
      _ -> nil
    end
  end

  # the version and seq a stored envelope's statement names; a label, not a verification
  defp label(file) do
    with {:ok, bytes} <- read_regular(file),
         {:ok, %{statement: statement}} <- Hotcode.Envelope.unpack(bytes),
         {:ok, %{"version" => v, "seq" => seq}} when is_binary(v) and is_integer(seq) <-
           Hotcode.JSON.decode(statement) do
      {:ok, %{version: v, seq: seq}}
    else
      _ -> :error
    end
  rescue
    _ -> :error
  end

  @doc false
  # Removes the files of ONE rolled-back or undone patch: the one `save/3` wrote for it, and any
  # that holds its `seq` (a patch replayed at boot was not written by this run). Never "the newest
  # file": a patch that was not stored would take an earlier, still live one with it.
  # The paths are `store_dir` (operator configuration) and file names listed from it.
  # sobelow_skip ["Traversal.FileModule"]
  def drop(written, seq) do
    if enabled?() do
      for file <- files(), file == written or holds?(file, seq), do: File.rm(file)
    end

    :ok
  end

  defp holds?(_file, nil), do: false

  defp holds?(file, seq) do
    case Path.extname(file) do
      ".hcp" -> match?({:ok, %{seq: ^seq}}, label(file))
      # unsigned: its number is its seq
      ".patch" -> String.to_integer(Path.basename(file, ".patch")) == seq
    end
  end

  @doc """
  Re-applies stored patches, and the envelopes `store_fetch` returns. Called by the application
  at boot; never raises.
  """
  def reapply do
    cond do
      not enabled?() and fetch_hook() == nil ->
        :ok

      Hotcode.Guard.check() == {:error, :locked} ->
        Logger.warning("hotcode: node is locked; not replaying stored patches")

      true ->
        sources = sources()
        do_reapply(sources, 0, revoked())
        if enabled?() and Enum.any?(sources, &match?({:fetched, _, _, _}, &1)), do: renumber()
    end

    :ok
  rescue
    e ->
      Logger.error("hotcode: could not re-apply stored patches: #{Exception.message(e)}")
      :ok
  end

  # A fetched envelope is written after the local files, even when it is older than one of them.
  # Without the fetch source the next boot replays in file order and would refuse it as out of
  # order, so the file numbers are put back in seq order. Only after a replay that had fetched
  # envelopes: a store someone reordered by hand is still refused.
  # The paths are `store_dir` (operator configuration) and file names listed from it.
  # sobelow_skip ["Traversal.FileModule"]
  defp renumber do
    labelled =
      for file <- files(), Path.extname(file) == ".hcp", {:ok, %{seq: seq}} <- [label(file)] do
        {seq, file}
      end

    if labelled != Enum.sort(labelled) do
      for {_, file} <- Enum.sort(labelled), do: File.rename!(file, numbered("hcp"))
    end

    :ok
  end

  @doc """
  A `store_fetch` function for a directory: the `*.hcp` files in `dir`, in file-name order (the
  replay order is the statements' `seq` anyway). `{:ok, []}` when the directory does not exist.
  Only regular files are read (a symlink, a FIFO or a device is skipped, and a symlink is never
  followed), and only up to the envelope size cap (`Hotcode.Envelope.max_bytes/0`): a larger
  file is skipped.
  """
  @spec fetch_dir(Path.t()) :: {:ok, [binary()]}
  def fetch_dir(dir) do
    case File.ls(dir) do
      {:ok, names} ->
        {:ok,
         for(
           name <- Enum.sort(names),
           Path.extname(name) == ".hcp",
           {:ok, bin} <- [read_regular(Path.join(dir, name))],
           do: bin
         )}

      {:error, _} ->
        {:ok, []}
    end
  end

  # A regular file (checked with lstat: a symlink is not followed), read up to the envelope size
  # cap. The read itself is bounded too, in case the file is swapped after the lstat.
  # The paths are `store_dir` or the operator's `store_fetch` directory (configuration) and names
  # listed from them; every envelope read is verified before anything in it is used.
  # sobelow_skip ["Traversal.FileModule"]
  defp read_regular(path) do
    max = Hotcode.Envelope.max_bytes()

    with {:ok, %File.Stat{type: :regular, size: size}} when size <= max <- File.lstat(path),
         {:ok, {:ok, bytes}} when byte_size(bytes) <= max <-
           File.open(path, [:read, :binary, :raw], &:file.read(&1, max + 1)) do
      {:ok, bytes}
    else
      _ -> {:error, :not_a_regular_file_within_the_size_cap}
    end
  end

  defp fetch_hook do
    case Application.get_env(:hotcode, :store_fetch) do
      {m, f, a} when is_atom(m) and is_atom(f) and is_list(a) -> {m, f, a}
      _ -> nil
    end
  end

  # What to replay: the files of store_dir, plus what `store_fetch` returns. Without a
  # fetch the order is the files'; with one, everything is ordered by the statements'
  # seq (an unreadable local file last, where its verification fails), and a seq that store_dir
  # already holds is taken from store_dir.
  #
  # Whoever controls the fetch source must not be able to touch the local store, so a fetched
  # envelope is verified BEFORE its seq is used for ordering, and one that fails verification,
  # repeats another one, or claims the seq of a different envelope is dropped on its own.
  defp sources do
    local = if enabled?(), do: Enum.map(files(), &{:file, &1}), else: []

    case fetch_hook() && fetched() do
      nil -> local
      [] -> local
      fetched -> merge(local, fetched)
    end
  end

  defp merge(local, fetched) do
    have = Map.new(local, &{seq_of(&1), &1})

    new =
      fetched
      |> Enum.flat_map(&verified/1)
      |> Enum.reduce({[], %{}}, &dedupe(&1, &2, have))
      |> elem(0)
      |> Enum.reverse()

    Enum.sort_by(local ++ new, &(seq_of(&1) || :infinity))
  end

  defp verified({:fetched, i, bin} = source) do
    case Hotcode.Trust.verify(bin, mode: :stored) do
      {:ok, bundle, ctx} -> [{:fetched, i, bin, loaded(bundle, ctx)}]
      {:error, reason} -> refuse_fetched(source, {:verification_failed, reason})
    end
  rescue
    e -> refuse_fetched(source, {:verification_failed, Exception.message(e)})
  end

  # an equal seq with the same bytes is a copy (skipped); with other bytes it is refused
  defp dedupe(source, {kept, seen}, have) do
    seq = seq_of(source)
    sha = sha(source)

    case Map.get(seen, seq) || stored_sha(have[seq]) do
      nil ->
        {[source | kept], Map.put(seen, seq, sha)}

      ^sha ->
        {kept, seen}

      _other ->
        refuse_fetched(source, {:seq_conflict, seq})
        {kept, seen}
    end
  end

  defp sha({:fetched, _, bin, _}), do: Hotcode.Hash.file(bin)

  defp stored_sha(nil), do: nil

  defp stored_sha({:file, path}) do
    case read_regular(path) do
      {:ok, bytes} -> Hotcode.Hash.file(bytes)
      _ -> :unreadable
    end
  end

  defp refuse_fetched(source, reason) do
    Logger.error(
      "hotcode: fetched patch #{name(source)} rejected (#{inspect(reason, limit: 6)}); skipping it"
    )

    Hotcode.Audit.record(:rejected, %{
      stored_patch: name(source),
      reason: inspect(reason, limit: 6)
    })

    []
  end

  defp fetched do
    {m, f, a} = fetch_hook()

    case apply(m, f, a) do
      {:ok, list} when is_list(list) -> to_sources(list)
      list when is_list(list) -> to_sources(list)
      other -> fetch_failed(other)
    end
  rescue
    e -> fetch_failed(Exception.message(e))
  catch
    kind, reason -> fetch_failed({kind, reason})
  end

  defp to_sources(list) do
    for {bin, i} <- Enum.with_index(list, 1), is_binary(bin), do: {:fetched, i, bin}
  end

  defp fetch_failed(why) do
    Logger.error("hotcode: store_fetch failed (#{inspect(why, limit: 6)}); nothing fetched")
    Hotcode.Audit.record(:rejected, %{store_fetch: inspect(why, limit: 6)})
    []
  end

  defp seq_of({:file, path}) do
    case label(path) do
      {:ok, %{seq: seq}} -> seq
      _ -> nil
    end
  end

  # verified already (see `verified/1`)
  defp seq_of({:fetched, _, _, loaded}), do: elem(loaded, 3)

  defp name({:file, path}), do: Path.basename(path)
  defp name({:fetched, i, _}), do: "fetched ##{i}"
  defp name({:fetched, i, _, _}), do: "fetched ##{i}"

  defp do_reapply([], _prev_seq, _revoked), do: :ok

  # The path is `store_dir` (operator configuration) and a file name listed from it.
  # sobelow_skip ["Traversal.FileModule"]
  defp do_reapply([source | rest] = all, prev_seq, revoked) do
    with {:ok, bundle, force, seq, base, restart_apps, accept_major, signed} <- load(source),
         # rolled back since: forget it, but keep replaying anything that is still valid
         {:revoked, false} <- {:revoked, MapSet.member?(revoked, seq)},
         true <- seq > prev_seq or {:error, {:out_of_order, seq, prev_seq}},
         false <- stale?(bundle, base),
         {:ok, _} <-
           Hotcode.Loader.deploy(bundle,
             store: false,
             # so that a rollback after this boot revokes it, as it would have before
             seq: seq,
             force: force,
             boot: true,
             restart_apps: restart_apps,
             accept_major: accept_major,
             remove_apps: signed[:remove_apps] || %{},
             # the stack entry keeps what the statement signed, as it did before the restart
             requires: signed[:requires] || [],
             auto_rollback: signed[:auto_rollback],
             rollout: signed[:rollout]
           ) do
      Logger.info("hotcode: re-applied #{label_of(source)} patch #{bundle.version}")
      keep(source)
      do_reapply(rest, seq, revoked)
    else
      {:revoked, true} ->
        Logger.info(
          "hotcode: #{label_of(source)} patch #{name(source)} was rolled back; dropping it"
        )

        drop_revoked(source)
        do_reapply(rest, prev_seq, revoked)

      true ->
        failed(all, source, :no_longer_fits_this_release, prev_seq, revoked)

      {:error, reason} ->
        failed(all, source, reason, prev_seq, revoked)
    end
  end

  # A fetched envelope that does not apply is skipped on its own: the fetch source must never be
  # able to make the node give up its local store. A local file that does not apply discards
  # itself and every later file.
  defp failed([_ | rest], {:fetched, _, _, _} = source, reason, prev_seq, revoked) do
    refuse_fetched(source, reason)
    do_reapply(rest, prev_seq, revoked)
  end

  # A new image baked from a hot-deployed tree (the advice for containers: hot patch now, bake
  # the image soon) contains the stored patches' code. They no longer fit, and nothing is wrong:
  # dropped as superseded, at info level, instead of rejected.
  defp failed(all, source, :no_longer_fits_this_release = reason, _prev_seq, _revoked) do
    if release_contains?(all),
      do: supersede(all, source),
      else: discard(all, source, reason)
  end

  defp failed(all, source, reason, _prev_seq, _revoked), do: discard(all, source, reason)

  # what the remaining stored patches would leave the code at, applied in order, is exactly what
  # this node runs
  defp release_contains?(all) do
    final =
      Enum.reduce_while(all, %{}, fn source, acc ->
        case load(source) do
          {:ok, bundle, _force, _seq, _base, _apps, _major, _signed} ->
            {:cont, Map.merge(acc, targets(bundle))}

          _ ->
            {:halt, :unknown}
        end
      end)

    is_map(final) and final != %{} and
      Enum.all?(final, fn {name, md5} -> current_md5(name) == md5 end)
  end

  defp supersede(all, source) do
    files = for {:file, file} <- all, do: file

    Logger.info(
      "hotcode: this release already contains stored patch #{name(source)} and #{length(files) - 1} later one(s) (an image baked after hot deploys); dropping them as superseded"
    )

    Hotcode.Audit.record(:superseded, %{stored_patch: name(source), patches: length(files)})

    # kept, renamed, like a rejected file: nothing replays them, the evidence stays
    stamp = System.os_time(:second)
    Enum.each(files, &File.rename(&1, "#{&1}.superseded-#{stamp}"))
    :ok
  end

  # a fetched envelope is not ours to delete
  # The path is `store_dir` (operator configuration) and a file name listed from it.
  # sobelow_skip ["Traversal.FileModule"]
  defp drop_revoked({:file, file}), do: File.rm(file)
  defp drop_revoked(_fetched), do: :ok

  defp label_of({:file, _}), do: "stored"
  defp label_of({:fetched, _, _, _}), do: "fetched"

  # a fetched envelope that applied is kept in store_dir too (when there is one), where peers
  # converging forward can pull it and where its rollback can be remembered
  defp keep({:fetched, _, bin, _}), do: if(enabled?(), do: write("hcp", bin))
  defp keep(_), do: :ok

  # -> {:ok, bundle, force, seq, base}  where base: %{module_name => md5 | nil}
  # verified when it was fetched (see `verified/1`)
  defp load({:fetched, _, _, loaded}), do: loaded

  defp load({:file, file}), do: load_file(Path.extname(file), file)

  defp load_file(".hcp", file) do
    with {:ok, envelope} <- read_regular(file),
         {:ok, bundle, ctx} <- Hotcode.Trust.verify(envelope, mode: :stored) do
      loaded(bundle, ctx)
    else
      {:error, reason} -> {:error, {:verification_failed, reason}}
    end
  end

  defp load_file(".patch", file), do: load_legacy(file)

  defp loaded(bundle, ctx) do
    {:ok, bundle, ctx.force, ctx.seq, ctx.statement["base"] || %{},
     existing_atoms(ctx.restart_apps), ctx.accept_major,
     %{
       requires: ctx.requires,
       auto_rollback: ctx.auto_rollback,
       rollout: ctx.rollout,
       remove_apps: ctx.remove_apps
     }}
  end

  # Unsigned patches written by `Hotcode.Loader.deploy/2` itself, read back only when the node
  # runs with `unsafe_allow_unsigned` (tests and development).
  # The path is `store_dir` (operator configuration) and a file name listed from it.
  # sobelow_skip ["Misc.BinToTerm", "Traversal.FileModule"]
  defp load_legacy(file) do
    if Application.get_env(:hotcode, :unsafe_allow_unsigned, false) do
      patch = file |> File.read!() |> :erlang.binary_to_term()

      bundle = %Hotcode.Bundle{
        version: patch.version,
        otp: patch.otp,
        elixir: patch.elixir,
        removed: patch.removed,
        modules:
          Map.new(patch.modules, fn {m, b} ->
            {:ok, {_, md5}} = :beam_lib.md5(b)
            {m, %{md5: Base.encode16(md5), hash: Hotcode.Hash.code(b), binary: b}}
          end)
      }

      base = Map.new(patch.from, fn {m, md5} -> {Atom.to_string(m), md5} end)
      seq = file |> Path.basename() |> Path.rootname() |> String.to_integer()
      {:ok, bundle, true, seq, base, [], [], %{}}
    else
      {:error, :unsigned_stored_patch}
    end
  end

  # verified statement, so creating an atom for an application name is safe here: the names
  # come from a statement whose signatures were checked against the trusted keys
  # sobelow_skip ["DOS.StringToAtom"]
  defp existing_atoms(names), do: Enum.map(names, &String.to_atom/1)

  defp discard(all, source, reason) do
    Logger.error(
      "hotcode: #{label_of(source)} patch #{name(source)} rejected (#{inspect(reason, limit: 6)}); discarding it and later patches"
    )

    Hotcode.Audit.record(:rejected, %{
      stored_patch: name(source),
      reason: inspect(reason, limit: 6)
    })

    # kept, renamed, as evidence (and so one failure at boot does not destroy every patch for
    # good): they no longer match the *.hcp pattern, so nothing replays them. Only local files
    # are renamed: a fetched one is not ours.
    stamp = System.os_time(:second)
    for {:file, file} <- all, do: File.rename(file, "#{file}.rejected-#{stamp}")
    :ok
  end

  # A patch fits while every module it touches is still at the statement's `base`,
  # or already at the patch's own version.
  defp stale?(bundle, base) do
    Enum.any?(targets(bundle), fn {name, target} ->
      current = current_md5(name)
      current != target and current != base[name]
    end)
  end

  # what a patch leaves each module it touches at: its md5, or nil when it removes it
  defp targets(bundle) do
    to = Map.new(bundle.modules, fn {m, %{md5: md5}} -> {Atom.to_string(m), md5} end)
    Enum.reduce(bundle.removed, to, &Map.put(&2, Atom.to_string(&1), nil))
  end

  # Loaded code if any, else whatever the code path would load at first use.
  defp current_md5(name) do
    mod = String.to_existing_atom(name)

    case :code.is_loaded(mod) do
      {:file, _} -> Base.encode16(mod.module_info(:md5))
      false -> object_md5(mod)
    end
  rescue
    ArgumentError -> nil
  end

  defp object_md5(mod) do
    case :code.get_object_code(mod) do
      {^mod, bin, _} ->
        {:ok, {_, md5}} = :beam_lib.md5(bin)
        Base.encode16(md5)

      :error ->
        nil
    end
  end

  defp files do
    case File.ls(dir()) do
      {:ok, names} ->
        names
        |> Enum.filter(&(Path.extname(&1) in [".hcp", ".patch"] and numbered?(&1)))
        |> Enum.sort()
        |> Enum.map(&Path.join(dir(), &1))

      {:error, _} ->
        []
    end
  end

  defp numbered?(name), do: Path.rootname(name) =~ ~r/^\d+$/

  defp next_seq do
    case files() |> List.last() do
      nil -> 1
      path -> path |> Path.basename() |> Path.rootname() |> String.to_integer() |> Kernel.+(1)
    end
  end
end
