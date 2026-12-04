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
      patch's own version. Anything else means the release moved on, and that patch
      and every later one are discarded
    * files are never decoded as Erlang terms in production (that can exhaust the
      atom table and crash every boot). Legacy `.patch` term files exist only for
      `unsafe_allow_unsigned` test setups
    * a node started locked (`locked: true`) replays nothing

  Writing here can still *delete* patches (a downgrade to the release's code) or
  fill the disk. Protect the directory with file permissions.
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
    path = Path.join(dir(), "#{String.pad_leading(Integer.to_string(next_seq()), 6, "0")}.#{ext}")
    atomic_write(path, bytes)
    :ok
  end

  @doc "Highest accepted `seq`, kept on disk so a restart cannot reopen the replay window."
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
  def revoked do
    with dir when is_binary(dir) <- dir(),
         {:ok, text} <- File.read(Path.join(dir, "revoked")) do
      text
      |> String.split("\n", trim: true)
      |> Enum.flat_map(fn line ->
        case Integer.parse(line) do
          {n, ""} -> [n]
          _ -> []
        end
      end)
      |> MapSet.new()
    else
      _ -> MapSet.new()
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
    case label(file) do
      {:ok, %{version: ^version, seq: seq}} ->
        if MapSet.member?(revoked, seq), do: nil, else: File.read(file)

      _ ->
        nil
    end
  end

  # the version and seq a stored envelope's statement names; a label, not a verification
  defp label(file) do
    with {:ok, bytes} <- File.read(file),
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
  def drop_last do
    if enabled?(), do: files() |> List.last() |> then(&(&1 && File.rm(&1)))
    :ok
  end

  @doc "Re-applies stored patches. Called by the application at boot; never raises."
  def reapply do
    cond do
      not enabled?() ->
        :ok

      Hotcode.Guard.check() == {:error, :locked} ->
        Logger.warning("hotcode: node is locked; not replaying stored patches")

      true ->
        do_reapply(files(), 0, revoked())
    end

    :ok
  rescue
    e ->
      Logger.error("hotcode: could not re-apply stored patches: #{Exception.message(e)}")
      :ok
  end

  defp do_reapply([], _prev_seq, _revoked), do: :ok

  defp do_reapply([file | rest] = all, prev_seq, revoked) do
    with {:ok, bundle, force, seq, base, restart_apps, accept_major, signed} <- load(file),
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
             # the stack entry keeps what the statement signed, as it did before the restart
             requires: signed[:requires] || [],
             auto_rollback: signed[:auto_rollback],
             rollout: signed[:rollout]
           ) do
      Logger.info("hotcode: re-applied stored patch #{bundle.version}")
      do_reapply(rest, seq, revoked)
    else
      {:revoked, true} ->
        Logger.info("hotcode: stored patch #{Path.basename(file)} was rolled back; dropping it")
        File.rm(file)
        do_reapply(rest, prev_seq, revoked)

      true ->
        discard(all, file, :no_longer_fits_this_release)

      {:error, reason} ->
        discard(all, file, reason)
    end
  end

  # -> {:ok, bundle, force, seq, base}  where base: %{module_name => md5 | nil}
  defp load(file) do
    case Path.extname(file) do
      ".hcp" ->
        with {:ok, envelope} <- File.read(file),
             {:ok, bundle, ctx} <- Hotcode.Trust.verify(envelope, mode: :stored) do
          {:ok, bundle, ctx.force, ctx.seq, ctx.statement["base"] || %{},
           existing_atoms(ctx.restart_apps), ctx.accept_major,
           %{requires: ctx.requires, auto_rollback: ctx.auto_rollback, rollout: ctx.rollout}}
        else
          {:error, reason} -> {:error, {:verification_failed, reason}}
        end

      ".patch" ->
        load_legacy(file)
    end
  end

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

  # verified statement, so creating an atom for an application name is safe here
  defp existing_atoms(names), do: Enum.map(names, &String.to_atom/1)

  defp discard(all, file, reason) do
    Logger.error(
      "hotcode: stored patch #{Path.basename(file)} rejected (#{inspect(reason, limit: 6)}); discarding it and later patches"
    )

    Hotcode.Audit.record(:rejected, %{
      stored_patch: Path.basename(file),
      reason: inspect(reason, limit: 6)
    })

    # kept, renamed, as evidence (and so one failure at boot does not destroy every patch for
    # good): they no longer match the *.hcp pattern, so nothing replays them
    stamp = System.os_time(:second)
    Enum.each(all, &File.rename(&1, "#{&1}.rejected-#{stamp}"))
  end

  # A patch fits while every module it touches is still at the statement's `base`,
  # or already at the patch's own version.
  defp stale?(bundle, base) do
    to = Map.new(bundle.modules, fn {m, %{md5: md5}} -> {Atom.to_string(m), md5} end)
    to = Enum.reduce(bundle.removed, to, &Map.put(&2, Atom.to_string(&1), nil))

    Enum.any?(to, fn {name, target} ->
      current = current_md5(name)
      current != target and current != base[name]
    end)
  end

  # Loaded code if any, else whatever the code path would load at first use.
  defp current_md5(name) do
    mod = String.to_existing_atom(name)

    case :code.is_loaded(mod) do
      {:file, _} ->
        Base.encode16(mod.module_info(:md5))

      false ->
        case :code.get_object_code(mod) do
          {^mod, bin, _} ->
            {:ok, {_, md5}} = :beam_lib.md5(bin)
            Base.encode16(md5)

          :error ->
            nil
        end
    end
  rescue
    ArgumentError -> nil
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
