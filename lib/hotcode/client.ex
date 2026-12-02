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
  def manifest(%{transport: :node} = c), do: {:ok, rpc(c, Hotcode.Manifest, :local, [])}

  def status(%{transport: :http} = c), do: http(c, :get, "/status")
  def status(%{transport: :node} = c), do: {:ok, rpc(c, Hotcode.Rollout, :status_cluster, [])}

  def plan(%{transport: :http} = c, envelope), do: http(c, :post, "/plan", envelope)

  def plan(%{transport: :node} = c, envelope),
    do: rpc(c, Hotcode.Loader, :plan_binary, [envelope])

  def deploy(client, envelope, opts \\ [])

  def deploy(%{transport: :http} = c, envelope, opts),
    do: http(c, :post, "/deploy" <> query(opts), envelope)

  def deploy(%{transport: :node} = c, envelope, opts),
    do: rpc(c, Hotcode.Rollout, :deploy_cluster, [envelope, Keyword.take(opts, [:scope])])

  @doc "`envelope` is a signed rollback (`Hotcode.Envelope.build_rollback/1` + `sign/2`)."
  def rollback(client, envelope, opts \\ [])

  def rollback(%{transport: :http} = c, envelope, opts),
    do: http(c, :post, "/rollback" <> query(opts), envelope)

  def rollback(%{transport: :node} = c, envelope, opts),
    do:
      {:ok, rpc(c, Hotcode.Rollout, :rollback_cluster, [envelope, Keyword.take(opts, [:scope])])}

  defp query(opts), do: if(opts[:scope] == :local, do: "?scope=local", else: "")

  defp rpc(%{target: node}, mod, fun, args), do: :erpc.call(node, mod, fun, args, 120_000)

  defp http(c, method, path, body \\ "") do
    {:ok, _} = Application.ensure_all_started(:inets)
    {:ok, _} = Application.ensure_all_started(:ssl)
    # each request is signed over a fresh challenge issued by this very node
    with {:ok, %{"nonce" => nonce}} <- challenge(c) do
      {fp, sig, len, sha} = Hotcode.Trust.sign_request(c.key, nonce, method, path, body)

      headers = [
        {~c"x-hotcode-key", String.to_charlist(fp)},
        {~c"x-hotcode-sig", String.to_charlist(sig)},
        {~c"x-hotcode-nonce", String.to_charlist(nonce)},
        {~c"x-hotcode-length", String.to_charlist(Integer.to_string(len))},
        {~c"x-hotcode-body-sha256", String.to_charlist(sha)}
      ]

      send_signed(c, method, path, body, headers)
    end
  end

  defp challenge(c) do
    case :httpc.request(
           :get,
           {String.to_charlist(c.target <> "/challenge"), []},
           http_opts(c),
           []
         ) do
      {:ok, {{_, 200, _}, _, resp}} -> {:ok, JSON.decode!(to_string(resp))}
      {:ok, {{_, status, _}, _, _}} -> {:error, {status, :no_challenge}}
      {:error, reason} -> {:error, {:request_failed, reason}}
    end
  end

  defp send_signed(c, method, path, body, headers) do
    url = String.to_charlist(c.target <> path)

    request =
      if method == :get,
        do: {url, headers},
        else: {url, headers, ~c"application/octet-stream", body}

    case :httpc.request(method, request, http_opts(c), []) do
      {:ok, {{_, status, _}, _, resp}} when status < 300 -> {:ok, JSON.decode!(to_string(resp))}
      {:ok, {{_, status, _}, _, resp}} -> {:error, {status, decode(resp)}}
      {:error, reason} -> {:error, {:request_failed, reason}}
    end
  end

  # certificates are always verified for https targets
  defp http_opts(%{target: "https" <> _} = c) do
    trust =
      if c.cacertfile,
        do: [cacertfile: String.to_charlist(c.cacertfile)],
        else: [cacerts: :public_key.cacerts_get()]

    [timeout: 120_000, ssl: [verify: :verify_peer, depth: 3] ++ trust]
  end

  defp http_opts(_), do: [timeout: 120_000]

  defp decode(resp) do
    case JSON.decode(to_string(resp)) do
      {:ok, decoded} -> decoded
      _ -> to_string(resp)
    end
  end
end
