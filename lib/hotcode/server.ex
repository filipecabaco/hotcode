if Code.ensure_loaded?(Plug.Router) do
  defmodule Hotcode.Server do
    @moduledoc """
    HTTP endpoint for deploys. Requires the optional `:plug` and `:bandit` deps.

        GET  /manifest                  what this node runs (for diffing)
        GET  /status[?scope=local]
        GET  /spread                    the spread of a release, as this node sees the cluster
        POST /promote                   body = signed promote (Hotcode.Spread.promote/1)
        POST /resume                    body = signed resume (Hotcode.Spread.resume/1)
        POST /plan                      body = signed envelope; dry run on this node
        POST /deploy[?scope=local]      body = signed envelope; `&wait_for_old_code=MS` waits
                                        for processes on displaced code first (`Hotcode.Drain`)
        POST /rollback[?scope=local]    body = signed rollback

    `POST /deploy?scope=canary` deploys to the canaries only (`Hotcode.Rollout.deploy_cluster/2`),
    with `canary=N` and `canary_match[KEY][]=VALUE` to pick them.

    Two independent checks guard every deploy:

      1. **Request authentication**: the client fetches a single-use challenge
         (`GET /challenge`, the only route without authentication) and signs, with a
         trusted Ed25519 key, the challenge, the node's address as the client wrote it
         (`host:port`), the method, the path with its query, and the body's length and
         SHA-256 (`x-hotcode-key`, `x-hotcode-sig`, `x-hotcode-nonce`,
         `x-hotcode-authority`, `x-hotcode-length`, `x-hotcode-body-sha256`). The
         signature is checked before a byte of the body is read; the challenge expires
         after 30 s and is used up by the first valid request. This keeps strangers from
         even reading `/manifest`. With `config :hotcode, public_urls: [...]` (the URLs
         operators use for this node), a request signed for any other address is refused,
         so a request cannot be relayed to this node by another one it was meant for.
      2. **Envelope verification** inside `Hotcode.Loader`: signatures from
         `threshold` trusted keys over the exact patch, audience, expiry, replay
         counter, base code and module policy. See `Hotcode.Trust`.

    The transport is never trusted with a secret: there is none. Anyone who can
    reach the port and holds no trusted private key learns nothing and runs
    nothing: every failure of the request authentication is the same `401`, logged at
    `:debug` and sent to telemetry (`[:hotcode, :audit]`), never to `audit.log`. A
    locked node (`Hotcode.lock/0`) answers `423` to an authenticated request only.
    Refused envelopes are audited. Off loopback the server refuses to start without TLS,
    unless `config :hotcode, insecure_http: true`.
    """

    use Plug.Router
    require Logger

    alias Hotcode.{Audit, Guard, Loader, Manifest, Rollout, Trust}

    plug(:authenticate)
    plug(:match)
    plug(:dispatch)

    get("/manifest", do: json(conn, 200, Manifest.local()))
    get("/status", do: json(conn, 200, %{nodes: Rollout.status_cluster(opts(conn))}))
    get("/spread", do: json(conn, 200, Hotcode.Spread.status()))

    post "/resume" do
      case Hotcode.Spread.resume(conn.assigns.body) do
        {:ok, info} -> json(conn, 200, info)
        {:error, reason} -> json(conn, 422, %{error: reason})
      end
    end

    post "/promote" do
      case Hotcode.Spread.promote(conn.assigns.body) do
        {:ok, info} -> json(conn, 200, info)
        {:error, reason} -> json(conn, 422, %{error: reason})
      end
    end

    post "/plan" do
      case Loader.plan_binary(conn.assigns.body) do
        {:ok, plan} -> json(conn, 200, plan)
        {:error, reason} -> json(conn, 422, %{error: reason})
      end
    end

    post "/deploy" do
      case Rollout.deploy_cluster(conn.assigns.body, opts(conn)) do
        {:ok, results} -> json(conn, 200, %{ok: true, nodes: Map.new(results)})
        {:error, failure} -> json(conn, 409, %{ok: false, failure: failure})
      end
    end

    # Authorized like a deploy: the body is a signed rollback statement, so one stolen
    # request key cannot undo a deploy that needed `threshold` signers.
    post "/rollback" do
      Audit.record(:rollback_requested, %{by: conn.assigns.signer})
      json(conn, 200, %{nodes: Rollout.rollback_cluster(conn.assigns.body, opts(conn))})
    end

    match(_, do: json(conn, 404, %{error: "not found"}))

    # The one unauthenticated route: hands out a single-use challenge. It reveals
    # nothing, is bounded in memory and expires in 30 s.
    defp authenticate(%{method: "GET", request_path: "/challenge"} = conn, _) do
      conn |> json(200, %{nonce: Guard.issue_nonce()}) |> Plug.Conn.halt()
    end

    defp authenticate(conn, _) do
      # Cheap checks first: nothing is read from the socket until the caller names a
      # key we trust, a live challenge and one of this node's addresses. Unauthenticated
      # garbage therefore costs us almost nothing, and (deliberately) does not feed the
      # lockout, so an anonymous client cannot lock out the real operators. The kill
      # switch is only told to a caller that authenticated.
      with {:ok, req} <- signed_headers(conn),
           # the signature covers the claimed length and hash, so it is checked BEFORE
           # a single body byte is read: without a trusted key nothing is ever buffered
           {:ok, signer} <-
             Trust.verify_request(
               req.fp,
               req.sig,
               {req.nonce, req.authority},
               conn.method,
               signed_path(conn),
               req.len,
               req.sha
             ),
           :ok <- not_manually_locked(),
           {:ok, body, conn} <- Plug.Conn.read_body(conn, length: req.len + 1),
           true <- body_matches?(body, req) do
        conn |> Plug.Conn.assign(:body, body) |> Plug.Conn.assign(:signer, signer)
      else
        {:error, :locked} ->
          conn |> json(423, %{error: "locked"}) |> Plug.Conn.halt()

        _other ->
          # identical answer for every failure: no oracle for which part was wrong
          unauthorized(conn)
      end
    end

    defp signed_headers(conn) do
      with [fp] <- Plug.Conn.get_req_header(conn, "x-hotcode-key"),
           true <- Trust.known_key?(fp),
           [sig] <- Plug.Conn.get_req_header(conn, "x-hotcode-sig"),
           [nonce] <- Plug.Conn.get_req_header(conn, "x-hotcode-nonce"),
           true <- Guard.nonce_live?(nonce),
           [authority] <- Plug.Conn.get_req_header(conn, "x-hotcode-authority"),
           true <- own_authority?(authority),
           [len] <- Plug.Conn.get_req_header(conn, "x-hotcode-length"),
           {len, ""} <- Integer.parse(len),
           true <- len in 0..body_cap(conn)//1,
           [sha] <- Plug.Conn.get_req_header(conn, "x-hotcode-body-sha256") do
        {:ok, %{fp: fp, sig: sig, nonce: nonce, authority: authority, len: len, sha: sha}}
      end
    end

    defp body_matches?(body, req) do
      if byte_size(body) == req.len, do: Hotcode.Hash.sha256(body) == req.sha, else: false
    end

    # `config :hotcode, public_urls: ["https://node-a.internal:4747", ...]`: the addresses
    # operators use for this node. A request signed for another address was meant for another
    # node (and relayed here by it): refused. Without the setting any address is accepted.
    defp own_authority?(authority) do
      case Application.get_env(:hotcode, :public_urls, []) do
        [] -> true
        urls -> authority in public_authorities(urls)
      end
    end

    # An entry that gives no authority (no scheme: "node-a:4747", or not a string) can never
    # match a request. It is logged once, loudly, because every request would otherwise get the
    # same bare 401 with nothing to say why.
    defp public_authorities(urls) do
      valid =
        for url <- urls, is_binary(url), authority = Hotcode.Client.authority(url), do: authority

      if length(valid) != length(urls), do: warn_bad_urls(urls)
      valid
    end

    defp warn_bad_urls(urls) do
      unless :persistent_term.get({__MODULE__, :bad_urls}, false) do
        :persistent_term.put({__MODULE__, :bad_urls}, true)

        Logger.error(
          "hotcode: config :hotcode, public_urls has entries that are not full URLs " <>
            "(#{inspect(urls, limit: 8)}); each needs a scheme, e.g. \"https://node-a:4747\". " <>
            "Requests signed for such an entry are refused."
        )
      end
    end

    # Anonymous noise: anyone can send it, so it goes to telemetry and to Logger at :debug only,
    # never to `audit.log` or to the default log level, which a flood would fill.
    defp unauthorized(conn) do
      meta = %{
        event: :rejected,
        stage: :request_auth,
        remote: remote(conn),
        node: node(),
        at: DateTime.to_iso8601(DateTime.utc_now())
      }

      Logger.debug("hotcode: request refused: #{inspect(meta)}")
      :telemetry.execute([:hotcode, :audit], %{}, meta)
      conn |> json(401, %{error: "unauthorized"}) |> Plug.Conn.halt()
    end

    defp not_manually_locked do
      case Guard.check() do
        {:error, :locked} = e -> e
        _ -> :ok
      end
    end

    # only patches are big; everything else is a handful of bytes
    defp body_cap(%{request_path: path}) when path in ["/deploy", "/plan"], do: 64 * 1024 * 1024
    defp body_cap(_), do: 64 * 1024

    defp signed_path(conn),
      do:
        if(conn.query_string == "",
          do: conn.request_path,
          else: conn.request_path <> "?" <> conn.query_string
        )

    defp remote(conn), do: conn.remote_ip |> :inet.ntoa() |> to_string()

    defp opts(conn) do
      q = Plug.Conn.fetch_query_params(conn).query_params

      scope_opts(q) ++
        wait_opts(q) ++ if(q["uneven"] == "allow", do: [allow_uneven: true], else: [])
    end

    # `?wait_for_old_code=MS`: see `Hotcode.Drain` (capped at its maximum)
    defp wait_opts(q) do
      case Integer.parse(q["wait_for_old_code"] || "") do
        {ms, ""} when ms >= 0 -> [wait_for_old_code: min(ms, Hotcode.Drain.max_wait_ms())]
        _ -> []
      end
    end

    defp scope_opts(q) do
      case q["scope"] do
        "local" -> [scope: :local]
        "canary" -> [scope: :canary] ++ canary_count(q["canary"]) ++ canary_match(q)
        _ -> [scope: :cluster]
      end
    end

    defp canary_count(text) do
      case Integer.parse(text || "") do
        {n, ""} when n > 0 -> [canary: n]
        _ -> []
      end
    end

    # `canary_match[key][]=value`, decoded by Plug into `%{key => [value]}`. Passed on as it came:
    # `Hotcode.Rollout` refuses a malformed one rather than fall back to the policy's canaries
    defp canary_match(%{"canary_match" => match}), do: [canary_match: match]
    defp canary_match(_q), do: []

    defp json(conn, status, data) do
      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(status, Hotcode.JSON.encode!(jsonable(data)))
    end

    defp jsonable(%{} = m) when not is_struct(m),
      do: Map.new(m, fn {k, v} -> {key(k), jsonable(v)} end)

    # a node's answer: the CLI and operators tell a refusal from a success by these shapes
    defp jsonable({:ok, value}), do: %{ok: true, result: jsonable(value)}
    defp jsonable({:error, reason}), do: %{ok: false, error: jsonable(reason)}

    defp jsonable(l) when is_list(l), do: Enum.map(l, &jsonable/1)
    defp jsonable(v) when is_binary(v) or is_number(v) or is_boolean(v) or is_nil(v), do: v
    defp jsonable(v) when is_atom(v), do: key(v)
    defp jsonable(v), do: inspect(v)

    defp key(k) when is_binary(k), do: k

    defp key(k) when is_atom(k),
      do:
        if(String.starts_with?(Atom.to_string(k), "Elixir."),
          do: inspect(k),
          else: Atom.to_string(k)
        )

    defp key(k), do: inspect(k)
  end
end
