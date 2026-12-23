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

  # The largest response body read from a node: JSON answers are small; `/manifest` lists every
  # module of the release (about 100 bytes each), so it gets more room.
  @max_body 8 * 1024 * 1024
  @max_manifest_body 64 * 1024 * 1024

  defstruct [:transport, :target, :key, :cacertfile]

  def new(target, opts \\ [])

  # `:cacertfile` pins the CA for https (private CAs, tests); default is the system store.
  def new("http" <> _ = url, opts) do
    target = String.trim_trailing(url, "/")
    warn_plain_http(target)

    %__MODULE__{
      transport: :http,
      target: target,
      key: Keyword.fetch!(opts, :key),
      cacertfile: opts[:cacertfile]
    }
  end

  def new(node, _opts) when is_atom(node), do: %__MODULE__{transport: :node, target: node}

  @doc """
  The authority (`host:port`, lower case, the port always written, an IPv6 address in brackets)
  of a URL, as a request to it signs it. A node with `config :hotcode, public_urls: [...]`
  accepts only requests signed for one of its own URLs (`Hotcode.Server`).
  """
  @spec authority(String.t()) :: String.t() | nil
  def authority(url) do
    case URI.parse(url) do
      %URI{host: host, port: port} when is_binary(host) and host != "" and is_integer(port) ->
        "#{bracketed(String.downcase(host))}:#{port}"

      _ ->
        nil
    end
  end

  defp bracketed(host), do: if(String.contains?(host, ":"), do: "[#{host}]", else: host)

  # Plain HTTP off loopback sends the patch, and every signed request, in clear text: allowed
  # (a node behind its own TLS-terminating proxy on the same host), but said once per target.
  defp warn_plain_http("http://" <> _ = url) do
    host = URI.parse(url).host || ""

    if not loopback?(host) and :persistent_term.get({__MODULE__, :warned, url}, false) == false do
      :persistent_term.put({__MODULE__, :warned, url}, true)

      IO.puts(
        :stderr,
        "warning: #{url} is plain HTTP on a non-loopback address: the requests and the patch " <>
          "cross the network in clear text. Use https://"
      )
    end

    :ok
  end

  defp warn_plain_http(_url), do: :ok

  defp loopback?(host) do
    case :inet.parse_address(String.to_charlist(host)) do
      {:ok, {127, _, _, _}} -> true
      {:ok, {0, 0, 0, 0, 0, 0, 0, 1}} -> true
      {:ok, _other} -> false
      {:error, _} -> String.downcase(host) == "localhost"
    end
  end

  def manifest(%{transport: :http} = c),
    do: http(c, :get, "/manifest", "", @call_ms, @max_manifest_body)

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
  `:canary_match`, a metadata selector), and `wait_for_old_code: ms` (see `Hotcode.Drain`).
  """
  def deploy(client, envelope, opts \\ [])

  def deploy(%{transport: :http} = c, envelope, opts),
    do: http(c, :post, "/deploy" <> query(opts), envelope, @roll_ms)

  def deploy(%{transport: :node} = c, envelope, opts),
    do:
      c
      |> roll_rpc(:deploy_cluster, [
        envelope,
        Keyword.take(opts, [:scope, :canary, :canary_match, :wait_for_old_code, :allow_uneven])
      ])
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
    do: roll_rpc(c, :rollback_cluster, [envelope, Keyword.take(opts, [:scope])])

  # `?scope=local`, `?scope=canary&canary=N&canary_match[KEY][]=VALUE`, and `wait_for_old_code=MS`
  # and `uneven=allow` with any of them. The query is part of what the request signs.
  defp query(opts) do
    params =
      scope_params(opts[:scope], opts) ++
        [
          wait_for_old_code: opts[:wait_for_old_code],
          uneven: if(opts[:allow_uneven], do: "allow")
        ]

    params |> Enum.reject(&is_nil(elem(&1, 1))) |> query_string()
  end

  defp scope_params(:local, _opts), do: [scope: "local"]

  defp scope_params(:canary, opts),
    do: [scope: "canary", canary: opts[:canary]] ++ match_params(opts[:canary_match])

  defp scope_params(_scope, _opts), do: []

  defp match_params(nil), do: []

  defp match_params(match) do
    for {k, vs} <- Enum.sort(match), v <- List.wrap(vs), do: {"canary_match[#{k}][]", v}
  end

  defp query_string([]), do: ""
  defp query_string(params), do: "?" <> URI.encode_query(params)

  # The remote answers `{:ok, _} | {:error, _}` for plan and deploy: those pass through. A
  # transport failure (no connection, the node went down, no Hotcode there) is
  # `{:error, {:request_failed, _}}`, as over HTTP, so the CLI can tell it from a refusal.
  defp unwrap({:ok, remote}), do: remote
  defp unwrap({:error, _} = error), do: error

  # connects first, so that losing the node during the call is not taken for never reaching it
  defp roll_rpc(%{target: node} = c, fun, args) do
    if Node.connect(node) == true,
      do: c |> rpc(Hotcode.Rollout, fun, args, @roll_ms) |> lost(),
      else: {:error, {:request_failed, :noconnection}}
  end

  defp rpc(c, mod, fun, args, timeout \\ @call_ms)

  defp rpc(%{target: node}, mod, fun, args, timeout) do
    {:ok, :erpc.call(node, mod, fun, args, timeout)}
  catch
    :error, {:erpc, reason} ->
      {:error, {:request_failed, reason}}

    :error, {:exception, reason, _stack} ->
      {:error, {:request_failed, {:remote_exception, reason}}}
  end

  # Each request is signed over a fresh challenge the target hands out, and over the target's
  # authority (`host:port` as this client addresses it): a target that relays the request to
  # another node gets it refused there when that node knows its own URLs (`public_urls`).
  defp http(c, method, path, body \\ "", timeout \\ @call_ms, max_body \\ @max_body) do
    profile = profile()
    authority = authority(c.target)

    with {:ok, nonce} <- challenge(c, profile) do
      {fp, sig, len, sha} =
        Hotcode.Trust.sign_request(c.key, nonce, method, path, body, authority)

      headers = [
        {~c"x-hotcode-key", String.to_charlist(fp)},
        {~c"x-hotcode-sig", String.to_charlist(sig)},
        {~c"x-hotcode-nonce", String.to_charlist(nonce)},
        {~c"x-hotcode-authority", String.to_charlist(authority)},
        {~c"x-hotcode-length", String.to_charlist(Integer.to_string(len))},
        {~c"x-hotcode-body-sha256", String.to_charlist(sha)}
      ]

      result = send_signed(c, {method, path, body, headers}, {timeout, max_body}, profile)
      if roll?(path), do: lost(result), else: result
    end
  end

  defp roll?("/deploy" <> _), do: true
  defp roll?("/rollback" <> _), do: true
  defp roll?(_path), do: false

  # The request for a deploy or a rollback went out and no answer came back: the roll may have
  # happened. `{:connection_lost, _}` keeps that apart from a node that was never reached.
  defp lost({:error, {:request_failed, reason}} = error) do
    if not_sent?(reason) or reason == :timeout,
      do: error,
      else: {:error, {:request_failed, {:connection_lost, reason}}}
  end

  # a gateway that gave up waiting for the node
  defp lost({:error, {status, _} = answer}) when status in [502, 504],
    do: {:error, {:request_failed, {:connection_lost, answer}}}

  defp lost(result), do: result

  defp not_sent?({:failed_connect, _}), do: true
  # there is no Hotcode on that node
  defp not_sent?({:remote_exception, :undef}), do: true
  defp not_sent?(_reason), do: false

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
           request_opts(64 * 1024),
           profile
         ) do
      {:ok, {{_, 200, _}, _, resp}} -> challenge_body(Hotcode.JSON.decode(resp))
      {:ok, {{_, status, _}, _, _}} -> {:error, {status, :no_challenge}}
      {:error, reason} -> {:error, {:request_failed, reason}}
    end
  end

  defp challenge_body({:ok, %{"nonce" => nonce}}) when is_binary(nonce), do: {:ok, nonce}
  defp challenge_body(_other), do: {:error, {200, :no_challenge}}

  defp send_signed(c, {method, path, body, headers}, {timeout, max_body}, profile) do
    url = String.to_charlist(c.target <> path)

    headers = host_header(c.target) ++ headers

    request =
      if method == :get,
        do: {url, headers},
        else: {url, headers, ~c"application/octet-stream", body}

    case :httpc.request(method, request, http_opts(c, timeout), request_opts(max_body), profile) do
      {:ok, {{_, status, _}, _, resp}} when status < 300 -> answer(Hotcode.JSON.decode(resp))
      {:ok, {{_, status, _}, _, _resp}} when status < 400 -> {:error, {status, :redirect_refused}}
      {:ok, {{_, status, _}, _, resp}} -> {:error, {status, decode(resp)}}
      {:error, reason} -> {:error, {:request_failed, reason}}
    end
  end

  defp answer({:ok, decoded}), do: {:ok, decoded}
  defp answer(_not_json), do: {:error, {:request_failed, :bad_response}}

  # Certificates are always verified for https targets. A redirect is never followed: it would
  # send the signed request (or the patch) to whatever the answer names; a 3xx is an error.
  defp http_opts(c, timeout \\ @call_ms)

  defp http_opts(%{target: "https" <> _} = c, timeout) do
    trust =
      if c.cacertfile,
        do: [cacertfile: String.to_charlist(c.cacertfile)],
        else: [cacerts: :public_key.cacerts_get()]

    [timeout: timeout, autoredirect: false, ssl: [verify: :verify_peer, depth: 3] ++ trust]
  end

  defp http_opts(_, timeout), do: [timeout: timeout, autoredirect: false]

  @doc false
  # `:httpc` options shared by every Hotcode request: the body as a binary, at most `max` bytes
  # (a larger one is `{:error, {:request_failed, :body_too_big}}`). The cap applies to a body
  # that announces its length or is chunked; one delimited only by the connection closing is
  # bounded by the request's timeout. `:httpc` has the option from OTP 27 on (OTP 26 ignores it
  # and logs that it did): there, only the timeout bounds an answer.
  def request_opts(max) do
    if body_cap?(),
      do: [body_format: :binary, max_body_size: max],
      else: [body_format: :binary]
  end

  defp body_cap?, do: List.to_integer(:erlang.system_info(:otp_release)) >= 27

  defp decode(resp) do
    case Hotcode.JSON.decode(to_string(resp)) do
      {:ok, decoded} -> decoded
      _ -> to_string(resp)
    end
  end
end
