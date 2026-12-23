defmodule Hotcode.Envelope do
  @moduledoc """
  The signed unit that is actually uploaded: a patch plus a statement about it plus
  signatures over the statement.

      envelope.hcp (tar, gzip)
        bundle.tgz        the patch (Hotcode.Bundle)
        statement.json    exact bytes that get signed
        signatures.json   [{"fp": key fingerprint, "sig": base64}, ...]

  The statement binds the patch to a purpose, so a stolen or intercepted envelope
  is worth as little as possible:

  | field | defeats |
  |---|---|
  | `bundle_sha256` | swapping the patch under a valid signature |
  | `audience` | replaying a staging patch against production |
  | `issued_at` / `expires_at` | using an old envelope later (default life: 15 min) |
  | `seq` (= `issued_at`, strictly increasing per node) | replay and downgrade to an older signed patch |
  | `base` (md5 of every module it replaces) | applying a patch built for a different release |
  | `force` | overriding analyzer blocks without the signers saying so |
  | `requires` | applying a release before the one it depends on (see `Hotcode.Cluster`) |
  | `restart_apps` | restarting an application in place without the signers saying so (see `Hotcode.AppSwap`) |
  | `accept_major` | a major version bump the signers did not accept (see `Hotcode.Semver`) |
  | `add_apps` (optional) | a new application started without the signers saying so (see `Hotcode.NewApps`) |
  | `remove_apps` (optional) | a dependency removed without the signers saying so, by name and version (see `Hotcode.RemovedApps`) |
  | `auto_rollback` (optional) | an automatic cluster-wide undo the signers did not authorize (see "Deadman rollback" in `Hotcode.Cluster.Members`) |
  | `rollout` (optional) | nodes spreading a release among themselves without the signers saying so, or outside the limits they set (see `Hotcode.Spread.Policy`) |

  Signers only need their private key. Nodes hold public keys only, so a
  compromised node cannot mint deploys for the others.
  """

  @sign_prefix "hotcode-v1-deploy\n"
  @default_ttl_ms 15 * 60_000

  @doc """
  Builds an unsigned envelope. Options: `:audience` (required), `:base`
  (`%{module_name => md5 | nil}`), `:ttl_ms`, `:force`, `:add_apps` (applications the patch adds, see
  `Hotcode.NewApps`), `:remove_apps` (`%{name => version}`, see `Hotcode.RemovedApps`), `:requires` (bundle versions that must
  already be live on EVERY node, see `Hotcode.Cluster`), `:auto_rollback`
  (`[after_ms: ms, attempts: n]`, the signed deadman policy), `:rollout` (the signed rollout
  policy, see `Hotcode.Spread.Policy.field/1`), `:restart_apps`, `:accept_major` (application
  names), `:now`. Without `:auto_rollback` or `:rollout` the statement has no such field.
  """
  def build(bundle_binary, opts) do
    {:ok, bundle} = Hotcode.Bundle.unpack(bundle_binary)
    now = Keyword.get_lazy(opts, :now, fn -> System.os_time(:millisecond) end)

    statement = %{
      "v" => 1,
      "type" => "deploy",
      "audience" => Keyword.fetch!(opts, :audience),
      "version" => bundle.version,
      "bundle_sha256" => Hotcode.Hash.file(bundle_binary),
      "issued_at" => now,
      "seq" => now,
      "expires_at" => now + Keyword.get(opts, :ttl_ms, @default_ttl_ms),
      "base" => Keyword.get(opts, :base, %{}),
      "force" => Keyword.get(opts, :force, false),
      "restart_apps" => opts |> Keyword.get(:restart_apps, []) |> Enum.map(&to_string/1),
      "accept_major" => opts |> Keyword.get(:accept_major, []) |> Enum.map(&to_string/1),
      "requires" => opts |> Keyword.get(:requires, []) |> Enum.map(&to_string/1)
    }

    # only when the patch adds an application
    statement =
      case opts |> Keyword.get(:add_apps, []) |> Enum.map(&to_string/1) do
        [] -> statement
        apps -> Map.put(statement, "add_apps", apps)
      end

    # only when it removes one
    statement =
      case Keyword.get(opts, :remove_apps, %{}) do
        none when map_size(none) == 0 -> statement
        apps -> Map.put(statement, "remove_apps", apps)
      end

    # only when asked for: a statement without a policy has no such field
    statement =
      case auto_rollback_field(Keyword.get(opts, :auto_rollback)) do
        nil -> statement
        policy -> Map.put(statement, "auto_rollback", policy)
      end

    # the same for the rollout policy (`Hotcode.Spread.Policy`): absent, no field at all
    statement =
      case Hotcode.Spread.Policy.field(Keyword.get(opts, :rollout)) do
        nil -> statement
        policy -> Map.put(statement, "rollout", policy)
      end

    pack(bundle_binary, Hotcode.JSON.encode!(statement), [])
  end

  defp auto_rollback_field(nil), do: nil

  defp auto_rollback_field(policy) when is_list(policy) or is_map(policy) do
    policy = Map.new(policy)
    ms = Map.get(policy, :after_ms) || raise ArgumentError, "auto_rollback needs :after_ms"

    case Map.get(policy, :attempts) do
      nil -> %{"after_ms" => ms}
      n -> %{"after_ms" => ms, "attempts" => n}
    end
  end

  @doc """
  Adds one signature (by the holder of `private_key`). Several signers may add theirs
  in turn.

  A signature means "run exactly this", so this refuses to sign unless the statement
  really describes the code in the envelope: the patch's SHA-256 must equal
  `bundle_sha256`, the patch must unpack, and its version must match. Without this a
  malicious first signer could hand the second signer an envelope whose statement is
  for different code than the one he inspects, and then swap the evil patch back in.
  Raises `ArgumentError` when the envelope is not signable.
  """
  def sign(envelope, private_key) when is_binary(private_key) do
    {:ok, %{bundle: bundle, statement: statement, signatures: sigs}} = unpack(envelope)
    :ok = signable!(bundle, statement)
    pub = Hotcode.Trust.public_from_private(private_key)
    fp = Hotcode.Trust.fingerprint(pub)
    sig = :crypto.sign(:eddsa, :none, @sign_prefix <> statement, [private_key, :ed25519])
    sigs = Enum.reject(sigs, &(&1["fp"] == fp)) ++ [%{"fp" => fp, "sig" => Base.encode64(sig)}]
    pack(bundle, statement, sigs)
  end

  defp signable!(bundle, statement_bytes) do
    st = statement!(statement_bytes)
    signable!(st["type"], bundle, st)
  end

  defp statement!(statement_bytes) do
    case Hotcode.JSON.decode(statement_bytes) do
      {:ok, %{} = st} -> st
      _ -> raise ArgumentError, "the statement is not valid JSON"
    end
  end

  defp signable!(type, bundle, _st) when type in ["rollback", "promote", "resume"] do
    if bundle == nil, do: :ok, else: raise(ArgumentError, "a #{type} must not carry code")
  end

  defp signable!("deploy", bundle, st) do
    with true <- is_binary(bundle) or {:error, "the envelope has no patch"},
         true <-
           Hotcode.Hash.file(bundle) == st["bundle_sha256"] or
             {:error, "the patch does not match the statement's bundle_sha256"},
         {:ok, b} <- Hotcode.Bundle.unpack(bundle),
         true <-
           b.version == st["version"] or
             {:error, "the patch version differs from the statement"} do
      :ok
    else
      {:error, msg} when is_binary(msg) -> raise ArgumentError, msg
      {:error, reason} -> raise ArgumentError, "the patch is not valid: #{inspect(reason)}"
    end
  end

  defp signable!(other, _bundle, _st),
    do: raise(ArgumentError, "unknown statement type #{inspect(other)}")

  @doc """
  What signing this envelope would authorize, as plain data: type, audience, version,
  expiry, whether it overrides safety checks, applications it may restart, the modules
  it replaces or removes, and who has signed already. `mix hotcode.sign` shows this
  and asks before signing.
  """
  def describe(envelope) do
    with {:ok, %{bundle: bundle, statement: statement, signatures: sigs}} <- unpack(envelope),
         {:ok, st} <- Hotcode.JSON.decode(statement) do
      mods = describe_bundle(bundle)

      {:ok,
       Map.merge(
         %{
           type: st["type"],
           audience: st["audience"],
           version: st["version"] || st["target_version"],
           issued_at: st["issued_at"] && DateTime.from_unix!(st["issued_at"], :millisecond),
           expires_at: st["expires_at"] && DateTime.from_unix!(st["expires_at"], :millisecond),
           seq: st["seq"],
           force: st["force"] == true,
           restart_apps: st["restart_apps"] || [],
           add_apps: st["add_apps"] || [],
           # as signed, whatever its shape: the signer has to see it
           remove_apps: describe_remove_apps(st["remove_apps"]),
           accept_major: st["accept_major"] || [],
           requires: st["requires"] || [],
           auto_rollback: describe_auto_rollback(st["auto_rollback"]),
           # raw, as signed: `Hotcode.Spread.Policy.describe/1` turns it into lines
           rollout: st["rollout"],
           release_seq: st["release_seq"],
           bundle_sha256: st["bundle_sha256"],
           signatures: length(sigs),
           patch_matches_statement:
             is_binary(bundle) and Hotcode.Hash.file(bundle) == st["bundle_sha256"]
         },
         mods
       )}
    else
      _ -> {:error, :unreadable_envelope}
    end
  end

  defp describe_bundle(bundle) do
    with true <- is_binary(bundle), {:ok, b} <- Hotcode.Bundle.unpack(bundle) do
      %{
        replaces: b.modules |> Map.keys() |> Enum.map(&inspect/1) |> Enum.sort(),
        removes:
          b.removed_names
          |> Enum.map(&String.replace_prefix(&1, "Elixir.", ""))
          |> Enum.sort(),
        versions: Enum.sort(b.versions),
        otp: b.otp,
        elixir: b.elixir
      }
    else
      _ -> %{}
    end
  end

  defp describe_remove_apps(nil), do: []

  defp describe_remove_apps(%{} = apps),
    do: apps |> Enum.map(fn {app, vsn} -> "#{app} #{inspect(vsn)}" end) |> Enum.sort()

  defp describe_remove_apps(other), do: [inspect(other)]

  # shown as it is signed, whatever its shape: the node judges the shape, the signer reads it
  defp describe_auto_rollback(nil), do: nil

  defp describe_auto_rollback(%{} = p),
    do: %{after_ms: p["after_ms"], attempts: p["attempts"]}

  defp describe_auto_rollback(other), do: %{after_ms: other, attempts: nil}

  @default_max_bytes 64 * 1024 * 1024

  @doc """
  The largest envelope `unpack/1` reads, in bytes: `config :hotcode, max_envelope_bytes:`
  (default 64 MB). A deploy is also capped at a fixed 64 MB, so a larger value has no effect
  on one.
  """
  def max_bytes, do: Application.get_env(:hotcode, :max_envelope_bytes, @default_max_bytes)

  @doc false
  # Every reader of an envelope goes through here, so the size cap applies before anything is
  # inflated, whoever the caller is (verification, the store, `describe` on a signer's machine).
  def unpack(binary) when is_binary(binary) do
    if byte_size(binary) > max_bytes(), do: {:error, :too_large}, else: do_unpack(binary)
  end

  defp do_unpack(binary) do
    with {:ok, files} <- Hotcode.Archive.extract(binary),
         %{"statement.json" => statement, "signatures.json" => sigs} <- files,
         {:ok, sigs} when is_list(sigs) <- Hotcode.JSON.decode(sigs) do
      {:ok, %{bundle: files["bundle.tgz"], statement: statement, signatures: sigs}}
    else
      {:error, reason} -> {:error, {:bad_envelope, reason}}
      _ -> {:error, :malformed_envelope}
    end
  end

  @doc """
  Builds an unsigned ROLLBACK envelope: a statement only, no code. It names the
  version it undoes (`:target_version`), so a replayed or stale request cannot peel
  off a different deploy, and it needs the same `threshold` of signers as a deploy.
  Options: `:audience`, `:target_version` (required), `:ttl_ms`, `:now`.
  """
  def build_rollback(opts) do
    now = Keyword.get_lazy(opts, :now, fn -> System.os_time(:millisecond) end)

    statement = %{
      "v" => 1,
      "type" => "rollback",
      "audience" => Keyword.fetch!(opts, :audience),
      "target_version" => Keyword.fetch!(opts, :target_version),
      "issued_at" => now,
      "seq" => now,
      "expires_at" => now + Keyword.get(opts, :ttl_ms, @default_ttl_ms)
    }

    pack(nil, Hotcode.JSON.encode!(statement), [])
  end

  @doc """
  Builds an unsigned PROMOTE envelope: a statement only, no code, that ends the canary phase of
  the release `version` deployed by the statement `release_seq`, when its rollout policy asks for
  a signed promote (`"require_promote": true`, see `Hotcode.Spread`). It needs the same `threshold`
  of signers as a deploy. Options: `:audience`, `:version`, `:release_seq` (required), `:ttl_ms`,
  `:now`.
  """
  def build_promote(opts) do
    now = Keyword.get_lazy(opts, :now, fn -> System.os_time(:millisecond) end)

    statement = %{
      "v" => 1,
      "type" => "promote",
      "audience" => Keyword.fetch!(opts, :audience),
      "version" => Keyword.fetch!(opts, :version),
      "release_seq" => Keyword.fetch!(opts, :release_seq),
      "issued_at" => now,
      "seq" => now,
      "expires_at" => now + Keyword.get(opts, :ttl_ms, @default_ttl_ms)
    }

    pack(nil, Hotcode.JSON.encode!(statement), [])
  end

  @doc """
  Builds an unsigned RESUME envelope: a statement only, no code, that lets the HALTED spread of
  the release `version` (deployed by the statement `release_seq`) go on (see `Hotcode.Spread`).
  Same threshold of signers as a deploy; its `seq` is its replay counter. Options: `:audience`,
  `:version`, `:release_seq` (required), `:ttl_ms`, `:now`.
  """
  def build_resume(opts) do
    now = Keyword.get_lazy(opts, :now, fn -> System.os_time(:millisecond) end)

    statement = %{
      "v" => 1,
      "type" => "resume",
      "audience" => Keyword.fetch!(opts, :audience),
      "version" => Keyword.fetch!(opts, :version),
      "release_seq" => Keyword.fetch!(opts, :release_seq),
      "issued_at" => now,
      "seq" => now,
      "expires_at" => now + Keyword.get(opts, :ttl_ms, @default_ttl_ms)
    }

    pack(nil, Hotcode.JSON.encode!(statement), [])
  end

  @doc false
  def signed_message(statement_bytes), do: @sign_prefix <> statement_bytes

  defp pack(bundle, statement, sigs) do
    files =
      if(bundle, do: [{"bundle.tgz", bundle}], else: []) ++
        [{"statement.json", statement}, {"signatures.json", Hotcode.JSON.encode!(sigs)}]

    Hotcode.Archive.pack(files)
  end
end
