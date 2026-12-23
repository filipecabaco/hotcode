defmodule Hotcode.Trust do
  @moduledoc """
  Decides whether a node will run code someone sends it. Everything here is
  default-deny.

  ## Configuration

      config :hotcode,
        # Ed25519 PUBLIC keys. No private key or shared secret ever lives on a node.
        trusted_keys: ["base64-public-key", %{name: "alice", public: "base64..."}],
        threshold: 2,                      # distinct signers required (two-person rule); default 1
        audience: "prod-eu",               # must equal the envelope's audience
        allowed_prefixes: ["MyApp"],       # which modules a patch may touch (required)
        locked: false                      # kill switch; see Hotcode.lock/0

  With no `trusted_keys`, no `audience` or no `allowed_prefixes`, every deploy is refused.

  ## What `verify/2` checks, in order

  `Hotcode.Loader` first refuses when the node is locked or in failure lockout
  (`Hotcode.Guard`). Then:

    1. `threshold` distinct trusted keys signed the statement (Ed25519)
    2. the statement is a deploy for this `audience`, inside its time window, with
       `seq` greater than the last accepted one
    3. the patch's SHA-256 equals `bundle_sha256` (the signature covers the patch)
    4. the patch unpacks, and its manifest matches its beams
    5. **policy**: every module touched must match `allowed_prefixes`, and none may
       be part of Hotcode, Erlang/OTP or the Elixir standard library

  Step 5 is blast-radius control, not isolation: code you are allowed to deploy can
  still do anything your application can. What it prevents is a stolen signing key
  being used to replace `:crypto`, `:ssl`, `:code` or Hotcode's own checks.

  The rule is by module name with no exception for protocols: `String.Chars.MyApp.Money`
  (`defimpl String.Chars, for: MyApp.Money`) is outside `"MyApp"`, and the consolidated
  `String.Chars` it needs is a standard-library module, so neither is allowed. The
  security guide explains why ("Protocol implementations").
  """

  @core_apps ~w(kernel stdlib elixir compiler crypto erts sasl public_key ssl inets asn1 logger mix iex)a

  # -- keys -----------------------------------------------------------------

  @doc "Generates an Ed25519 key pair. Both are raw 32-byte binaries."
  def generate_key do
    {pub, priv} = :crypto.generate_key(:eddsa, :ed25519)
    {pub, priv}
  end

  @doc "The 32-byte public key belonging to a 32-byte private key."
  @spec public_from_private(binary()) :: binary()
  def public_from_private(priv) do
    {pub, ^priv} = :crypto.generate_key(:eddsa, :ed25519, priv)
    pub
  end

  @doc "A short stable id for a public key (first 16 hex chars of its SHA-256)."
  @spec fingerprint(binary()) :: String.t()
  def fingerprint(pub), do: pub |> Hotcode.Hash.sha256() |> binary_part(0, 16)

  @doc "Reads a private key written by `mix hotcode.gen_key`."
  # The path is the key file the operator names (a mix task option or the signing config).
  # sobelow_skip ["Traversal.FileModule"]
  def read_private_key!(path) do
    # never let a malformed file put its contents into an error message or CI log
    with {:ok, text} <- File.read(path),
         [header, b64 | _] <- String.split(text, ~r/\r?\n/, trim: true),
         "hotcode-ed25519-private" <- String.trim(header),
         {:ok, key} <- Base.decode64(String.trim(b64)),
         32 <- byte_size(key) do
      key
    else
      _ -> raise ArgumentError, "#{path} is not a valid hotcode private key file"
    end
  end

  @doc "The configured trusted keys as `%{fingerprint => {public_key, name}}`."
  @spec trusted_keys() :: %{String.t() => {binary(), String.t() | nil}}
  def trusted_keys do
    Application.get_env(:hotcode, :trusted_keys, [])
    |> Enum.map(fn
      %{public: b64} = k -> {Base.decode64!(b64), Map.get(k, :name)}
      b64 when is_binary(b64) -> {Base.decode64!(b64), nil}
    end)
    |> Map.new(fn {pub, name} -> {fingerprint(pub), {pub, name}} end)
  end

  @doc "Distinct signers required for a deploy or rollback (`config :hotcode, :threshold`, default 1)."
  def threshold, do: Application.get_env(:hotcode, :threshold, 1)

  @doc "The environment name every signed statement must carry."
  def audience, do: Application.get_env(:hotcode, :audience)

  @doc "Are keys and `allowed_prefixes` configured? Until they are, every deploy is refused."
  @spec configured?() :: boolean()
  def configured? do
    trusted_keys() != %{} and Application.get_env(:hotcode, :allowed_prefixes, []) != []
  end

  # -- request authentication (HTTP) ------------------------------------------

  @doc """
  Header values `{fingerprint, signature_b64, body_length, body_sha256}` for a request
  bound to `nonce`, a challenge handed out by the node being called
  (`Hotcode.Guard.issue_nonce/0`), and to `authority`, the `host:port` the client addresses
  (`Hotcode.Client.authority/1`). The signature covers the body's length and hash, so
  the server can check it BEFORE reading the body: a caller without a trusted key never
  makes the node buffer anything. The nonce is used up on first use, so the request cannot be
  replayed.

  The client cannot tell which node issued a nonce. A target that relays the request (and a
  nonce it fetched from another node) to that other node is stopped by the authority: a node
  with `config :hotcode, public_urls: [...]` refuses a request signed for any other address. A
  node without `public_urls` accepts any authority, and such a relay works against it.
  """
  def sign_request(private_key, nonce, method, path, body, authority) do
    len = byte_size(body)
    sha = Hotcode.Hash.sha256(body)
    message = request_message({nonce, authority}, method, path, len, sha)
    sig = :crypto.sign(:eddsa, :none, message, [private_key, :ed25519])

    {fingerprint(public_from_private(private_key)), Base.encode64(sig), len, sha}
  end

  @doc """
  Verifies the signature over the CLAIMED body length and hash and the claimed `authority`,
  then uses the nonce up. Whether the authority is one of this node's is the caller's check
  (`Hotcode.Server`).
  """
  def verify_request(fp, sig_b64, {nonce, authority}, method, path, len, sha) do
    with {:ok, {pub, name}} <- Map.fetch(trusted_keys(), fp) |> tag(:unknown_key),
         {:ok, sig} <- Base.decode64(sig_b64 || ""),
         true <- request_fields?(nonce, authority, len, sha) or {:error, :bad_request},
         message = request_message({nonce, authority}, method, path, len, sha),
         true <- :crypto.verify(:eddsa, :none, message, sig, [pub, :ed25519]) or bad_signature(),
         :ok <- Hotcode.Guard.consume_nonce(nonce) do
      {:ok, name || fp}
    else
      {:error, _} = e -> e
      _ -> {:error, :bad_request_auth}
    end
  end

  defp request_fields?(nonce, authority, len, sha) do
    strings? = is_binary(nonce) and is_binary(authority) and is_binary(sha)
    strings? and is_integer(len)
  end

  defp bad_signature, do: {:error, :bad_signature}

  defp request_message({nonce, authority}, method, path, len, sha) do
    method = String.upcase(to_string(method))
    "hotcode-v2-req\n#{nonce}\n#{authority}\n#{method}\n#{path}\n#{len}\n#{sha}"
  end

  defp tag(:error, reason), do: {:error, reason}
  defp tag({:ok, v}, _), do: {:ok, v}

  # -- envelope verification ------------------------------------------------

  @doc """
  Verifies an envelope. Options: `:last_seq` (reject `seq` at or below it),
  `:mode` (`:deploy` default; `:preflight` checks everything a deploy checks, and changes
  nothing; `:plan` skips the replay check and needs one signature, not the threshold; `:catch_up`
  is a deploy without the expiry, for a release a peer runs (`Hotcode.Cluster.Members`);
  `:stored` re-checks a patch read back from disk: signatures, hash and policy, but not time or
  replay).
  """
  def verify(envelope_binary, opts \\ []) do
    mode = Keyword.get(opts, :mode, :deploy)
    now = Keyword.get_lazy(opts, :now, fn -> System.os_time(:millisecond) end)

    with :ok <- ready(),
         :ok <- check_size(envelope_binary),
         {:ok, env} <- Hotcode.Envelope.unpack(envelope_binary),
         {:ok, signers} <- check_signatures(env, mode),
         {:ok, st} <- parse_statement(env.statement, "deploy"),
         :ok <- check_statement(st, mode, now, Keyword.get(opts, :last_seq, 0)),
         :ok <- check_bundle_hash(env.bundle, st),
         {:ok, bundle} <- Hotcode.Bundle.unpack(env.bundle),
         :ok <- check_version(bundle, st),
         :ok <- check_new_apps(bundle, st),
         :ok <- check_policy(bundle, mode) do
      {:ok, %{bundle | trust: :verified},
       %{
         statement: st,
         seq: st["seq"],
         signers: signers,
         force: st["force"] == true,
         restart_apps: st["restart_apps"] || [],
         accept_major: st["accept_major"] || [],
         remove_apps: st["remove_apps"] || %{},
         requires: st["requires"] || [],
         auto_rollback: auto_rollback(st["auto_rollback"]),
         rollout: Hotcode.Spread.Policy.normalize(st["rollout"])
       }}
    end
  end

  # bounds a signed deadman policy must be within (`Hotcode.Cluster.Members`, "Deadman rollback")
  @auto_rollback_min_ms 1_000
  @auto_rollback_max_ms 86_400_000
  @auto_rollback_max_attempts 100

  @doc """
  The signed deadman policy of a statement, normalized: `nil` (none: never undone automatically)
  or `%{after_ms: ms, attempts: n | nil}`. The shape is checked by `verify/2` (`:bad_statement`
  otherwise): `after_ms` an integer from 1 s to 24 h, `attempts` absent or 1..100, nothing else.
  """
  def auto_rollback(nil), do: nil

  def auto_rollback(%{"after_ms" => ms} = policy),
    do: %{after_ms: ms, attempts: policy["attempts"]}

  @doc false
  def auto_rollback_bounds,
    do: %{
      min_ms: @auto_rollback_min_ms,
      max_ms: @auto_rollback_max_ms,
      max_attempts: @auto_rollback_max_attempts
    }

  @doc """
  Verifies a signed rollback (see `Hotcode.Envelope.build_rollback/1`). Same
  signature threshold, audience, expiry and replay rules as a deploy.
  Options: `:last_seq`, `:now`.
  """
  def verify_rollback(envelope_binary, opts \\ []) do
    now = Keyword.get_lazy(opts, :now, fn -> System.os_time(:millisecond) end)

    with :ok <- ready(),
         :ok <- check_size(envelope_binary),
         {:ok, env} <- Hotcode.Envelope.unpack(envelope_binary),
         {:ok, signers} <- check_signatures(env, :deploy),
         {:ok, st} <- parse_statement(env.statement, "rollback"),
         :ok <- check_statement(st, :deploy, now, Keyword.get(opts, :last_seq, 0)) do
      {:ok,
       %{statement: st, seq: st["seq"], signers: signers, target_version: st["target_version"]}}
    end
  end

  @doc """
  Verifies a signed promote (see `Hotcode.Envelope.build_promote/1`): the statement that ends the
  canary phase of a release whose rollout policy says `"require_promote": true`. Same signature
  threshold, audience and expiry as a deploy. It names the release (`version`, and `release_seq`,
  the `seq` of the deploy statement), so it cannot promote any other one; it does not touch the
  replay counter, since promoting a release twice changes nothing. Options: `:now`.
  """
  def verify_promote(envelope_binary, opts \\ []) do
    now = Keyword.get_lazy(opts, :now, fn -> System.os_time(:millisecond) end)

    with :ok <- ready(),
         :ok <- check_size(envelope_binary),
         {:ok, env} <- Hotcode.Envelope.unpack(envelope_binary),
         {:ok, signers} <- check_signatures(env, :deploy),
         {:ok, st} <- parse_statement(env.statement, "promote"),
         :ok <- check_statement(st, :promote, now, 0) do
      {:ok, %{version: st["version"], release_seq: st["release_seq"], signers: signers}}
    end
  end

  @doc """
  Verifies a signed resume (see `Hotcode.Envelope.build_resume/1`): the statement that lets a
  HALTED spread go on. Same signature threshold, audience and expiry as a deploy, bound to the
  release (`version`, `release_seq`). Replay: its `seq` must be above `:last_seq` (the node passes
  the seq of the last resume it applied to that release), so an old resume cannot be sent again.
  Options: `:now`, `:last_seq`.
  """
  def verify_resume(envelope_binary, opts \\ []) do
    now = Keyword.get_lazy(opts, :now, fn -> System.os_time(:millisecond) end)

    with :ok <- ready(),
         :ok <- check_size(envelope_binary),
         {:ok, env} <- Hotcode.Envelope.unpack(envelope_binary),
         {:ok, signers} <- check_signatures(env, :deploy),
         {:ok, st} <- parse_statement(env.statement, "resume"),
         :ok <- check_statement(st, :deploy, now, Keyword.get(opts, :last_seq, 0)) do
      {:ok,
       %{version: st["version"], release_seq: st["release_seq"], seq: st["seq"], signers: signers}}
    end
  end

  @max_envelope 64 * 1024 * 1024
  defp check_size(bin) when byte_size(bin) <= @max_envelope, do: :ok
  defp check_size(_), do: {:error, :too_large}

  @doc false
  # How many atoms the beams of `bundle` name that this VM does not have yet: `{:ok, count}`, or
  # `{:error, {:bad_beam, module}}` for an atom table that does not read. Each beam's atom table
  # (`AtU8`, or `Atom`) is read by hand and every name is only looked up: no atom is created.
  # Reading the beams with `:beam_lib` (exports, attributes) creates EVERY atom of the table,
  # and the atom table never shrinks.
  @spec new_atoms(Hotcode.Bundle.t()) :: {:ok, non_neg_integer()} | {:error, term()}
  def new_atoms(%{modules: modules}) do
    # one set for the whole bundle: a name that many beams share is one atom
    modules
    |> Enum.reduce_while({:ok, MapSet.new()}, &add_fresh_names/2)
    |> count_names()
  end

  defp add_fresh_names({mod, %{binary: bin}}, {:ok, seen}) do
    case beam_atom_names(bin) do
      {:ok, names, encoding} ->
        fresh = for name <- names, not atom?(name, encoding), do: name
        {:cont, {:ok, MapSet.union(seen, MapSet.new(fresh))}}

      :error ->
        {:halt, {:error, {:bad_beam, mod}}}
    end
  end

  defp count_names({:ok, seen}), do: {:ok, MapSet.size(seen)}
  defp count_names(error), do: error

  defp atom?(name, encoding) do
    _ = :erlang.binary_to_existing_atom(name, encoding)
    true
  rescue
    ArgumentError -> false
  end

  # The atom table `:beam_lib` would read: `AtU8` when the beam has one, else `Atom`, wherever
  # they sit among the chunks. All chunks are walked, and a beam with two chunks of one of those
  # ids is refused (the compiler never writes one), so a decoy table placed first cannot hide
  # the one that is read.
  defp beam_atom_names(<<"FOR1", size::32, "BEAM", rest::binary>>)
       when size - 4 <= byte_size(rest) do
    with {:ok, tables} <- atom_tables(binary_part(rest, 0, size - 4), %{}) do
      case tables do
        %{"AtU8" => data} -> atom_table(data, :utf8)
        %{"Atom" => data} -> atom_table(data, :latin1)
        _ -> :error
      end
    end
  end

  defp beam_atom_names(_bin), do: :error

  defp atom_tables(<<>>, found), do: {:ok, found}

  defp atom_tables(<<id::binary-4, size::32, rest::binary>>, found)
       when size <= byte_size(rest) do
    data = binary_part(rest, 0, size)
    tail = binary_part(rest, size, byte_size(rest) - size)
    padding = min(rem(4 - rem(size, 4), 4), byte_size(tail))
    next = binary_part(tail, padding, byte_size(tail) - padding)

    if id in ["AtU8", "Atom"] do
      if Map.has_key?(found, id),
        do: :error,
        else: atom_tables(next, Map.put(found, id, data))
    else
      atom_tables(next, found)
    end
  end

  defp atom_tables(_rest, _found), do: :error

  # a negative count: the lengths are in the compact encoding (OTP 28 and later)
  defp atom_table(<<count::signed-32, names::binary>>, :utf8) when count < 0,
    do: long_names(names, [], :utf8)

  defp atom_table(<<_count::32, names::binary>>, encoding), do: short_names(names, [], encoding)
  defp atom_table(_data, _encoding), do: :error

  defp short_names(<<>>, acc, encoding), do: {:ok, acc, encoding}

  defp short_names(<<len, name::binary-size(len), rest::binary>>, acc, encoding),
    do: short_names(rest, [name | acc], encoding)

  defp short_names(_rest, _acc, _encoding), do: :error

  defp long_names(<<>>, acc, encoding), do: {:ok, acc, encoding}

  defp long_names(bin, acc, encoding) do
    case compact_length(bin) do
      {len, rest} when len <= byte_size(rest) ->
        long_names(
          binary_part(rest, len, byte_size(rest) - len),
          [binary_part(rest, 0, len) | acc],
          encoding
        )

      _ ->
        :error
    end
  end

  # the length of an atom in the compact term encoding of the BEAM file format (0..2047)
  defp compact_length(<<n::4, 0::1, _tag::3, rest::binary>>), do: {n, rest}

  defp compact_length(<<high::3, 0::1, 1::1, _tag::3, low, rest::binary>>),
    do: {Bitwise.bor(Bitwise.bsl(high, 8), low), rest}

  defp compact_length(_bin), do: :error

  @doc "Is this key fingerprint trusted? Cheap pre-check before reading a request body."
  def known_key?(fp), do: is_binary(fp) and Map.has_key?(trusted_keys(), fp)

  defp ready do
    cond do
      trusted_keys() == %{} ->
        {:error, {:not_configured, "set config :hotcode, trusted_keys (see mix hotcode.gen_key)"}}

      Application.get_env(:hotcode, :allowed_prefixes, []) == [] ->
        {:error, {:not_configured, "set config :hotcode, allowed_prefixes"}}

      Application.get_env(:hotcode, :audience) == nil ->
        {:error, {:not_configured, "set config :hotcode, audience"}}

      true ->
        :ok
    end
  end

  @max_signatures 64

  @doc "The most entries a `signatures.json` may hold; above it the envelope is malformed."
  def max_signatures, do: @max_signatures

  # A dry run only needs proof that a trusted person asked; a deploy needs the threshold.
  # The list comes from the sender and `signatures.json` itself is not signed: it is bounded to
  # @max_signatures entries before any signature is checked, so at most that many Ed25519
  # verifications run. Every well-formed entry of a trusted key is tried (an entry inserted ahead
  # of the good one must not hide it); a key counts once.
  defp check_signatures(%{signatures: sigs}, _mode) when length(sigs) > @max_signatures,
    do: {:error, {:bad_envelope, :too_many_signatures}}

  defp check_signatures(env, mode) do
    required = if mode == :plan, do: 1, else: threshold()
    keys = trusted_keys()
    message = Hotcode.Envelope.signed_message(env.statement)

    signers =
      for {fp, sig} <- trusted_entries(env.signatures, keys),
          {:ok, {pub, name}} = Map.fetch(keys, fp),
          {:ok, raw} <- [Base.decode64(sig)],
          :crypto.verify(:eddsa, :none, message, raw, [pub, :ed25519]),
          uniq: true,
          do: name || fp

    if length(signers) >= required,
      do: {:ok, signers},
      else: {:error, {:insufficient_signatures, %{valid: length(signers), required: required}}}
  end

  # [{fp, sig}]: the well-formed entries naming a trusted fingerprint, in list order
  defp trusted_entries(entries, keys) do
    entries
    |> Enum.flat_map(fn
      %{"fp" => fp, "sig" => sig} when is_binary(fp) and is_binary(sig) -> [{fp, sig}]
      _ -> []
    end)
    |> Enum.filter(fn {fp, _sig} -> Map.has_key?(keys, fp) end)
  end

  # Types are validated here, once, so nothing downstream can crash on a field that
  # is signed but has the wrong shape.
  defp parse_statement(bytes, type) do
    with {:ok, %{"v" => 1, "type" => ^type} = st} <- Hotcode.JSON.decode(bytes),
         true <- is_binary(st["audience"]),
         true <-
           is_integer(st["seq"]) and is_integer(st["issued_at"]) and is_integer(st["expires_at"]),
         # seq IS the issue time. An arbitrary value could be used to push the node's
         # replay counter to the sky and block every later deploy and rollback.
         true <- st["seq"] == st["issued_at"],
         true <- type_fields_ok?(type, st) do
      {:ok, st}
    else
      _ -> {:error, :bad_statement}
    end
  end

  defp type_fields_ok?("rollback", st), do: is_binary(st["target_version"])

  defp type_fields_ok?("deploy", st) do
    is_binary(st["version"]) and is_binary(st["bundle_sha256"]) and force_ok?(st["force"]) and
      deploy_fields_ok?(st)
  end

  defp type_fields_ok?("resume", st),
    do: is_binary(st["version"]) and is_integer(st["release_seq"])

  defp type_fields_ok?("promote", st),
    do: is_binary(st["version"]) and is_integer(st["release_seq"])

  defp force_ok?(nil), do: true
  defp force_ok?(force), do: is_boolean(force)

  defp deploy_fields_ok?(st) do
    base_ok?(st["base"]) and restart_ok?(st["restart_apps"]) and
      restart_ok?(st["accept_major"]) and restart_ok?(st["requires"]) and
      restart_ok?(st["add_apps"]) and remove_ok?(st["remove_apps"]) and
      auto_rollback_ok?(st["auto_rollback"]) and Hotcode.Spread.Policy.valid?(st["rollout"])
  end

  # optional. When present: exactly these keys, sane integers.
  defp auto_rollback_ok?(nil), do: true

  defp auto_rollback_ok?(%{"after_ms" => ms} = policy) do
    attempts = policy["attempts"]

    Enum.all?(Map.keys(policy), &(&1 in ["after_ms", "attempts"])) and after_ms_ok?(ms) and
      attempts_ok?(attempts)
  end

  defp auto_rollback_ok?(_), do: false

  defp after_ms_ok?(ms),
    do: is_integer(ms) and ms >= @auto_rollback_min_ms and ms <= @auto_rollback_max_ms

  defp attempts_ok?(nil), do: true

  defp attempts_ok?(attempts),
    do: is_integer(attempts) and attempts >= 1 and attempts <= @auto_rollback_max_attempts

  # optional: %{app_name => version}
  defp remove_ok?(nil), do: true

  defp remove_ok?(apps) when is_map(apps),
    do: Enum.all?(apps, fn {app, vsn} -> is_binary(app) and is_binary(vsn) end)

  defp remove_ok?(_), do: false

  defp restart_ok?(nil), do: true
  defp restart_ok?(apps) when is_list(apps), do: Enum.all?(apps, &is_binary/1)
  defp restart_ok?(_), do: false

  defp base_ok?(nil), do: true

  defp base_ok?(base) when is_map(base),
    do: Enum.all?(base, fn {k, v} -> is_binary(k) and (is_nil(v) or is_binary(v)) end)

  defp base_ok?(_), do: false

  defp check_statement(st, mode, now, last_seq) do
    cond do
      st["audience"] != audience() ->
        {:error, {:wrong_audience, st["audience"]}}

      mode == :stored ->
        :ok

      true ->
        check_times(st, mode, now, last_seq)
    end
  end

  defp check_times(st, mode, now, last_seq) do
    cond do
      # a release that a connected peer runs was accepted there within its deadline
      mode != :catch_up and expired?(st, now) ->
        {:error, :expired}

      issued_in_the_future?(st, now) ->
        {:error, :issued_in_the_future}

      mode in [:deploy, :preflight, :catch_up] and not fresh_seq?(st, last_seq) ->
        {:error, {:replayed_or_stale, last_seq}}

      true ->
        :ok
    end
  end

  defp expired?(st, now), do: not is_integer(st["expires_at"]) or now > st["expires_at"]

  defp issued_in_the_future?(st, now),
    do: not is_integer(st["issued_at"]) or st["issued_at"] > now + 60_000

  defp fresh_seq?(st, last_seq), do: is_integer(st["seq"]) and st["seq"] > last_seq

  defp check_bundle_hash(nil, _st), do: {:error, :malformed_envelope}

  defp check_bundle_hash(bundle, st) do
    if Hotcode.Hash.file(bundle) == st["bundle_sha256"],
      do: :ok,
      else: {:error, :bundle_hash_mismatch}
  end

  defp check_version(bundle, st),
    do: if(bundle.version == st["version"], do: :ok, else: {:error, :version_mismatch})

  # a patch adds only the applications its signers named
  defp check_new_apps(bundle, st) do
    case Map.keys(bundle.new_apps) -- (st["add_apps"] || []) do
      [] -> :ok
      unsigned -> {:error, {:unsigned_new_apps, Enum.sort(unsigned)}}
    end
  end

  # -- policy ---------------------------------------------------------------

  defp check_policy(bundle, mode) do
    # the signers' word is enough for an application the patch adds, but only for names that are
    # free here (a stored patch met this rule when it was deployed)
    added? = fn mod ->
      Hotcode.RemovedApps.allowed?() and is_map_key(bundle.modules, mod) and
        is_map_key(bundle.new_apps, bundle.apps[mod]) and module_allowed?(mod, ["*"]) and
        (mode == :stored or free?(mod))
    end

    touched = Enum.reject(Map.keys(bundle.modules) ++ bundle.removed, added?)
    prefixes = Application.get_env(:hotcode, :allowed_prefixes, [])
    core = core_modules()

    denied = for m <- touched, denied?(m, prefixes, core), do: m
    if denied == [], do: :ok, else: {:error, {:policy_denied, Enum.sort(denied)}}
  end

  defp free?(mod),
    do: :code.is_loaded(mod) == false and :application.get_application(mod) == :undefined

  @doc """
  Would the module policy let a patch touch `mod`? The same rule the node applies,
  exposed so `mix hotcode.build` can leave out what the node would refuse anyway.
  """
  def module_allowed?(mod, prefixes), do: not denied?(mod, prefixes, core_modules())

  @doc false
  # `module_allowed?/2` as a function of the module, with the core module set read once: for
  # callers that test many modules (the loader's struct scan looks at every process)
  def module_allowed_fun(prefixes) do
    core = core_modules()
    fn mod -> not denied?(mod, prefixes, core) end
  end

  @doc false
  # whether `mod` matches one of `prefixes` (the `allowed_prefixes` syntax), nothing else
  def prefix_allowed?(mod, prefixes) do
    name = module_name(mod)
    Enum.any?(prefixes, &prefix_match?(name, &1))
  end

  defp denied?(mod, prefixes, core) do
    name = module_name(mod)

    String.starts_with?(name, "Hotcode") or MapSet.member?(core, mod) or
      not Enum.any?(prefixes, &prefix_match?(name, &1))
  end

  defp prefix_match?(name, prefix) do
    if String.ends_with?(prefix, "*"),
      do: String.starts_with?(name, String.trim_trailing(prefix, "*")),
      else: name == prefix or String.starts_with?(name, prefix <> ".")
  end

  defp module_name(mod), do: mod |> Atom.to_string() |> String.replace_prefix("Elixir.", "")

  defp core_modules do
    allowed = Application.get_env(:hotcode, :allow_core_overrides, [])

    for app <- @core_apps,
        mod <- Application.spec(app, :modules) || [],
        mod not in allowed,
        into: MapSet.new(),
        do: mod
  end
end
