defmodule Hotcode.Guard do
  @moduledoc """
  Operational brakes around deploys:

    * **kill switch**: `Hotcode.lock/0` makes the node refuse everything until
      `Hotcode.unlock/0`; `config :hotcode, locked: true` starts it locked
    * **failure lockout**: 5 rejected *envelopes* in a minute refuse deploys for 5
      minutes. Anonymous traffic never counts, so strangers cannot lock operators out
    * **request challenges**: HTTP requests are signed over a single-use challenge
      issued by this node

  ## Why challenges are stateless

  A challenge is `random || expiry || HMAC(node_secret, random || expiry)`. Issuing one
  stores nothing, so an anonymous client can neither exhaust memory nor evict an
  operator's outstanding challenge by asking for thousands. The secret is random per
  boot and per node, so a challenge is worthless to any other node and after a
  restart. Single use is enforced by remembering only the challenges that were *used by
  a valid signature*, which is bounded by what trusted key holders actually do.
  """

  use GenServer

  @max_failures 5
  @window_ms 60_000
  @lockout_ms 300_000
  @nonce_ttl_ms 30_000
  # Used challenges are remembered far longer than they can be valid, and by MONOTONIC
  # time, so that stepping the wall clock backwards cannot make a pruned one live again.
  @used_retention_ms 3_600_000

  def start_link(_), do: GenServer.start_link(__MODULE__, :ok, name: __MODULE__)

  def lock, do: GenServer.call(__MODULE__, :lock)
  def unlock, do: GenServer.call(__MODULE__, :unlock)

  @doc "`:ok` or `{:error, :locked | {:locked_out, ms_left}}`."
  def check, do: GenServer.call(__MODULE__, :check)

  def failure(reason), do: GenServer.cast(__MODULE__, {:failure, reason})

  @doc false
  # A refused signed statement (a deploy, plan, preflight, rollback, promote or resume): audited
  # as `:rejected`, and counted toward the failure lockout when it could be an attack and the
  # node is not already locked or locked out. `meta` is added to the audit event.
  def reject(reason, meta \\ %{}) do
    if check() == :ok and attack?(reason), do: failure(reason)
    Hotcode.Audit.record(:rejected, Map.put(meta, :reason, inspect(reason, limit: 8)))
  end

  @doc false
  # Whether a refusal could come from someone probing the node: a statement that is not signed
  # well enough, is not for this node, is stale, or carries bytes that do not hold together.
  # Every refusal that `Hotcode.Trust` can give once one trusted signature is checked counts
  # (a `:plan` needs only one). Operational refusals (locked, a base that moved, `requires` not
  # applied, a hook's veto, lingering old code) do not.
  def attack?({tag, _})
      when tag in [
             :insufficient_signatures,
             :wrong_audience,
             :policy_denied,
             :bad_envelope,
             :replayed_or_stale,
             :bad_beam,
             :bad_archive
           ],
      do: true

  def attack?(reason)
      when reason in [
             :bundle_hash_mismatch,
             :malformed_envelope,
             :bad_statement,
             :version_mismatch,
             :expired,
             :issued_in_the_future,
             :manifest_mismatch,
             :bad_manifest,
             :missing_manifest,
             :bad_gzip,
             :bad_zlib,
             :too_many_entries,
             :too_large
           ],
      do: true

  # a plan below the threshold whose beams would create too many atoms (`Hotcode.Loader`)
  def attack?({:too_many_atoms, _count, _limit}), do: true
  def attack?(_reason), do: false

  @doc "A fresh challenge for a client to sign a request over. Stores nothing."
  def issue_nonce do
    random = :crypto.strong_rand_bytes(16)
    expires = System.os_time(:millisecond) + @nonce_ttl_ms
    payload = <<random::binary, expires::64>>
    Base.url_encode64(payload <> mac(payload), padding: false)
  end

  @doc "Is this a challenge this node issued that has not expired? Cheap, stateless."
  def nonce_live?(nonce) when is_binary(nonce) do
    with {:ok, <<payload::binary-size(24), tag::binary-size(16)>>} <-
           Base.url_decode64(nonce, padding: false),
         true <- :crypto.hash_equals(tag, mac(payload)),
         <<_random::binary-size(16), expires::64>> <- payload do
      expires >= System.os_time(:millisecond)
    else
      _ -> false
    end
  end

  def nonce_live?(_), do: false

  @doc "Uses a challenge up: `:ok` the first time, an error ever after. Call only after a valid signature."
  def consume_nonce(nonce), do: GenServer.call(__MODULE__, {:consume_nonce, nonce})

  @doc false
  def used_count, do: GenServer.call(__MODULE__, :used_count)

  @doc false
  def reset, do: GenServer.call(__MODULE__, :reset)

  # the per-boot secret lives in persistent_term so issuing never touches the server
  defp mac(payload) do
    :crypto.mac(:hmac, :sha256, :persistent_term.get({__MODULE__, :secret}), payload)
    |> binary_part(0, 16)
  end

  @impl true
  def init(:ok) do
    :persistent_term.put({__MODULE__, :secret}, :crypto.strong_rand_bytes(32))
    {:ok, fresh()}
  end

  defp fresh,
    do: %{
      locked: Application.get_env(:hotcode, :locked, false),
      failures: [],
      lockout_until: nil,
      used: %{}
    }

  @impl true
  def handle_call(:lock, _, st), do: {:reply, :ok, %{st | locked: true}}

  def handle_call(:unlock, _, st),
    do: {:reply, :ok, %{st | locked: false, failures: [], lockout_until: nil}}

  def handle_call(:reset, _, _), do: {:reply, :ok, fresh()}

  def handle_call(:check, _, st) do
    now = now()

    cond do
      st.locked ->
        {:reply, {:error, :locked}, st}

      # monotonic time can be negative, so "no lockout" is nil, never 0
      st.lockout_until != nil and st.lockout_until > now ->
        {:reply, {:error, {:locked_out, st.lockout_until - now}}, st}

      true ->
        {:reply, :ok, st}
    end
  end

  def handle_call({:consume_nonce, nonce}, _, st) do
    mono = now()
    used = Map.reject(st.used, fn {_, expires} -> expires < mono end)

    if Map.has_key?(used, nonce) do
      {:reply, {:error, :bad_nonce}, %{st | used: used}}
    else
      {:reply, :ok, %{st | used: Map.put(used, nonce, mono + @used_retention_ms)}}
    end
  end

  def handle_call(:used_count, _, st), do: {:reply, map_size(st.used), st}

  @impl true
  def handle_cast({:failure, reason}, st) do
    now = now()
    failures = Enum.filter([now | st.failures], &(now - &1 <= @window_ms))

    st =
      if length(failures) >= @max_failures do
        Hotcode.Audit.record(:lockout, %{
          reason: inspect(reason),
          minutes: div(@lockout_ms, 60_000)
        })

        %{st | failures: [], lockout_until: now + @lockout_ms}
      else
        %{st | failures: failures}
      end

    {:noreply, st}
  end

  defp now, do: System.monotonic_time(:millisecond)
end
