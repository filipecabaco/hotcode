defmodule Hotcode.Client do
  @moduledoc """
  Talks to a running node over HTTP (`"https://host:4747"`, requests signed with a
  private key) or over Erlang distribution (a node name atom; the cookie is then
  the only transport credential).

  Neither transport can authorize a *deploy*: that is decided by the signatures
  inside the envelope (`Hotcode.Envelope`), which this client only forwards.

  HTTP replies are JSON-decoded maps with string keys; distribution replies are the
  raw Erlang terms.
  """

  # A roll may run as long as the node's `node_timeout` (up to 10 minutes) per node: the request
  # for a deploy or a rollback must outlast it, or a roll that is still going is reported as lost.
  @call_ms 120_000
  @roll_ms 900_000

  defstruct [:transport, :target, :key, :cacertfile]

  def new(target, opts \\ [])

  # `:cacertfile` pins the CA for https (private CAs, tests); default is the system store.
  def new("http" <> _ = url, opts),
    do: %__MODULE__{
      transport: :http,
      target: String.trim_trailing(url, "/"),
      key: Keyword.fetch!(opts, :key),
      cacertfile: opts[:cacertfile]
    }

  def new(node, _opts) when is_atom(node), do: %__MODULE__{transport: :node, target: node}

  def manifest(%{transport: :http} = c), do: http(c, :get, "/manifest")
  def manifest(%{transport: :node} = c), do: rpc(c, Hotcode.Manifest, :local, [])

  @doc """
  The deploy history of the node and its peers (`Hotcode.Rollout.status_cluster/1`).
  `scope: :local` asks for the node that answers only.
  """
  def status(client, opts \\ [])
  def status(%{transport: :http} = c, opts), do: http(c, :get, "/status" <> query(opts))

  def status(%{transport: :node} = c, opts),
    do: rpc(c, Hotcode.Rollout, :status_cluster, [Keyword.take(opts, [:scope])])

  def plan(%{transport: :http} = c, envelope), do: http(c, :post, "/plan", envelope)

  def plan(%{transport: :node} = c, envelope),
    do: c |> rpc(Hotcode.Loader, :plan_binary, [envelope]) |> unwrap()

  @doc """
  Sends a signed envelope to be rolled out. Options: `scope: :local | :canary` (with `:canary`,
  `:canary_region`), and `wait_for_old_code: ms` (see `Hotcode.Drain`).
  """
  def deploy(client, envelope, opts \\ [])

  def deploy(%{transport: :http} = c, envelope, opts),
    do: http(c, :post, "/deploy" <> query(opts), envelope, @roll_ms)

  def deploy(%{transport: :node} = c, envelope, opts),
    do:
      c
      |> rpc(
        Hotcode.Rollout,
        :deploy_cluster,
        [envelope, Keyword.take(opts, [:scope, :canary, :canary_region, :wait_for_old_code])],
        @roll_ms
      )
      |> unwrap()

  @doc "The spread of a release as the node sees the cluster (`Hotcode.Spread.status/0`)."
  def spread_status(%{transport: :http} = c), do: http(c, :get, "/spread")
  def spread_status(%{transport: :node} = c), do: rpc(c, Hotcode.Spread, :status, [])

  @doc "Delivers a signed promote (`Hotcode.Envelope.build_promote/1`), see `Hotcode.Spread.promote/1`."
  def promote(%{transport: :http} = c, envelope), do: http(c, :post, "/promote", envelope)

  def promote(%{transport: :node} = c, envelope),
    do: c |> rpc(Hotcode.Spread, :promote, [envelope]) |> unwrap()

  @doc "Delivers a signed resume (`Hotcode.Envelope.build_resume/1`), see `Hotcode.Spread.resume/1`."
  def resume(%{transport: :http} = c, envelope), do: http(c, :post, "/resume", envelope)

  def resume(%{transport: :node} = c, envelope),
    do: c |> rpc(Hotcode.Spread, :resume, [envelope]) |> unwrap()

  @doc "`envelope` is a signed rollback (`Hotcode.Envelope.build_rollback/1` + `sign/2`)."
  def rollback(client, envelope, opts \\ [])

  def rollback(%{transport: :http} = c, envelope, opts),
    do: http(c, :post, "/rollback" <> query(opts), envelope, @roll_ms)

  def rollback(%{transport: :node} = c, envelope, opts),
    do:
      rpc(
        c,
        Hotcode.Rollout,
        :rollback_cluster,
        [envelope, Keyword.take(opts, [:scope])],
        @roll_ms
      )

  # `?scope=local`, `?scope=canary&canary=N&canary_region=R`, and `wait_for_old_code=MS` with any
  # of them. The query is part of what the request signs.
  defp query(opts) do
    params = scope_params(opts[:scope], opts) ++ [wait_for_old_code: opts[:wait_for_old_code]]
    params |> Enum.reject(&is_nil(elem(&1, 1))) |> query_string()
  end

  defp scope_params(:local, _opts), do: [scope: "local"]

  defp scope_params(:canary, opts),
    do: [scope: "canary", canary: opts[:canary], canary_region: opts[:canary_region]]

  defp scope_params(_scope, _opts), do: []

  defp query_string([]), do: ""
  defp query_string(params), do: "?" <> URI.encode_query(params)

  # The remote answers `{:ok, _} | {:error, _}` for plan and deploy: those pass through. A
  # transport failure (no connection, the node went down, no Hotcode there) is
  # `{:error, {:request_failed, _}}`, as over HTTP, so the CLI can tell it from a refusal.
  defp unwrap({:ok, remote}), do: remote
  defp unwrap({:error, _} = error), do: error

  defp rpc(c, mod, fun, args, timeout \\ @call_ms)

  defp rpc(%{target: node}, mod, fun, args, timeout) do
    {:ok, :erpc.call(node, mod, fun, args, timeout)}
  catch
    :error, {:erpc, reason} ->
      {:error, {:request_failed, reason}}

    :error, {:exception, reason, _stack} ->
      {:error, {:request_failed, {:remote_exception, reason}}}
  end

  defp http(c, method, path, body \\ "", timeout \\ @call_ms) do
    profile = profile()
    # each request is signed over a fresh challenge issued by this very node
    with {:ok, %{"nonce" => nonce}} <- challenge(c, profile) do
      {fp, sig, len, sha} = Hotcode.Trust.sign_request(c.key, nonce, method, path, body)

      headers = [
        {~c"x-hotcode-key", String.to_charlist(fp)},
        {~c"x-hotcode-sig", String.to_charlist(sig)},
        {~c"x-hotcode-nonce", String.to_charlist(nonce)},
        {~c"x-hotcode-length", String.to_charlist(Integer.to_string(len))},
        {~c"x-hotcode-body-sha256", String.to_charlist(sha)}
      ]

      send_signed(c, method, path, body, headers, timeout, profile)
    end
  end

  @doc false
  # Our own `:httpc` profile, so that its options never change the application's default one:
  # IPv6 first, then IPv4 (`:inet6fb4`), so an IPv6-only address (`http://[fdaa::1]:4747`, a name
  # with only an AAAA record) is reachable as well as an IPv4 one.
  def profile do
    {:ok, _} = Application.ensure_all_started(:inets)
    {:ok, _} = Application.ensure_all_started(:ssl)

    case :inets.start(:httpc, profile: :hotcode) do
      {:ok, _} -> :ok
      {:error, {:already_started, _}} -> :ok
    end

    :ok = :httpc.set_options([ipfamily: :inet6fb4], :hotcode)
    :hotcode
  end

  @doc false
  # `:httpc` writes the Host header of an IPv6 literal without its brackets (`::1:4747`), which
  # servers reject (400): give it explicitly
  def host_header(url) do
    case URI.parse(url) do
      %URI{host: host, port: port} when is_binary(host) -> ipv6_host_header(host, port)
      _ -> []
    end
  end

  defp ipv6_host_header(host, port) do
    if String.contains?(host, ":"),
      do: [{~c"host", String.to_charlist("[#{host}]:#{port}")}],
      else: []
  end

  defp challenge(c, profile) do
    case :httpc.request(
           :get,
           {String.to_charlist(c.target <> "/challenge"), host_header(c.target)},
           http_opts(c),
           [],
           profile
         ) do
      {:ok, {{_, 200, _}, _, resp}} -> {:ok, Hotcode.JSON.decode!(to_string(resp))}
      {:ok, {{_, status, _}, _, _}} -> {:error, {status, :no_challenge}}
      {:error, reason} -> {:error, {:request_failed, reason}}
    end
  end

  defp send_signed(c, method, path, body, headers, timeout, profile) do
    url = String.to_charlist(c.target <> path)

    headers = host_header(c.target) ++ headers

    request =
      if method == :get,
        do: {url, headers},
        else: {url, headers, ~c"application/octet-stream", body}

    case :httpc.request(method, request, http_opts(c, timeout), [], profile) do
      {:ok, {{_, status, _}, _, resp}} when status < 300 ->
        {:ok, Hotcode.JSON.decode!(to_string(resp))}

      {:ok, {{_, status, _}, _, resp}} ->
        {:error, {status, decode(resp)}}

      {:error, reason} ->
        {:error, {:request_failed, reason}}
    end
  end

  # certificates are always verified for https targets
  defp http_opts(c, timeout \\ @call_ms)

  defp http_opts(%{target: "https" <> _} = c, timeout) do
    trust =
      if c.cacertfile,
        do: [cacertfile: String.to_charlist(c.cacertfile)],
        else: [cacerts: :public_key.cacerts_get()]

    [timeout: timeout, ssl: [verify: :verify_peer, depth: 3] ++ trust]
  end

  defp http_opts(_, timeout), do: [timeout: timeout]

  defp decode(resp) do
    case Hotcode.JSON.decode(to_string(resp)) do
      {:ok, decoded} -> decoded
      _ -> to_string(resp)
    end
  end
end
